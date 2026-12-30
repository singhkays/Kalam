import csv
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from typing import Dict, List, Tuple

SCORE_PY = Path(__file__).with_name("score.py")
COLUMNS = (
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


def make_v8_rows() -> List[Dict[str, int]]:
    """Synthetic 2-set x 20-clip x 5-cut fixture mirroring the Dec 28 v8 summary counts."""
    cuts = (0, 40, 80, 160, 320)
    # Distribute 507 words across 20 clips: 13 clips of 25 words + 7 clips of 26 words.
    ref_words = {clip: (26 if clip <= 7 else 25) for clip in range(1, 21)}
    assert sum(ref_words.values()) == 507

    # Exact aggregate error totals matching v8/offline/summary.txt.
    target_errors: Dict[Tuple[int, int], int] = {
        (0, 0): 59,
        (0, 40): 54,
        (0, 80): 54,
        (0, 160): 51,
        (0, 320): 55,
        (1, 0): 61,
        (1, 40): 55,
        (1, 80): 56,
        (1, 160): 58,
        (1, 320): 60,
    }
    target_unchanged: Dict[Tuple[int, int], int] = {
        (0, 0): 20,
        (0, 40): 16,
        (0, 80): 16,
        (0, 160): 16,
        (0, 320): 15,
        (1, 0): 20,
        (1, 40): 17,
        (1, 80): 16,
        (1, 160): 16,
        (1, 320): 15,
    }

    rows: List[Dict[str, int]] = []
    for norm in (0, 1):
        for cut in cuts:
            base_err = target_errors[(norm, cut)] // 20
            rem = target_errors[(norm, cut)] % 20
            unchanged_count = target_unchanged[(norm, cut)]
            for clip in range(1, 21):
                err = base_err + (1 if clip <= rem else 0)
                last = 1
                last3 = 1
                if clip == 12:
                    last = 0
                    last3 = 0
                elif clip == 9 and cut >= 80:
                    last = 0
                    last3 = 0
                elif clip == 20 and cut >= 320:
                    last = 0
                    last3 = 0
                elif clip == 3:
                    # One extra clip missing last3 so intact last3 == 18.
                    last3 = 0
                identical = 1 if clip <= unchanged_count else 0
                rows.append(
                    {
                        "clip": clip,
                        "normalized": norm,
                        "cutMs": cut,
                        "refWords": ref_words[clip],
                        "errors": err,
                        "last": last,
                        "last3": last3,
                        "decodeMs": 112 + (clip % 5),
                        "preparedSamples": 160000 - cut * 16,
                        "identical": identical,
                    }
                )
    return rows


def write_csv(path: Path, rows: List[Dict[str, int]], fieldnames: Tuple[str, ...] = COLUMNS) -> None:
    with path.open("w", newline="", encoding="utf-8") as handle:
        writer = csv.DictWriter(handle, fieldnames=fieldnames)
        writer.writeheader()
        writer.writerows(rows)


def run_score(*args: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [sys.executable, str(SCORE_PY), *args],
        capture_output=True,
        text=True,
        check=False,
    )


class ScoreScriptTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.tmp = Path(self._tmp.name)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def test_summary_table_parity_and_per_clip_report(self) -> None:
        csv_path = self.tmp / "results.csv"
        write_csv(csv_path, make_v8_rows())

        proc = run_score(str(csv_path))
        self.assertEqual(proc.returncode, 0, msg=proc.stderr)
        out = proc.stdout

        expected_lines = [
            "set cut words errors WER% final last3 unchanged medianMS lostFinal gainedFinal",
            "original 0 507 59 11.64 19 18 20 114.0 [] []",
            "original 40 507 54 10.65 19 18 16 114.0 [] []",
            "original 80 507 54 10.65 18 17 16 114.0 [9] []",
            "original 160 507 51 10.06 18 17 16 114.0 [9] []",
            "original 320 507 55 10.85 17 16 15 114.0 [9, 20] []",
            "normalized 0 507 61 12.03 19 18 20 114.0 [] []",
            "normalized 40 507 55 10.85 19 18 17 114.0 [] []",
            "normalized 80 507 56 11.05 18 17 16 114.0 [9] []",
            "normalized 160 507 58 11.44 18 17 16 114.0 [9] []",
            "normalized 320 507 60 11.83 17 16 15 114.0 [9, 20] []",
        ]
        for line in expected_lines:
            self.assertIn(line, out)

        self.assertIn("intact-miss set=original clip=12 cutMs=0", out)
        self.assertIn("intact-miss set=normalized clip=12 cutMs=0", out)
        self.assertIn("lost-final set=original clip=9 cutMs=80", out)
        self.assertIn("lost-final set=normalized clip=20 cutMs=320", out)

        # --fail-on-lost-final should exit 1 on these cuts.
        fail_proc = run_score(str(csv_path), "--fail-on-lost-final")
        self.assertEqual(fail_proc.returncode, 1)

    def test_baseline_flags_newly_lost_ending_even_when_wer_improves(self) -> None:
        base_rows = make_v8_rows()
        cand_rows = make_v8_rows()
        for row in cand_rows:
            # Improve aggregate errors on every row where possible.
            if row["errors"] > 0:
                row["errors"] -= 1
            # Regress exactly one ending on original clip 5 at 40 ms.
            if row["normalized"] == 0 and row["clip"] == 5 and row["cutMs"] == 40:
                row["last"] = 0
                row["last3"] = 0

        base_path = self.tmp / "base.csv"
        cand_path = self.tmp / "cand.csv"
        write_csv(base_path, base_rows)
        write_csv(cand_path, cand_rows)

        proc = run_score(str(cand_path), "--baseline", str(base_path), "--fail-on-regression")
        self.assertEqual(proc.returncode, 1)
        self.assertIn("NEWLY LOST ENDINGS vs baseline:", proc.stdout)
        self.assertIn("newly-lost-final set=original clip=5 cutMs=40", proc.stdout)
        self.assertIn("original 40 -20 ", proc.stdout)

    def test_baseline_no_regression_exits_zero(self) -> None:
        base_rows = make_v8_rows()
        cand_rows = make_v8_rows()
        for row in cand_rows:
            if row["errors"] > 0:
                row["errors"] -= 1

        base_path = self.tmp / "base.csv"
        cand_path = self.tmp / "cand.csv"
        write_csv(base_path, base_rows)
        write_csv(cand_path, cand_rows)

        proc = run_score(str(cand_path), "--baseline", str(base_path), "--fail-on-regression")
        self.assertEqual(proc.returncode, 0, msg=proc.stdout + proc.stderr)
        self.assertIn("NEWLY LOST ENDINGS vs baseline: none", proc.stdout)

    def test_mismatched_reference_lengths_cannot_pass_comparison(self):
        rows = make_v8_rows()
        write_csv(self.tmp / "base.csv", rows)
        for row in rows:
            if row["clip"] == 2:
                row["refWords"] += 1
        write_csv(self.tmp / "candidate.csv", rows)
        result = run_score(str(self.tmp / "candidate.csv"), "--baseline",
                           str(self.tmp / "base.csv"), "--fail-on-regression")
        self.assertEqual(result.returncode, 2)

    def test_rejects_invalid_metrics_without_echoing_private_cells(self):
        for key, value in [("last", 2), ("errors", -1), ("decodeMs", "private-phrase")]:
            with self.subTest(key=key):
                rows = make_v8_rows()
                rows[0][key] = value
                path = self.tmp / "bad.csv"
                write_csv(path, rows)
                result = run_score(str(path))
                self.assertEqual(result.returncode, 2)
                self.assertNotIn("private-phrase", result.stderr + result.stdout)

    def test_error_handling(self) -> None:
        # 1. Missing normalized=1 set.
        missing_norm = [r for r in make_v8_rows() if r["normalized"] == 0]
        p1 = self.tmp / "missing_norm.csv"
        write_csv(p1, missing_norm)
        self.assertEqual(run_score(str(p1)).returncode, 2)

        # 2. Missing cutMs=0 control.
        missing_zero = [r for r in make_v8_rows() if r["cutMs"] != 0]
        p2 = self.tmp / "missing_zero.csv"
        write_csv(p2, missing_zero)
        self.assertEqual(run_score(str(p2)).returncode, 2)

        # 3. Duplicate row.
        dup_rows = make_v8_rows()
        dup_rows.append(dict(dup_rows[0]))
        p3 = self.tmp / "dup.csv"
        write_csv(p3, dup_rows)
        self.assertEqual(run_score(str(p3)).returncode, 2)

        # 4. Mismatched baseline keys.
        full_path = self.tmp / "full.csv"
        write_csv(full_path, make_v8_rows())
        short_base = [r for r in make_v8_rows() if r["cutMs"] != 320]
        p4 = self.tmp / "short_base.csv"
        write_csv(p4, short_base)
        self.assertEqual(run_score(str(full_path), "--baseline", str(p4)).returncode, 2)

        # 5. --fail-on-regression without --baseline.
        self.assertEqual(run_score(str(full_path), "--fail-on-regression").returncode, 2)


if __name__ == "__main__":
    unittest.main()
