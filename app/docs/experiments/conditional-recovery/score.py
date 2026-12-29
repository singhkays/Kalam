#!/usr/bin/env python3
"""Score P1 conditional-recovery gate and decode CSVs.

Enforces:
- exact row counts and 5-pass determinism,
- 100% stock acceptance preservation (verdict[0] == 1 => verdict[k] == 1 and invoked[k] == 0),
- optional parity against reference five/gate.csv or five/sgate.csv.
"""

from __future__ import annotations

import argparse
import csv
import math
import random
import statistics as st
from pathlib import Path

POLICY_NAMES = [
    "S0",
    "CS-All",
    "CS-Sust",
    "CS-SustDef",
    "E-Hex",
    "E-HPF",
    "E-SpeechMod",
]
NUM_POLICIES = len(POLICY_NAMES)


def nearest_p95(values: list[float]) -> float:
    if not values:
        return 0.0
    ordered = sorted(values)
    return ordered[math.ceil(0.95 * len(ordered)) - 1]


def span(values: list[float], digits: int = 3) -> str:
    fmt = f"{{:.{digits}f}} [{{:.{digits}f}}-{{:.{digits}f}}]"
    return fmt.format(st.median(values), min(values), max(values))


def load_gate(path: Path, expected_clips: int | None = None) -> list[dict]:
    rows = []
    with path.open(newline="") as f:
        for r in csv.reader(f):
            if not r or r[0].startswith("self-test OK"):
                continue
            name = r[0]
            cid = int(r[1])
            is_speech = int(r[2])
            samples = int(r[3])
            rep = int(r[4])
            # 5 header + 4 * NUM_POLICIES columns
            assert len(r) == 5 + 4 * NUM_POLICIES, f"Bad gate row length {len(r)} for {name}#{cid}"
            verdicts = [int(x) for x in r[5 : 5 + NUM_POLICIES]]
            invoked = [int(x) for x in r[5 + NUM_POLICIES : 5 + 2 * NUM_POLICIES]]
            wall_ns = [int(x) for x in r[5 + 2 * NUM_POLICIES : 5 + 3 * NUM_POLICIES]]
            cpu_ns = [int(x) for x in r[5 + 3 * NUM_POLICIES : 5 + 4 * NUM_POLICIES]]
            # Acceptance-preservation invariant
            if verdicts[0] == 1:
                for k in range(1, NUM_POLICIES):
                    assert verdicts[k] == 1, f"Stock acceptance lost by {POLICY_NAMES[k]} on {name}#{cid}"
                    assert invoked[k] == 0, f"Recovery invoked on stock-accepted {name}#{cid} by {POLICY_NAMES[k]}"
            rows.append(
                {
                    "group": name,
                    "id": cid,
                    "speech": is_speech,
                    "samples": samples,
                    "rep": rep,
                    "verdicts": verdicts,
                    "invoked": invoked,
                    "wall_ns": wall_ns,
                    "cpu_ns": cpu_ns,
                }
            )
    non_warm = [r for r in rows if r["group"] != "warm"]
    if expected_clips is not None:
        assert len(non_warm) == 5 * expected_clips, f"Expected {5 * expected_clips} rows, got {len(non_warm)}"
    rep0 = {r["id"]: r for r in non_warm if r["rep"] == 0}
    for r in non_warm:
        base = rep0[r["id"]]
        assert r["verdicts"] == base["verdicts"], f"Non-deterministic verdict on {r['group']}#{r['id']}"
        assert r["invoked"] == base["invoked"], f"Non-deterministic invoked on {r['group']}#{r['id']}"
    return non_warm


def load_decode(path: Path, expected_clips: int | None = None) -> dict[int, dict]:
    out: dict[int, dict] = {}
    with path.open(newline="") as f:
        for r in csv.reader(f):
            if not r or r[0] == "warm" or r[0].startswith("self-test OK"):
                continue
            assert len(r) == 11, f"Bad decode row length {len(r)}: {r}"
            cid = int(r[1])
            out[cid] = {
                "group": r[0],
                "id": cid,
                "speech": int(r[2]),
                "stock": int(r[3]),
                "ref": int(r[4]),
                "edits": int(r[5]),
                "out_words": int(r[6]),
                "wall_ns": int(r[7]),
                "cpu_ns": int(r[8]),
                "final": int(r[9]),
                "first": int(r[10]),
            }
    if expected_clips is not None:
        assert len(out) == expected_clips, f"Expected {expected_clips} decode rows, got {len(out)}"
    return out


def verify_ref_parity(gate_rows: list[dict], ref_gate_path: Path) -> str:
    rep0 = {r["id"]: r for r in gate_rows if r["rep"] == 0}
    ref_rep0 = {}
    with ref_gate_path.open(newline="") as f:
        for r in csv.reader(f):
            if not r or r[0] == "warm" or r[4] != "0":
                continue
            ref_rep0[int(r[1])] = {
                "group": r[0],
                "a": int(r[5]),
                "b": int(r[6]),
                "e": int(r[9]),
                "adaptive": int(r[20]),
            }
    assert set(rep0.keys()) == set(ref_rep0.keys()), "ID mismatch against reference gate CSV"
    mismatches_a = []
    mismatches_ab = []
    mismatches_e = []
    for cid, cur in rep0.items():
        ref = ref_rep0[cid]
        if cur["verdicts"][0] != ref["a"]:
            mismatches_a.append((cid, cur["group"], cur["verdicts"][0], ref["a"]))
        if cur["verdicts"][1] != (ref["a"] or ref["b"]):
            mismatches_ab.append((cid, cur["group"], cur["verdicts"][1], ref["a"] or ref["b"]))
        # E-Hex uses SustainedPreGate (>=1.5s, peak>=0.003); when eligible, must match ref["e"]
        if cur["verdicts"][0] == 0 and cur["invoked"][4] == 1:
            if cur["verdicts"][4] != ref["e"]:
                mismatches_e.append((cid, cur["group"], cur["verdicts"][4], ref["e"]))
    assert not mismatches_a, f"S0 vs five A mismatches: {mismatches_a[:5]}"
    assert not mismatches_ab, f"CS-All vs five (A||B) mismatches: {mismatches_ab[:5]}"
    assert not mismatches_e, f"E-Hex vs five E mismatches (when pre-gate eligible): {mismatches_e[:5]}"
    return f"parity OK vs {ref_gate_path.name} ({len(rep0)} clips: S0==A, CS-All==A||B, E-Hex==E on pre-gate eligible)"


def gate_timing_table(gate_rows: list[dict], subset_ids: set[int] | None = None) -> list[str]:
    rep0 = [r for r in gate_rows if r["rep"] == 0 and (subset_ids is None or r["id"] in subset_ids)]
    if not rep0:
        return ["*(no clips in subset)*"]
    lines = ["| Policy | Invoked | Wall p50 ms | Wall p95 ms | Wall mean ms | CPU mean ms |", "|---|---:|---:|---:|---:|---:|"]
    for k, name in enumerate(POLICY_NAMES):
        inv = sum(r["invoked"][k] for r in rep0)
        p50s, p95s, means, cpus = [], [], [], []
        for rep in range(5):
            a = [r for r in gate_rows if r["rep"] == rep and (subset_ids is None or r["id"] in subset_ids)]
            ws = [r["wall_ns"][k] / 1e6 for r in a]
            cs = [r["cpu_ns"][k] / 1e6 for r in a]
            p50s.append(st.median(ws))
            p95s.append(nearest_p95(ws))
            means.append(st.mean(ws))
            cpus.append(st.mean(cs))
        lines.append(f"| {name} | {inv}/{len(rep0)} | {span(p50s, 4)} | {span(p95s, 4)} | {span(means, 4)} | {span(cpus, 4)} |")
    return lines


def evaluate_policy_on_subset(
    rep0: list[dict], dec: dict[int, dict], k: int, gate_rows: list[dict], mode: str
) -> dict:
    ids = [r["id"] for r in rep0]
    admitted = sum(r["verdicts"][k] for r in rep0)
    invoked = sum(r["invoked"][k] for r in rep0)
    stock_admitted = sum(r["verdicts"][0] for r in rep0)
    recovered_clips = sum(1 for r in rep0 if r["verdicts"][0] == 0 and r["verdicts"][k] == 1)

    ref_words = sum(dec[i]["ref"] for i in ids)
    stock_edits = sum((dec[i]["edits"] if r["verdicts"][0] else dec[i]["ref"]) for r, i in zip(rep0, ids))
    pol_edits = sum((dec[i]["edits"] if r["verdicts"][k] else dec[i]["ref"]) for r, i in zip(rep0, ids))
    recovered_words = stock_edits - pol_edits

    stock_final = sum(dec[i]["final"] for r, i in zip(rep0, ids) if r["verdicts"][0] and dec[i]["ref"] > 0)
    pol_final = sum(dec[i]["final"] for r, i in zip(rep0, ids) if r["verdicts"][k] and dec[i]["ref"] > 0)
    lost_endings = sum(
        1 for r, i in zip(rep0, ids)
        if dec[i]["ref"] > 0 and r["verdicts"][0] == 1 and r["verdicts"][k] == 0 and dec[i]["final"] == 1
    )

    stock_exact = sum(1 for r, i in zip(rep0, ids) if r["verdicts"][0] and dec[i]["ref"] > 0 and dec[i]["edits"] == 0)
    pol_exact = sum(1 for r, i in zip(rep0, ids) if r["verdicts"][k] and dec[i]["ref"] > 0 and dec[i]["edits"] == 0)

    stock_unw_clips = sum(1 for r, i in zip(rep0, ids) if r["speech"] == 0 and r["verdicts"][0] and dec[i]["out_words"] > 0)
    pol_unw_clips = sum(1 for r, i in zip(rep0, ids) if r["speech"] == 0 and r["verdicts"][k] and dec[i]["out_words"] > 0)
    stock_unw_words = sum(dec[i]["out_words"] for r, i in zip(rep0, ids) if r["speech"] == 0 and r["verdicts"][0])
    pol_unw_words = sum(dec[i]["out_words"] for r, i in zip(rep0, ids) if r["speech"] == 0 and r["verdicts"][k])

    extra_noise_cpu_ms = sum(
        dec[i]["cpu_ns"] / 1e6 for r, i in zip(rep0, ids)
        if r["speech"] == 0 and r["verdicts"][0] == 0 and r["verdicts"][k] == 1
    )
    extra_noise_wall_ms = sum(
        dec[i]["wall_ns"] / 1e6 for r, i in zip(rep0, ids)
        if r["speech"] == 0 and r["verdicts"][0] == 0 and r["verdicts"][k] == 1
    )

    # Modeled E2E across all 5 gate repeats for this subset
    id_set = set(ids)
    w_all, c_all = [], []
    if mode == "full":
        for r in gate_rows:
            if r["id"] not in id_set:
                continue
            d = dec[r["id"]]
            w_all.append((r["wall_ns"][k] + r["verdicts"][k] * d["wall_ns"]) / 1e6)
            c_all.append((r["cpu_ns"][k] + r["verdicts"][k] * d["cpu_ns"]) / 1e6)

    return {
        "n": len(rep0),
        "admitted": admitted,
        "stock_admitted": stock_admitted,
        "recovered_clips": recovered_clips,
        "invoked": invoked,
        "ref_words": ref_words,
        "stock_edits": stock_edits,
        "edits": pol_edits,
        "recovered_words": recovered_words,
        "wer": (100.0 * pol_edits / ref_words) if ref_words else 0.0,
        "stock_final": stock_final,
        "final": pol_final,
        "lost_endings": lost_endings,
        "stock_exact": stock_exact,
        "exact": pol_exact,
        "unw_clips": pol_unw_clips,
        "add_unw_clips": pol_unw_clips - stock_unw_clips,
        "unw_words": pol_unw_words,
        "add_unw_words": pol_unw_words - stock_unw_words,
        "extra_noise_cpu_ms": extra_noise_cpu_ms,
        "extra_noise_wall_ms": extra_noise_wall_ms,
        "wall_p50": st.median(w_all) if w_all else 0.0,
        "wall_p95": nearest_p95(w_all) if w_all else 0.0,
        "wall_mean": st.mean(w_all) if w_all else 0.0,
        "cpu_mean": st.mean(c_all) if c_all else 0.0,
    }


def holdout_reader_id(cid: int) -> int:
    # holdout emits 40 primary blocks of 3 clips (id 2..121), then 40 extra blocks of 3 clips (id 122..241)
    if 2 <= cid <= 121:
        return (cid - 2) // 3
    if 122 <= cid <= 241:
        return (cid - 122) // 3
    return -1


def bootstrap_wer_delta_ci(rep0_mix: list[dict], dec: dict[int, dict], k: int, draws: int = 10_000, seed: int = 20261229) -> tuple[float, float]:
    # Group by reader (0..39)
    by_reader: dict[int, list[tuple[int, int, int]]] = {}
    for r in rep0_mix:
        rid = holdout_reader_id(r["id"])
        assert 0 <= rid < 40, f"Unexpected reader id {rid} for clip {r['id']}"
        d = dec[r["id"]]
        se = d["edits"] if r["verdicts"][0] else d["ref"]
        pe = d["edits"] if r["verdicts"][k] else d["ref"]
        by_reader.setdefault(rid, []).append((d["ref"], se, pe))
    readers = [by_reader[i] for i in range(40)]
    per_r = [(sum(x[0] for x in g), sum(x[2] - x[1] for x in g)) for g in readers]
    rng = random.Random(seed)
    samples = []
    for _ in range(draws):
        tot_ref = 0
        tot_diff = 0
        for _ in range(40):
            ref_w, diff_e = per_r[rng.randrange(40)]
            tot_ref += ref_w
            tot_diff += diff_e
        samples.append(100.0 * tot_diff / tot_ref)
    samples.sort()
    return samples[int(0.025 * draws)], samples[int(0.975 * draws)]


def format_suite_report(
    title: str,
    suite: str,
    gate_rows: list[dict],
    ultra: dict[int, dict] | None,
    v2: dict[int, dict] | None,
    ref_gate: Path | None = None,
) -> str:
    rep0 = [r for r in gate_rows if r["rep"] == 0]
    lines = [f"# {title}", ""]
    if ref_gate and ref_gate.exists():
        lines.append(verify_ref_parity(gate_rows, ref_gate))
        lines.append("")

    accepted_ids = {r["id"] for r in rep0 if r["verdicts"][0] == 1}
    rejected_ids = {r["id"] for r in rep0 if r["verdicts"][0] == 0}
    lines.append(f"Total clips: **{len(rep0)}** (Stock accepted: **{len(accepted_ids)}**, Stock rejected: **{len(rejected_ids)}**)")
    lines.append("")

    lines.append("## Gate latency (5 rotating passes, median [min-max])")
    lines.append("")
    lines.append("### All clips")
    lines.extend(gate_timing_table(gate_rows, None))
    lines.append("")
    lines.append("### Stock-accepted fast path (must never invoke recovery)")
    lines.extend(gate_timing_table(gate_rows, accepted_ids))
    lines.append("")
    lines.append("### Stock-rejected clips only")
    lines.extend(gate_timing_table(gate_rows, rejected_ids))
    lines.append("")

    if suite == "main":
        subsets = [
            ("fan-3.0", [r for r in rep0 if r["group"] == "fan-3.0"]),
            ("fan0.0", [r for r in rep0 if r["group"] == "fan0.0"]),
            ("fan4.5", [r for r in rep0 if r["group"] == "fan4.5"]),
            ("fan-all", [r for r in rep0 if r["group"].startswith("fan") and r["speech"] == 1]),
            ("clean", [r for r in rep0 if r["group"] == "clean"]),
            ("speech-320", [r for r in rep0 if r["id"] <= 321 and r["speech"] == 1]),
            ("reply-168", [r for r in rep0 if r["group"] in ("yes", "humanYes", "okay", "yesPlus3", "yesMinus3")]),
            ("bg-96", [r for r in rep0 if r["id"] <= 321 and r["speech"] == 0]),
            ("steady-20", [r for r in rep0 if r["group"] == "steady"]),
            ("cycling-20", [r for r in rep0 if r["group"] == "cycling"]),
            ("bg-all-136", [r for r in rep0 if r["speech"] == 0]),
        ]
    elif suite == "stress":
        subsets = [
            ("capped-20", [r for r in rep0 if r["group"] == "capped"]),
            ("pulse-20", [r for r in rep0 if r["group"] == "pulse"]),
        ]
    else:
        mix_all = [r for r in rep0 if r["group"].startswith("mix-")]
        subsets = [
            ("mix-all-160", mix_all),
            ("mix-m6-80", [r for r in mix_all if r["group"].endswith("-m6")]),
            ("mix-m9-80", [r for r in mix_all if r["group"].endswith("-m9")]),
            ("mix-DWASHING", [r for r in mix_all if "-DWASHING-" in r["group"]]),
            ("mix-OOFFICE", [r for r in mix_all if "-OOFFICE-" in r["group"]]),
            ("mix-STRAFFIC", [r for r in mix_all if "-STRAFFIC-" in r["group"]]),
            ("mix-DKITCHEN", [r for r in mix_all if "-DKITCHEN-" in r["group"]]),
            ("mix-NRIVER", [r for r in mix_all if "-NRIVER-" in r["group"]]),
            ("mix-TCAR", [r for r in mix_all if "-TCAR-" in r["group"]]),
            ("n5s-all-120", [r for r in rep0 if r["group"].startswith("n5s-")]),
            ("nfull-all-80", [r for r in rep0 if r["group"].startswith("nfull-")]),
            ("bg-all-200", [r for r in rep0 if r["speech"] == 0]),
        ]

    lines.append("## Admissions by subset")
    lines.append("")
    lines.append("| Subset | n | " + " | ".join(POLICY_NAMES) + " |")
    lines.append("|---|---:|" + "---:|" * NUM_POLICIES)
    for label, sub in subsets:
        if not sub:
            continue
        counts = [str(sum(r["verdicts"][k] for r in sub)) for k in range(NUM_POLICIES)]
        lines.append(f"| {label} | {len(sub)} | " + " | ".join(counts) + " |")
    lines.append("")

    for model_label, dec in [("Parakeet Ultra", ultra), ("Parakeet v2", v2)]:
        if dec is None:
            continue
        lines.append(f"## {model_label}")
        lines.append("")
        if suite == "holdout":
            lines.append("Note: Holdout uses `--decode-scope rejected-only` (every Stock-rejected clip decoded once). Table reports Stock-rejected recovery counts, unwanted lexical additions, extra noise-decode CPU, and 40-reader bootstrap 95% CI of WER delta (policy − stock) over the 160 low-SNR speech mixtures.")
            lines.append("")
            mix_all = [r for r in rep0 if r["group"].startswith("mix-")]
            bg_all = [r for r in rep0 if r["speech"] == 0]
            lines.append("| Policy | Mix admit /160 | Mix recov | Words recov | Edits Δ vs S0 | Final + | Bootstrap 95% CI (pp) | BG +admit /200 | BG +unw clips | BG +unw words | Extra BG CPU ms |")
            lines.append("|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|")
            for k, name in enumerate(POLICY_NAMES):
                m = evaluate_policy_on_subset(mix_all, dec, k, gate_rows, mode="rejected")
                b = evaluate_policy_on_subset(bg_all, dec, k, gate_rows, mode="rejected")
                lo, hi = bootstrap_wer_delta_ci(mix_all, dec, k) if k > 0 else (0.0, 0.0)
                lines.append(
                    f"| {name} | {m['admitted']} | {m['recovered_clips']} | {m['recovered_words']} | "
                    f"{m['edits'] - m['stock_edits']:+d} | {m['final'] - m['stock_final']:+d} | "
                    f"[{lo:+.2f}, {hi:+.2f}] | {b['recovered_clips']} | {b['add_unw_clips']:+d} | "
                    f"{b['add_unw_words']:+d} | {b['extra_noise_cpu_ms']:.1f} |"
                )
            lines.append("")
            lines.append("### Holdout per-room & per-SNR recovered words (edits Δ vs S0, recovered clips)")
            lines.append("")
            lines.append("| Subset | S0 rej | " + " | ".join(POLICY_NAMES[1:]) + " |")
            lines.append("|---|---:|" + "---:|" * (NUM_POLICIES - 1))
            for label, sub in subsets:
                if not label.startswith("mix-"):
                    continue
                s_rej = sum(1 for r in sub if r["verdicts"][0] == 0)
                cells = []
                for k in range(1, NUM_POLICIES):
                    m = evaluate_policy_on_subset(sub, dec, k, gate_rows, mode="rejected")
                    cells.append(f"{m['recovered_words']:+d}w ({m['recovered_clips']})")
                lines.append(f"| {label} | {s_rej} | " + " | ".join(cells) + " |")
            lines.append("")
            lines.append("### Holdout background controls (new admits / unwanted clips / unwanted words)")
            lines.append("")
            lines.append("| Control | S0 rej | " + " | ".join(POLICY_NAMES[1:]) + " |")
            lines.append("|---|---:|" + "---:|" * (NUM_POLICIES - 1))
            for label in ["n5s-all-120", "nfull-all-80", "bg-all-200"]:
                sub = [r for r in rep0 if (r["group"].startswith("n5s-") if label == "n5s-all-120" else (r["group"].startswith("nfull-") if label == "nfull-all-80" else r["speech"] == 0))]
                s_rej = sum(1 for r in sub if r["verdicts"][0] == 0)
                cells = []
                for k in range(1, NUM_POLICIES):
                    b = evaluate_policy_on_subset(sub, dec, k, gate_rows, mode="rejected")
                    cells.append(f"{b['recovered_clips']}/{b['add_unw_clips']}/{b['add_unw_words']}")
                lines.append(f"| {label} | {s_rej} | " + " | ".join(cells) + " |")
            lines.append("")
            # Oracle ceiling on Stock-rejected speech
            rej_mix = [r for r in mix_all if r["verdicts"][0] == 0]
            oracle_words = sum(dec[r["id"]]["ref"] - dec[r["id"]]["edits"] for r in rej_mix)
            oracle_final = sum(dec[r["id"]]["final"] for r in rej_mix)
            lines.append(f"Oracle ceiling on **{len(rej_mix)}** Stock-rejected holdout speech mixes: **{oracle_words}** recoverable words, **{oracle_final}** final-word matches.")
            lines.append("")
        else:
            lines.append("| Subset | Policy | Admit | Edits | WER % | Final | Exact | Unw clips | Unw words | Recov words | Add BG CPU ms |")
            lines.append("|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|")
            for label, sub in subsets:
                if not sub:
                    continue
                for k, name in enumerate(POLICY_NAMES):
                    res = evaluate_policy_on_subset(sub, dec, k, gate_rows, mode="full")
                    wer_s = f"{res['wer']:.2f}" if res["ref_words"] else "—"
                    lines.append(
                        f"| {label} | {name} | {res['admitted']}/{res['n']} | {res['edits']} | {wer_s} | "
                        f"{res['final']} | {res['exact']} | {res['unw_clips']} | {res['unw_words']} | "
                        f"{res['recovered_words']:+d} | {res['extra_noise_cpu_ms']:.1f} |"
                    )
            lines.append("")
            lines.append(f"### {model_label} modeled end-to-end latency (gate + admitted ASR, all clips)")
            lines.append("")
            lines.append("| Policy | Wall p50 ms | Wall p95 ms | Wall mean ms | CPU mean ms | Extra BG wall ms | Extra BG CPU ms |")
            lines.append("|---|---:|---:|---:|---:|---:|---:|")
            bg_all = [r for r in rep0 if r["speech"] == 0]
            for k, name in enumerate(POLICY_NAMES):
                tot = evaluate_policy_on_subset(rep0, dec, k, gate_rows, mode="full")
                bg = evaluate_policy_on_subset(bg_all, dec, k, gate_rows, mode="full")
                lines.append(
                    f"| {name} | {tot['wall_p50']:.3f} | {tot['wall_p95']:.3f} | {tot['wall_mean']:.3f} | "
                    f"{tot['cpu_mean']:.3f} | {bg['extra_noise_wall_ms']:.1f} | {bg['extra_noise_cpu_ms']:.1f} |"
                )
            lines.append("")
    return "\n".join(lines)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--suite", choices=["main", "stress", "holdout"], required=True)
    parser.add_argument("--gate", type=Path, required=True)
    parser.add_argument("--ultra", type=Path)
    parser.add_argument("--v2", type=Path)
    parser.add_argument("--ref-gate", type=Path)
    parser.add_argument("--title", default=None)
    args = parser.parse_args()

    expected = {"main": 440, "stress": 40, "holdout": 360}[args.suite]
    gate_rows = load_gate(args.gate, expected_clips=expected)
    ultra = load_decode(args.ultra, expected_clips=expected) if args.ultra else None
    v2 = load_decode(args.v2, expected_clips=expected) if args.v2 else None
    title = args.title or f"P1 Conditional Recovery — {args.suite}"
    print(format_suite_report(title, args.suite, gate_rows, ultra, v2, args.ref_gate))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
