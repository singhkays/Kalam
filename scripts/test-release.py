"""Regression checks for release gates, without signing or mounting a disk."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

import verify_release as release


class ReleaseTests(unittest.TestCase):
    timing_cases = [
        "PostRollEarlyExitIntegrationTests/testStalledBackupStopsAtRelativeCapAndKeepsOriginalWorkerEntry",
        "ResumedSpeechEarlyStopTests/testInsertedPauseWithLateTimerWakes",
        "ResumedSpeechEarlyStopTests/testPostKeyUpInsertedPauseExceedingHighSnrGateStopsEarlyWithinEffectiveMax",
    ]

    def timing_report(self, outcome="passed"):
        nodes = [dict(nodeType="Test Case", nodeIdentifier=name + "()", result="Passed")
                 for name in self.timing_cases]
        if outcome == "missing":
            nodes.pop()
        if outcome == "skipped":
            nodes[0]["result"] = "Skipped"
        if outcome == "duplicate":
            nodes.append(nodes[0])
        return json.dumps({"testNodes": [{"children": nodes}]})

    def test_candidate_has_notes(self):
        project = release.NOTES.parents[1] / "Kalam.xcodeproj/project.pbxproj"
        raw = subprocess.check_output(["plutil", "-convert", "json", "-o", "-", project])
        settings = [item.get("buildSettings", {}) for item in json.loads(raw)["objects"].values()]
        production, = [cfg for cfg in settings if cfg.get("PRODUCT_BUNDLE_IDENTIFIER") == "singhkays.Kalam"]
        release.notes_for("v" + production["MARKETING_VERSION"])

    def test_ci_preserves_xcode_and_formatter_failures(self):
        runner = Path(__file__).resolve().with_name("ci-xcode-tests.sh")
        with tempfile.TemporaryDirectory() as folder:
            for name, command in [("xcrun", 'echo "$REPORT"'),
                                  ("xcodebuild", 'exit "$BUILD_STATUS"'),
                                  ("xcbeautify", 'cat; exit "$FORMAT_STATUS"')]:
                stub = Path(folder) / name
                stub.write_text("#!/bin/bash\n" + command + "\n")
                stub.chmod(0o755)
            for build, formatter in [(0, 0), (65, 0), (0, 1), (65, 1)]:
                with self.subTest(build=build, formatter=formatter):
                    env = dict(os.environ, PATH=folder + os.pathsep + os.environ["PATH"],
                               REPORT=self.timing_report(), BUILD_STATUS=str(build), FORMAT_STATUS=str(formatter))
                    result = subprocess.run([str(runner)], cwd=folder, env=env,
                                            capture_output=True, text=True)
                    self.assertEqual(result.returncode == 0, build == formatter == 0)
                    if result.returncode:
                        self.assertIn(f"xcodebuild={build}, xcbeautify={formatter}", result.stdout)

    def test_reruns_use_private_result_bundles_and_read_the_current_run(self):
        runner = Path(__file__).resolve().with_name("ci-xcode-tests.sh")
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            scratch = root / "temporary files"
            scratch.mkdir()
            old = [root / name for name in ("AudioTiming.xcresult", "TestResults.xcresult")]
            for bundle in old:
                bundle.mkdir()
                (bundle / "marker").write_text("original")
            for name, command in [
                ("xcodebuild", """
                    while [[ "$1" != -resultBundlePath && $# -gt 0 ]]; do shift; done
                    mkdir "$2" || exit 65
                    echo "$2" >> builds
                    if [[ -z "$TEST_RUNNER_KALAM_AUDIO_TIMING" ]]; then exit "$REGULAR"; fi
                """),
                ("xcbeautify", "cat"),
                ("xcrun", """
                    path="${!#}"
                    [[ -d "$path" ]] || exit 1
                    echo "$path" >> reads
                    echo "$REPORT"
                """),
            ]:
                stub = root / name
                stub.write_text("#!/bin/bash\n" + command + "\n")
                stub.chmod(0o755)
            for code in (0, 0, 65):
                env = dict(os.environ, PATH=folder + os.pathsep + os.environ["PATH"],
                           TMPDIR=str(scratch), REGULAR=str(code), REPORT=self.timing_report())
                result = subprocess.run([str(runner)], cwd=root, env=env, capture_output=True, text=True)
                self.assertEqual(result.returncode == 0, code == 0, result.stdout)
            builds = (root / "builds").read_text().splitlines()
            self.assertEqual(len(builds), 6)
            self.assertEqual(len(set(builds)), 6)
            self.assertEqual((root / "reads").read_text().splitlines(), builds[::2] + [builds[-1]])
            parents = {Path(bundle).parent for bundle in builds}
            self.assertEqual(len(parents), 3)
            for directory in parents:
                self.assertEqual(directory.parent, scratch)
                self.assertFalse(directory.exists())
            for bundle in old:
                self.assertEqual((bundle / "marker").read_text(), "original")

    def test_audio_deadlines_run_once_in_a_fresh_host_and_must_all_pass(self):
        runner = Path(__file__).resolve().with_name("ci-xcode-tests.sh")
        with tempfile.TemporaryDirectory() as folder:
            calls = Path(folder) / "calls"
            for name, command in [
                ("xcodebuild", 'echo "${TEST_RUNNER_KALAM_AUDIO_TIMING:-normal} $*" >> calls\n'
                               'if [[ -z "$TEST_RUNNER_KALAM_AUDIO_TIMING" ]]; then exit "$REGULAR"; fi'),
                ("xcbeautify", "cat"),
                ("xcrun", 'echo "$REPORT"'),
            ]:
                stub = Path(folder) / name
                stub.write_text("#!/bin/bash\n" + command + "\n")
                stub.chmod(0o755)
            for outcome in ["passed", "missing", "skipped", "duplicate", "regular_failure"]:
                with self.subTest(outcome=outcome):
                    calls.write_text("")
                    env = dict(os.environ, PATH=folder + os.pathsep + os.environ["PATH"],
                               REGULAR="65" if outcome == "regular_failure" else "0",
                               REPORT=self.timing_report(outcome))
                    result = subprocess.run([str(runner)], cwd=folder, env=env, capture_output=True, text=True)
                    self.assertEqual(result.returncode == 0, outcome == "passed", result.stdout)
                    if outcome == "passed":
                        timing, regular = calls.read_text().splitlines()
                        self.assertTrue(timing.startswith("1 "))
                        self.assertTrue(regular.startswith("normal "))
                        self.assertEqual([a for a in timing.split() if a.startswith("-only-testing:")],
                                         ["-only-testing:KalamTests/" + c for c in self.timing_cases])
                        self.assertEqual([a for a in regular.split() if a.startswith("-skip-testing:")],
                                         ["-skip-testing:KalamTests/" + c for c in self.timing_cases])

    def test_missing_blank_placeholder_and_invalid_name(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            with self.assertRaises(FileNotFoundError):
                release.notes_for("v2.0", root)
            for value in ["  ", "## Changes\n- Add release highlights here."]:
                (root / "v2.0.md").write_text(value)
                with self.assertRaises(ValueError):
                    release.notes_for("v2.0", root)
            with self.assertRaises(ValueError):
                release.notes_for("../v2.0", root)

    def test_signed_metadata(self):
        app = dict(CFBundleIdentifier="singhkays.Kalam", CFBundleExecutable="Kalam",
                   CFBundleShortVersionString="1.6", CFBundleVersion="1",
                   NSMicrophoneUsageDescription="Local dictation")
        ent = {"com.apple.security." + suffix: True for suffix in (
            "app-sandbox", "device.audio-input", "files.user-selected.read-only",
            "files.bookmarks.app-scope")}
        release.verify_metadata(app, ent, "v1.6")
        for key in ent:
            with self.subTest(key=key), self.assertRaises(ValueError):
                release.verify_metadata(app, {**ent, key: False}, "v1.6")
        for key in ["network.client", "network.server", "cs.disable-library-validation"]:
            with self.subTest(key=key), self.assertRaises(ValueError):
                release.verify_metadata(app, {**ent, "com.apple.security." + key: True}, "v1.6")
        for key in app:
            with self.subTest(key=key), self.assertRaises(ValueError):
                release.verify_metadata({**app, key: ""}, ent, "v1.6")
        with self.assertRaises(ValueError):
            release.verify_metadata(app, ent, "v1.5")


if __name__ == "__main__":
    unittest.main()
