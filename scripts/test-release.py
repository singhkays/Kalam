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

    launch_case = "LiveAppLaunchTests/testLaunchInstallsSettingsAction"
    report_stub = 'if [[ "${!#}" == */LiveApp.xcresult ]]; then echo "$LIVE_REPORT"; else echo "$REPORT"; fi'

    def report(self, cases, outcome="passed"):
        nodes = [dict(nodeType="Test Case", nodeIdentifier=name + "()", result="Passed")
                 for name in cases]
        if outcome == "missing":
            nodes.pop()
        if outcome == "skipped":
            nodes[0]["result"] = "Skipped"
        if outcome == "wrong":
            nodes[0]["nodeIdentifier"] = "AppLaunchTests/testDebugHostLaunchPolicy()"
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
            for name, command in [("xcrun", self.report_stub),
                                  ("xcodebuild", 'exit "$BUILD_STATUS"'),
                                  ("xcbeautify", 'cat; exit "$FORMAT_STATUS"')]:
                stub = Path(folder) / name
                stub.write_text("#!/bin/bash\n" + command + "\n")
                stub.chmod(0o755)
            for build, formatter in [(0, 0), (65, 0), (0, 1), (65, 1)]:
                with self.subTest(build=build, formatter=formatter):
                    env = dict(os.environ, PATH=folder + os.pathsep + os.environ["PATH"],
                               REPORT=self.report(self.timing_cases), LIVE_REPORT=self.report([self.launch_case]),
                               BUILD_STATUS=str(build), FORMAT_STATUS=str(formatter))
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
            old = [root / name for name in ("AudioTiming.xcresult", "TestResults.xcresult", "LiveApp.xcresult")]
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
                """ + self.report_stub),
            ]:
                stub = root / name
                stub.write_text("#!/bin/bash\n" + command + "\n")
                stub.chmod(0o755)
            for code in (0, 0, 65):
                env = dict(os.environ, PATH=folder + os.pathsep + os.environ["PATH"],
                           TMPDIR=str(scratch), REGULAR=str(code), REPORT=self.report(self.timing_cases),
                           LIVE_REPORT=self.report([self.launch_case]))
                result = subprocess.run([str(runner)], cwd=root, env=env, capture_output=True, text=True)
                self.assertEqual(result.returncode == 0, code == 0, result.stdout)
            builds = (root / "builds").read_text().splitlines()
            self.assertEqual(len(builds), 8)
            self.assertEqual(len(set(builds)), 8)
            # Two successful runs read the timing and launch bundles. The last
            # run stops at the regular suite and reads its failure summary.
            expected_reads = [path for path in builds if Path(path).name != "TestResults.xcresult"]
            self.assertEqual((root / "reads").read_text().splitlines(), expected_reads + [builds[-1]])
            parents = {Path(bundle).parent for bundle in builds}
            self.assertEqual(len(parents), 3)
            for directory in parents:
                self.assertEqual(directory.parent, scratch)
                self.assertFalse(directory.exists())
            for bundle in old:
                self.assertEqual((bundle / "marker").read_text(), "original")

    def test_audio_and_live_launch_require_separate_hosts_and_exact_passes(self):
        runner = Path(__file__).resolve().with_name("ci-xcode-tests.sh")
        with tempfile.TemporaryDirectory() as folder:
            calls = Path(folder) / "calls"
            for name, command in [
                ("xcodebuild", """
                    echo "$TEST_RUNNER_KALAM_AUDIO_TIMING:$TEST_RUNNER_KALAM_LIVE_APP $*" >> calls
                    if [[ -n "$TEST_RUNNER_KALAM_LIVE_APP" ]]; then exit "$LIVE"; fi
                    if [[ -z "$TEST_RUNNER_KALAM_AUDIO_TIMING" ]]; then exit "$REGULAR"; fi
                """),
                ("xcbeautify", "cat"),
                ("xcrun", self.report_stub),
            ]:
                stub = Path(folder) / name
                stub.write_text("#!/bin/bash\n" + command + "\n")
                stub.chmod(0o755)
            for outcome in ("passed", "missing", "skipped", "duplicate", "regular_failure",
                            "live_missing", "live_skipped", "live_duplicate", "live_wrong", "live_failure"):
                with self.subTest(outcome=outcome):
                    calls.write_text("")
                    env = dict(os.environ, PATH=folder + os.pathsep + os.environ["PATH"],
                               TEST_RUNNER_KALAM_AUDIO_TIMING="unexpected", TEST_RUNNER_KALAM_LIVE_APP="unexpected",
                               LIVE="65" if outcome == "live_failure" else "0",
                               REGULAR="65" if outcome == "regular_failure" else "0",
                               REPORT=self.report(self.timing_cases, outcome),
                               LIVE_REPORT=self.report([self.launch_case], outcome.removeprefix("live_")))
                    result = subprocess.run([str(runner)], cwd=folder, env=env, capture_output=True, text=True)
                    self.assertEqual(result.returncode == 0, outcome == "passed", result.stdout)
                    if outcome == "passed":
                        timing, regular, live = calls.read_text().splitlines()
                        self.assertTrue(timing.startswith("1: "))
                        self.assertTrue(regular.startswith(": "))
                        self.assertTrue(live.startswith(":1 "))
                        self.assertEqual([a for a in timing.split() if a.startswith("-only-testing:")],
                                         ["-only-testing:KalamTests/" + c for c in self.timing_cases])
                        self.assertEqual([a for a in regular.split() if a.startswith("-skip-testing:")],
                                         ["-skip-testing:KalamTests/" + c for c in self.timing_cases + [self.launch_case]])
                        self.assertEqual([a for a in live.split() if a.startswith("-only-testing:")],
                                         ["-only-testing:KalamTests/" + self.launch_case])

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
