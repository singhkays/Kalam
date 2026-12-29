#!/usr/bin/env python3
import csv
import tempfile
import unittest
from pathlib import Path

import score


def write_csv(path: Path, rows: list[list]) -> None:
    with path.open("w", newline="") as f:
        w = csv.writer(f)
        w.writerows(rows)


def make_gate_row(group: str, cid: int, speech: int, rep: int, verdicts: list[int], invoked: list[int], wall_ms: list[float], cpu_ms: list[float]) -> list:
    return [
        group, cid, speech, 32000, rep,
        *verdicts,
        *invoked,
        *[int(x * 1_000_000) for x in wall_ms],
        *[int(x * 1_000_000) for x in cpu_ms],
    ]


class ConditionalRecoveryScoreTests(unittest.TestCase):
    def test_accepts_loss_raises(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp) / "bad.csv"
            rows = []
            for rep in range(5):
                rows.append(make_gate_row("fan0.0", 2, 1, rep, [1, 0, 1, 1, 1, 1, 1], [0] * 7, [1.0] * 7, [1.0] * 7))
            write_csv(p, rows)
            with self.assertRaisesRegex(AssertionError, "Stock acceptance lost"):
                score.load_gate(p, expected_clips=1)

    def test_invoked_on_stock_accept_raises(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp) / "bad_inv.csv"
            rows = []
            for rep in range(5):
                rows.append(make_gate_row("fan0.0", 2, 1, rep, [1] * 7, [0, 1, 0, 0, 0, 0, 0], [1.0] * 7, [1.0] * 7))
            write_csv(p, rows)
            with self.assertRaisesRegex(AssertionError, "Recovery invoked on stock-accepted"):
                score.load_gate(p, expected_clips=1)

    def test_nondeterministic_verdict_raises(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp) / "nondet.csv"
            rows = []
            for rep in range(5):
                v = [0, 1 if rep == 0 else 0, 0, 0, 0, 0, 0]
                rows.append(make_gate_row("fan-3.0", 2, 1, rep, v, [0, 1, 0, 0, 0, 0, 0], [1.0] * 7, [1.0] * 7))
            write_csv(p, rows)
            with self.assertRaisesRegex(AssertionError, "Non-deterministic verdict"):
                score.load_gate(p, expected_clips=1)

    def test_exact_metrics_and_modeled_totals(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            gp = Path(tmp) / "gate.csv"
            dp = Path(tmp) / "dec.csv"
            rows = []
            for rep in range(5):
                # Clip 2: stock-accepted speech (fast path: 0.1 ms gate, 50 ms ASR)
                rows.append(make_gate_row("fan4.5", 2, 1, rep, [1] * 7, [0] * 7, [0.1] * 7, [0.1] * 7))
                # Clip 3: stock-rejected speech, recovered by CS-All (1) and E-HPF (5)
                rows.append(make_gate_row("fan-3.0", 3, 1, rep, [0, 1, 1, 0, 0, 1, 0], [0, 1, 1, 1, 1, 1, 1], [0.1, 5.0, 5.0, 5.0, 0.2, 0.3, 0.4], [0.1, 10.0, 10.0, 10.0, 0.2, 0.3, 0.4]))
                # Clip 4: stock-rejected background, falsely admitted by CS-All (1) with 2 unwanted words
                rows.append(make_gate_row("steady", 4, 0, rep, [0, 1, 0, 0, 0, 0, 0], [0, 1, 1, 1, 1, 1, 1], [0.1, 4.0, 4.0, 4.0, 0.2, 0.3, 0.4], [0.1, 8.0, 8.0, 8.0, 0.2, 0.3, 0.4]))
            write_csv(gp, rows)
            write_csv(dp, [
                ["fan4.5", 2, 1, 1, 10, 1, 10, 50_000_000, 60_000_000, 1, 1],
                ["fan-3.0", 3, 1, 0, 10, 2, 10, 70_000_000, 80_000_000, 1, 1],
                ["steady", 4, 0, 0, 0, 0, 2, 40_000_000, 45_000_000, 0, 0],
            ])
            gate_rows = score.load_gate(gp, expected_clips=3)
            dec = score.load_decode(dp, expected_clips=3)
            rep0 = [r for r in gate_rows if r["rep"] == 0]

            s0 = score.evaluate_policy_on_subset(rep0, dec, 0, gate_rows, mode="full")
            self.assertEqual(s0["admitted"], 1)
            self.assertEqual(s0["edits"], 11)
            self.assertEqual(s0["unw_clips"], 0)
            self.assertAlmostEqual(s0["wall_mean"], (50.1 + 0.1 + 0.1) / 3, places=4)

            cs_all = score.evaluate_policy_on_subset(rep0, dec, 1, gate_rows, mode="full")
            self.assertEqual(cs_all["admitted"], 3)
            self.assertEqual(cs_all["recovered_clips"], 2)  # 1 speech + 1 background
            self.assertEqual(cs_all["recovered_words"], 8)
            self.assertEqual(cs_all["add_unw_clips"], 1)
            self.assertEqual(cs_all["add_unw_words"], 2)
            self.assertAlmostEqual(cs_all["extra_noise_cpu_ms"], 45.0, places=4)
            self.assertAlmostEqual(cs_all["wall_mean"], (50.1 + 75.0 + 44.0) / 3, places=4)

            ehpf = score.evaluate_policy_on_subset(rep0, dec, 5, gate_rows, mode="full")
            self.assertEqual(ehpf["recovered_clips"], 1)
            self.assertEqual(ehpf["recovered_words"], 8)
            self.assertEqual(ehpf["add_unw_clips"], 0)
            self.assertEqual(ehpf["extra_noise_cpu_ms"], 0.0)


if __name__ == "__main__":
    unittest.main()
