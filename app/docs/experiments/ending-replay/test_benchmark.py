"""Exercise the public offline benchmark with numeric replay and session records."""
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

from test_score import make_v8_rows

TOOL = Path(__file__).with_name("benchmark.py")
HEADER = "id,firstSpeechMs,insertMs,insertions,words,corrections,recoveryMs"


class BenchmarkTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.base = self.root / "base.json"
        self.candidate = self.root / "candidate.json"
        self.sessions = self.root / "live.csv"
        self.rows = [dict(row, first=1, normalizedWords=10, normalizedErrors=1,
                          cpuUs=1000, footprintBytes=1048576, energyNj=1000000)
                     for row in make_v8_rows()]
        self.data = dict(schema=1, corpus="a"*64, model="v2", modelHash="b"*64,
                         clips=20, cuts=[0, 40, 80, 160, 320], padMs=300,
                         revision="c"*40, rows=self.rows, hardware="Mac14,2", os="26.5", fluidAudio="e"*40)
        self.base.write_text(json.dumps(self.data))

    def invoke(self, *args):
        return subprocess.run([sys.executable, "-B", str(TOOL), *map(str, args)],
                              text=True, capture_output=True)

    def compare(self):
        self.candidate.write_text(json.dumps(self.data))
        return self.invoke("report", self.candidate, "--baseline", self.base, "--fail-on-regression")

    def test_report_separates_reference_from_audio_normalization(self):
        result = self.compare()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("original 0 20 11.64 10.00", result.stdout)
        self.assertIn("normalized 0 20 12.03 10.00", result.stdout)
        self.assertIn("decodes=200", result.stdout)
        self.assertIn("cpuMs=200.0", result.stdout)
        self.assertIn("energyJ=0.200", result.stdout)

    def test_one_lost_ending_fails_despite_net_gain(self):
        for row in self.rows:
            row["errors"] = 0
            row["last"] = 1
        self.rows[4]["last"] = 0
        result = self.compare()
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("lostFinal=[5]", result.stdout)

    def test_incompatible_or_incomplete_results_do_not_pass(self):
        for key, value in (("corpus", "d"*64), ("model", "ultra"), ("modelHash", "d"*64),
                           ("padMs", 100), ("schema", 2), ("clips", 19),
                           ("cuts", [0, 40]), ("rows", self.rows[:-1]), ("rows", [])):
            with self.subTest(key=key):
                original = self.data[key]
                self.data[key] = value
                result = self.compare()
                self.assertEqual(result.returncode, 2)
                self.assertNotIn("Traceback", result.stderr)
                self.data[key] = original

    def test_session_denominators_and_latency_exclude_bad_delivery(self):
        self.sessions.write_text(HEADER + "\n1,20,145,1,100,2,\n2,30,,0,,,\n3,40,,2,,,360\n4,10,205,1,400,3,\n")
        result = self.invoke("sessions", self.sessions, "--expected", 4)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("failed=1 duplicate=1", result.stdout)
        self.assertIn("insertMs n=2 p50=145 p95=205 p99=205", result.stdout)
        self.assertIn("correctionsPer1000=10.00", result.stdout)
        self.assertIn("recoveryMs n=1 p50=360", result.stdout)

    def test_session_errors_and_missing_samples_are_visible(self):
        for row in ("1,2,3,1,4,0,", "2,1,2,0,,,", "2,1,secret,1,3,0,", "2,1,,1,2,3,", ""):
            self.sessions.write_text(HEADER + "\n1,1,10,1,2,0,\n" + row + "\n")
            result = self.invoke("sessions", self.sessions, "--expected", 2)
            self.assertEqual(result.returncode, 2)
            self.assertNotIn("secret", result.stdout + result.stderr)
            self.assertNotIn("Traceback", result.stderr)

    def test_all_failed_is_not_a_success_or_zero_latency(self):
        self.sessions.write_text(HEADER + "\n1,,,0,,,\n")
        result = self.invoke("sessions", self.sessions, "--expected", 1)
        self.assertEqual(result.returncode, 1)
        self.assertIn("insertMs n=0 NA", result.stdout)
        self.assertIn("correctionsPer1000=NA", result.stdout)

    def test_single_failed_delivery_cannot_hide_behind_another_recovery(self):
        base = self.root / "base.csv"
        base.write_text(HEADER + "\n1,,120,1,5,0,\n2,,,0,,,\n")
        self.sessions.write_text(HEADER + "\n1,,,2,,,\n2,,100,1,5,0,\n")
        result = self.invoke("sessions", self.sessions, "--expected", 2, "--baseline", base,
                             "--fail-on-regression")
        self.assertEqual(result.returncode, 1)
        self.assertIn("lostDeliveries=[1]", result.stdout)

    def test_missing_resource_counters_are_not_reported_as_zero(self):
        self.rows[1].update(energyNj=0, footprintBytes=0)
        result = self.compare()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("energyJ=NA", result.stdout)
        self.assertIn("footprintMiB(first/max/last)=NA", result.stdout)

    def test_incompatible_reference_or_probe_data_is_rejected(self):
        for key, value in (("normalizedWords", 11), ("cpuUs", True), ("preparedSamples", 0),
                           ("errors", "private-phrase"), ("first", -1)):
            with self.subTest(key=key):
                old = self.rows[0][key]
                self.rows[0][key] = value
                result = self.compare()
                self.assertEqual(result.returncode, 2)
                self.assertNotIn("private-phrase", result.stderr + result.stdout)
                self.rows[0][key] = old

    def test_incompatible_conditions_are_rejected_even_with_same_word_counts(self):
        for field in ("hardware", "os", "fluidAudio"):
            with self.subTest(field=field):
                old = self.data[field]
                self.data[field] = "d"*40
                result = self.compare()
                self.assertEqual(result.returncode, 2)
                self.data[field] = old

    def test_release_tool_support_compiles_with_current_capture_types(self):
        if sys.platform != "darwin":
            self.skipTest("macOS SDK required")
        result = subprocess.run(["bash", str(TOOL.with_name("replay.sh")), "--check-sources"],
                                capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_explicit_null_baseline_cannot_silently_disable_the_gate(self):
        self.base.write_text("null")
        self.assertEqual(self.compare().returncode, 2)

    def test_bad_schema_and_cut_types_are_invalid_even_without_a_baseline(self):
        for field, value in (("schema", True), ("cuts", [False, 40, 80, 160, 320])):
            with self.subTest(field=field):
                self.candidate.write_text(json.dumps({**self.data, field: value}))
                result = self.invoke("report", self.candidate)
                self.assertEqual(result.returncode, 2)

    def test_wer_increase_fails_with_identical_endings(self):
        self.rows[2]["normalizedErrors"] += 1
        self.assertEqual(self.compare().returncode, 1)

    def test_corpus_identity_covers_order_and_reference_bytes(self):
        from benchmark import fingerprint
        a, b = self.root / "a", self.root / "b"
        a.write_bytes(b"a")
        b.write_bytes(b"bc")
        original = fingerprint([a, b])
        self.assertNotEqual(original, fingerprint([b, a]))
        a.write_bytes(b"ab")
        b.write_bytes(b"c")
        self.assertNotEqual(original, fingerprint([a, b]))
