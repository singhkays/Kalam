"""Offline Kalam release measurements. Only numeric observations and run metadata leave the scorer."""
import argparse
import csv
import hashlib
import json
import math
import platform
import re
import subprocess
import sys
import tempfile
from pathlib import Path

import score

HERE = Path(__file__).resolve().parent
COLUMNS = score.REQUIRED_COLUMNS + (
    "first", "normalizedWords", "normalizedErrors", "cpuUs", "footprintBytes", "energyNj",
)
CONDITIONS = ("schema", "corpus", "model", "modelHash", "clips", "cuts", "padMs",
              "hardware", "os", "fluidAudio")
LIVE = ("id", "firstSpeechMs", "insertMs", "insertions", "words", "corrections", "recoveryMs")


def require(valid, message):
    if not valid:
        raise ValueError(message)


def fingerprint(files):
    """Include boundaries and order. Never write a file name, reference or individual clip hash."""
    digest = hashlib.sha256()
    for path in files:
        item = hashlib.sha256()
        with path.open("rb") as stream:
            for chunk in iter(lambda: stream.read(1024 * 1024), b""):
                item.update(chunk)
        digest.update(item.digest())
    return digest.hexdigest()


def run(args):
    require(not args.output.exists(), "choose a fresh output path")
    refs = args.fixtures / "references.tsv"
    count = len(refs.read_bytes().splitlines())
    require(count > 0, "empty corpus")
    levels = [args.fixtures / name for name in ("original", "normalized")]
    files = [refs] + [folder / f"{i:03}.wav" for folder in levels for i in range(1, count + 1)]
    model_files = sorted(p for p in args.model_dir.rglob("*") if p.is_file() and not p.name.startswith("."))
    require(model_files, "empty model directory")
    # A deliberately severe cutoff exercises lost endings even on padded synthetic speech.
    cuts = [40, 80, 160, 320, 640]
    revision = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=HERE, text=True).strip()
    fluid = args.derived_data / "SourcePackages/checkouts/FluidAudio"
    dependency = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=fluid, text=True).strip()
    hardware = subprocess.check_output(["sysctl", "-n", "hw.model"], text=True).strip()
    result = dict(schema=1, corpus=fingerprint(files), model=args.model_version,
                  modelHash=fingerprint(model_files), clips=count, cuts=[0] + cuts,
                  padMs=300, revision=revision, hardware=hardware, os=platform.mac_ver()[0],
                  fluidAudio=dependency)
    with tempfile.TemporaryDirectory() as temp:
        output = Path(temp) / "metrics.csv"
        subprocess.run(["bash", HERE / "replay.sh", "--benchmark", "--no-score",
                        "--derived-data", args.derived_data, "--configuration", "Release",
                        "--model-dir", args.model_dir, "--model-version", args.model_version,
                        "--references", refs, "--original-dir", levels[0], "--normalized-dir", levels[1],
                        "--cuts", ",".join(map(str, cuts)), "--pad-ms", "300", "--output", output],
                       check=True)
        data, _, _ = score.load_results(output, COLUMNS)
        result["rows"] = list(data.values())  # capture order matters for footprint
    validate(result)
    with args.output.open("x", encoding="utf-8") as handle:
        json.dump(result, handle, allow_nan=False)
    return result


def validate(result):
    require(isinstance(result, dict) and set(result) == set(CONDITIONS) | {"rows", "revision"},
            "invalid benchmark fields")
    require(type(result["schema"]) is int and result["schema"] == 1
            and result["model"] in ("v2", "ultra")
            and isinstance(result["cuts"], list) and all(type(v) is int for v in result["cuts"])
            and type(result["clips"]) is int and result["clips"] > 0
            and type(result["padMs"]) is int and result["padMs"] >= 0
            and isinstance(result["rows"], list), "invalid benchmark metadata")
    require(re.fullmatch(r"[A-Za-z0-9,]+", result["hardware"])
            and re.fullmatch(r"[0-9.]+", result["os"]), "invalid platform")
    for key, length in (("corpus", 64), ("modelHash", 64), ("revision", 40), ("fluidAudio", 40)):
        require(re.fullmatch("[a-f0-9]{%d}" % length, result[key]), "invalid run identifier")
    data = {}
    for index, row in enumerate(result["rows"], 1):
        require(isinstance(row, dict) and set(row) == set(COLUMNS), "invalid metric fields")
        score.add_row(data, row, index)
        require(row["first"] <= 1 and row["normalizedWords"] and row["preparedSamples"],
                "invalid or empty replay")
    _, clips, cuts = score.validate_matrix(data)
    require(len(clips) == result["clips"] and clips == list(range(1, len(clips) + 1))
            and cuts == result["cuts"], "incomplete clip or cut coverage")
    for (_, clip, _), row in data.items():
        require(row["normalizedWords"] == data[0, clip, 0]["normalizedWords"],
                "written reference lengths differ")
    return data


def percentiles(values):
    if not values:
        return "n=0 NA"
    ordered = sorted(values)
    return f"n={len(values)} " + " ".join(
        f"p{p}={ordered[math.ceil(p * len(values) / 100) - 1]}" for p in (50, 95, 99))


def summary(group):
    def total(name):
        return sum(row[name] for row in group)
    return (100 * total("errors") / total("refWords"),
            100 * total("normalizedErrors") / total("normalizedWords"),
            total("first"), total("last"), total("last3"))


def resources(data):
    rows = list(data.values())
    energy = [r["energyNj"] for r in rows]
    memory = [r["footprintBytes"] for r in rows]
    joules = f"{sum(energy) / 1e9:.3f}" if all(energy) else "NA"
    mib = "/".join(f"{v / 2**20:.1f}" for v in (memory[0], max(memory), memory[-1])) if all(memory) else "NA"
    cpu = sum(r["cpuUs"] for r in rows) / 1000
    print(f"decodes={len(rows)} cpuMs={cpu:.1f} energyJ={joules} footprintMiB(first/max/last)={mib}")


def report(candidate, baseline=None):
    data = validate(candidate)
    prior = None
    if baseline is not None:
        prior = validate(baseline)
        require(all(candidate[k] == baseline[k] for k in CONDITIONS), "incompatible corpus, model or settings")
        require(all(data[k][name] == prior[k][name] for k in data
                    for name in ("refWords", "normalizedWords")), "reference lengths differ")
        print("baseline", baseline["revision"])
        resources(prior)
    print("candidate", candidate["revision"], candidate["model"])
    resources(data)
    print("level cutMs clips literalWER% writtenWER% first final last3 decodeMs")
    regression = False
    for level, label in score.SET_NAMES.items():
        for cut in candidate["cuts"]:
            keys = [(level, i, cut) for i in range(1, candidate["clips"] + 1)]
            group = [data[k] for k in keys]
            literal, written, first, last, last3 = summary(group)
            print(label, cut, len(group), f"{literal:.2f}", f"{written:.2f}", first, last, last3,
                  percentiles([r["decodeMs"] for r in group]))
            if prior is None:
                continue
            old = [prior[k] for k in keys]
            raw, norm, *_ = summary(old)
            lost = [k[1] for k in keys if prior[k]["last"] and not data[k]["last"]]
            openings = [k[1] for k in keys if prior[k]["first"] and not data[k]["first"]]
            print(f"  deltaWERpp={literal-raw:+.2f}/{written-norm:+.2f} lostFinal={lost} "
                  f"lostFirst={openings} baselineDecodeMs " + percentiles([r["decodeMs"] for r in old]))
            regression |= bool(lost or openings or literal > raw or written > norm)
    return regression


def sessions(path, expected):
    with path.open(encoding="utf-8", newline="") as handle:
        reader = csv.DictReader(handle, strict=True)
        require(tuple(reader.fieldnames or ()) == LIVE, "invalid session columns")
        records = {}
        for row in reader:
            require(None not in row and all(v is not None and (not v or v.isascii() and v.isdecimal())
                                            for v in row.values()), "invalid session value")
            entry = {k: int(v) if v else None for k, v in row.items()}
            ident = entry["id"]
            require(ident and ident not in records and ident <= expected, "invalid or duplicate session ID")
            require(entry["insertions"] is not None, "missing delivery count")
            if entry["insertions"] == 1:
                require(entry["insertMs"] is not None and entry["words"]
                        and entry["corrections"] is not None, "incomplete successful session")
            else:
                require(all(entry[k] is None for k in ("insertMs", "words", "corrections")),
                        "ambiguous latency or corrections on failed or duplicate delivery")
            records[ident] = entry
    require(expected > 0 and len(records) == expected, "incomplete session count")
    rows = list(records.values())
    failed = sum(r["insertions"] == 0 for r in rows)
    duplicate = sum(r["insertions"] > 1 for r in rows)
    print(f"sessions={expected} failed={failed} duplicate={duplicate}")
    for key in ("firstSpeechMs", "insertMs", "recoveryMs"):
        print(key, percentiles([row[key] for row in rows if row[key] is not None]))
    words = sum(row["words"] or 0 for row in rows)
    edits = sum(row["corrections"] or 0 for row in rows)
    rate = f"{1000 * edits / words:.2f}" if words else "NA"
    print(f"correctionsPer1000={rate} corrections={edits} words={words}")
    return records


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="action", required=True)
    capture = commands.add_parser("run", help="record a Release replay and save a new numeric artifact")
    capture.add_argument("--model-version", choices=["v2", "ultra"], required=True)
    for name in ("fixtures", "model-dir", "derived-data", "output"):
        capture.add_argument("--" + name, type=Path, required=True)
    saved = commands.add_parser("report", help="rescore a saved replay")
    saved.add_argument("candidate", type=Path)
    live = commands.add_parser("sessions", help="summarize independently observed delivery attempts")
    live.add_argument("candidate", type=Path)
    live.add_argument("--expected", type=int, required=True)
    for command in (capture, saved, live):
        command.add_argument("--baseline", type=Path)
        command.add_argument("--fail-on-regression", action="store_true")
    args = parser.parse_args()
    if args.fail_on_regression and not args.baseline:
        parser.error("--fail-on-regression requires --baseline")
    try:
        if args.action == "sessions":
            if args.baseline:
                print("baseline")
                old = sessions(args.baseline, args.expected)
                print("candidate")
            current = sessions(args.candidate, args.expected)
            if not any(r["insertions"] == 1 for r in current.values()):
                return 1
            if args.baseline:
                lost = sorted(i for i in old if old[i]["insertions"] == 1 and current[i]["insertions"] != 1)
                print(f"lostDeliveries={lost}")
                return int(bool(lost) and args.fail_on_regression)
            return 0
        base = None
        if args.baseline:
            base = json.loads(args.baseline.read_bytes())
            require(isinstance(base, dict), "invalid baseline")
        candidate = run(args) if args.action == "run" else json.loads(args.candidate.read_bytes())
        regression = report(candidate, base)
        return int(regression and args.fail_on_regression)
    except (UnicodeError, OSError, csv.Error, json.JSONDecodeError, TypeError, OverflowError,
            subprocess.CalledProcessError):
        parser.error("cannot read inputs, complete replay or write results")
    except ValueError as exc:
        parser.error(str(exc))


if __name__ == "__main__":
    sys.exit(main())
