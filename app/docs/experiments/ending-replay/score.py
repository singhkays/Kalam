#!/usr/bin/env python3
"""Score portable offline final-word ending replay CSV output.

Emits counts, clip indices, cut offsets, and timings only — never transcript text.
"""

from __future__ import annotations

import argparse
import csv
import statistics
import sys
from pathlib import Path
from typing import Dict, List, Tuple

REQUIRED_COLUMNS = (
    "clip",
    "normalized",
    "cutMs",
    "refWords",
    "errors",
    "last",
    "last3",
    "decodeMs",
    "preparedSamples",
    "identical",
)

Key = Tuple[int, int, int]  # (normalized, clip, cutMs)
SET_NAMES = {0: "original", 1: "normalized"}


def load_results(path: Path, columns=REQUIRED_COLUMNS) -> Tuple[Dict[Key, Dict[str, int]], List[int], List[int]]:
    if not path.is_file():
        raise ValueError(f"results file not found: {path}")

    with path.open(newline="", encoding="utf-8") as handle:
        reader = csv.DictReader(handle, strict=True)
        if not reader.fieldnames or len(set(reader.fieldnames)) != len(reader.fieldnames):
            raise ValueError(f"empty or duplicate CSV header: {path}")
        missing = [col for col in columns if col not in reader.fieldnames]
        if missing:
            raise ValueError(f"{path}: missing required columns: {', '.join(missing)}")

        data: Dict[Key, Dict[str, int]] = {}
        for line_no, raw in enumerate(reader, start=2):
            if None in raw or None in raw.values():
                raise ValueError(f"invalid row width at line {line_no}")
            row: Dict[str, int] = {}
            for col in columns:
                val = raw.get(col)
                if val is None or val.strip() == "":
                    raise ValueError(f"{path}:{line_no}: empty value for column '{col}'")
                try:
                    row[col] = int(val)
                except ValueError as exc:
                    raise ValueError(f"{path}:{line_no}: non-integer value for '{col}'") from exc
            add_row(data, row, line_no)
    return validate_matrix(data)


def add_row(data, row, line_no):
    if (any(type(value) is not int or value < 0 for value in row.values())
            or not row["clip"] or not row["refWords"]
            or any(row[key] > 1 for key in ("normalized", "last", "last3", "identical"))):
        raise ValueError(f"invalid metric at row {line_no}")
    key = (row["normalized"], row["clip"], row["cutMs"])
    if key in data:
        raise ValueError(f"duplicate row for key {key}")
    data[key] = row


def validate_matrix(data):
    if not data:
        raise ValueError("no data rows found")

    present_sets = sorted({k[0] for k in data})
    if present_sets != [0, 1]:
        raise ValueError(f"both fixture sets (normalized=0 and normalized=1) are required, got {present_sets}")

    clips_by_set = {s: sorted({k[1] for k in data if k[0] == s}) for s in (0, 1)}
    if clips_by_set[0] != clips_by_set[1]:
        raise ValueError("original and normalized fixture sets have mismatched clip sets")

    cuts_by_set = {s: sorted({k[2] for k in data if k[0] == s}) for s in (0, 1)}
    if cuts_by_set[0] != cuts_by_set[1]:
        raise ValueError("original and normalized fixture sets have mismatched cut offsets")

    clips = clips_by_set[0]
    cuts = cuts_by_set[0]
    if 0 not in cuts:
        raise ValueError("missing required cutMs=0 full-length control")

    expected_count = 2 * len(clips) * len(cuts)
    if len(data) != expected_count:
        raise ValueError(f"incomplete matrix (got {len(data)} rows, expected {expected_count})")

    for (_, clip, _), row in data.items():
        if row["refWords"] != data[0, clip, 0]["refWords"]:
            raise ValueError("reference lengths must match across cuts and levels")
    return data, clips, cuts


def format_median(values: List[int]) -> str:
    med = statistics.median(values)
    return f"{float(med):.1f}"


def print_summary(data: Dict[Key, Dict[str, int]], clips: List[int], cuts: List[int]) -> List[Tuple[int, int, int, int]]:
    print("set cut words errors WER% final last3 unchanged medianMS lostFinal gainedFinal")
    lost_vs_control: List[Tuple[int, int, int, int]] = []
    lost_last3_vs_control: List[Tuple[int, int, int, int]] = []
    intact_misses: List[Tuple[int, int]] = []

    for norm in (0, 1):
        for clip in clips:
            if data[(norm, clip, 0)]["last"] == 0:
                intact_misses.append((norm, clip))
        for cut in cuts:
            group = [data[(norm, clip, cut)] for clip in clips]
            words = sum(r["refWords"] for r in group)
            errors = sum(r["errors"] for r in group)
            wer = round(100 * errors / words, 2) if words else 0.0
            final_ok = sum(r["last"] for r in group)
            last3_ok = sum(r["last3"] for r in group)
            unchanged = sum(r["identical"] for r in group)
            med_ms = format_median([r["decodeMs"] for r in group])
            lost = [r["clip"] for r in group if r["last"] - data[(norm, r["clip"], 0)]["last"] == -1]
            gained = [r["clip"] for r in group if r["last"] - data[(norm, r["clip"], 0)]["last"] == 1]
            print(
                f"{SET_NAMES[norm]} {cut} {words} {errors} {wer} {final_ok} {last3_ok} "
                f"{unchanged} {med_ms} {lost} {gained}"
            )
            if cut > 0:
                for r in group:
                    ctrl = data[(norm, r["clip"], 0)]
                    if r["last"] < ctrl["last"]:
                        lost_vs_control.append((norm, r["clip"], cut, r["errors"] - ctrl["errors"]))
                    if r["last3"] < ctrl["last3"]:
                        lost_last3_vs_control.append((norm, r["clip"], cut, r["errors"] - ctrl["errors"]))

    print("\nper-clip regressions vs cutMs=0 control:")
    if intact_misses:
        for norm, clip in intact_misses:
            print(f"  intact-miss set={SET_NAMES[norm]} clip={clip} cutMs=0")
    else:
        print("  intact-miss none")

    if lost_vs_control:
        for norm, clip, cut, d_err in lost_vs_control:
            print(f"  lost-final set={SET_NAMES[norm]} clip={clip} cutMs={cut} dErrors={d_err:+d}")
    else:
        print("  lost-final none")

    if lost_last3_vs_control:
        for norm, clip, cut, d_err in lost_last3_vs_control:
            print(f"  lost-last3 set={SET_NAMES[norm]} clip={clip} cutMs={cut} dErrors={d_err:+d}")
    else:
        print("  lost-last3 none")

    return lost_vs_control


def print_baseline_comparison(
    candidate: Dict[Key, Dict[str, int]],
    baseline: Dict[Key, Dict[str, int]],
    clips: List[int],
    cuts: List[int],
) -> List[Tuple[int, int, int, int, int]]:
    if set(candidate.keys()) != set(baseline.keys()):
        raise ValueError("baseline and candidate CSVs have mismatched (normalized, clip, cutMs) keys")

    if any(row["refWords"] != baseline[key]["refWords"] for key, row in candidate.items()):
        raise ValueError("baseline and candidate reference lengths differ")

    print("\npaired comparison (candidate - baseline):")
    print("set cut dErrors dWER% dFinal dLast3 dMedianMS newlyLostFinal newlyGainedFinal")
    newly_lost_final: List[Tuple[int, int, int, int, int]] = []
    newly_lost_last3: List[Tuple[int, int, int, int, int]] = []

    for norm in (0, 1):
        for cut in cuts:
            cand_group = [candidate[(norm, clip, cut)] for clip in clips]
            base_group = [baseline[(norm, clip, cut)] for clip in clips]
            words = sum(r["refWords"] for r in cand_group)
            cand_errors = sum(r["errors"] for r in cand_group)
            base_errors = sum(r["errors"] for r in base_group)
            d_errors = cand_errors - base_errors
            cand_wer = (100 * cand_errors / words) if words else 0.0
            base_wer = (100 * base_errors / words) if words else 0.0
            d_wer = round(cand_wer - base_wer, 2)
            d_final = sum(r["last"] for r in cand_group) - sum(r["last"] for r in base_group)
            d_last3 = sum(r["last3"] for r in cand_group) - sum(r["last3"] for r in base_group)
            d_med = round(
                float(statistics.median(r["decodeMs"] for r in cand_group))
                - float(statistics.median(r["decodeMs"] for r in base_group)),
                1,
            )
            lost_clips = []
            gained_clips = []
            for clip in clips:
                c = candidate[(norm, clip, cut)]
                b = baseline[(norm, clip, cut)]
                if b["last"] == 1 and c["last"] == 0:
                    lost_clips.append(clip)
                    newly_lost_final.append((norm, clip, cut, b["errors"], c["errors"]))
                elif b["last"] == 0 and c["last"] == 1:
                    gained_clips.append(clip)
                if b["last3"] == 1 and c["last3"] == 0:
                    newly_lost_last3.append((norm, clip, cut, b["errors"], c["errors"]))
            print(
                f"{SET_NAMES[norm]} {cut} {d_errors:+d} {d_wer:+.2f} {d_final:+d} "
                f"{d_last3:+d} {d_med:+.1f} {lost_clips} {gained_clips}"
            )

    if newly_lost_final:
        print("\nNEWLY LOST ENDINGS vs baseline:")
        for norm, clip, cut, b_err, c_err in newly_lost_final:
            print(f"  newly-lost-final set={SET_NAMES[norm]} clip={clip} cutMs={cut} errors={b_err}->{c_err}")
    else:
        print("\nNEWLY LOST ENDINGS vs baseline: none")

    if newly_lost_last3:
        print("NEWLY LOST LAST3 vs baseline:")
        for norm, clip, cut, b_err, c_err in newly_lost_last3:
            print(f"  newly-lost-last3 set={SET_NAMES[norm]} clip={clip} cutMs={cut} errors={b_err}->{c_err}")

    return newly_lost_final


def parse_args(argv: List[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Score offline final-word ending replay CSV results.")
    parser.add_argument("results", nargs="?", default="results.csv", help="Path to results CSV (default: results.csv)")
    parser.add_argument("--baseline", default=None, help="Optional baseline CSV for paired regression comparison")
    parser.add_argument(
        "--fail-on-lost-final",
        action="store_true",
        help="Exit 1 if any cutMs > 0 loses a final word relative to cutMs=0",
    )
    parser.add_argument(
        "--fail-on-regression",
        action="store_true",
        help="Exit 1 if any (set, clip, cutMs) loses a final word relative to --baseline",
    )
    return parser.parse_args(argv)


def main(argv: List[str] | None = None) -> int:
    args = parse_args(sys.argv[1:] if argv is None else argv)
    if args.fail_on_regression and not args.baseline:
        print("error: --fail-on-regression requires --baseline", file=sys.stderr)
        return 2

    try:
        candidate, clips, cuts = load_results(Path(args.results))
        lost_vs_control = print_summary(candidate, clips, cuts)
        newly_lost_final: List[Tuple[int, int, int, int, int]] = []
        if args.baseline:
            baseline, _, _ = load_results(Path(args.baseline))
            newly_lost_final = print_baseline_comparison(candidate, baseline, clips, cuts)
    except (csv.Error, UnicodeError, OSError, OverflowError):
        print("error: cannot read or score CSV", file=sys.stderr)
        return 2
    except ValueError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2

    failed = False
    if args.fail_on_lost_final and lost_vs_control:
        failed = True
    if args.fail_on_regression and newly_lost_final:
        failed = True
    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(main())
