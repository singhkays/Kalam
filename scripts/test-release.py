"""Regression checks for release gates, without signing or mounting a disk."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

import verify_release as release


class ReleaseTests(unittest.TestCase):
    def test_candidate_has_notes(self):
        project = release.NOTES.parents[1] / "Kalam.xcodeproj/project.pbxproj"
        raw = subprocess.check_output(["plutil", "-convert", "json", "-o", "-", project])
        settings = [item.get("buildSettings", {}) for item in json.loads(raw)["objects"].values()]
        production, = [cfg for cfg in settings if cfg.get("PRODUCT_BUNDLE_IDENTIFIER") == "singhkays.Kalam"]
        release.notes_for("v" + production["MARKETING_VERSION"])

    def test_ci_preserves_xcode_and_formatter_failures(self):
        runner = Path(__file__).resolve().with_name("ci-xcode-tests.sh")
        with tempfile.TemporaryDirectory() as folder:
            for name, command in [("xcodebuild", 'exit "$BUILD_STATUS"'),
                                  ("xcbeautify", 'cat; exit "$FORMAT_STATUS"')]:
                stub = Path(folder) / name
                stub.write_text("#!/bin/bash\n" + command + "\n")
                stub.chmod(0o755)
            for build, formatter in [(0, 0), (65, 0), (0, 1), (65, 1)]:
                with self.subTest(build=build, formatter=formatter):
                    env = dict(os.environ, PATH=folder + os.pathsep + os.environ["PATH"],
                               BUILD_STATUS=str(build), FORMAT_STATUS=str(formatter))
                    result = subprocess.run([str(runner)], cwd=folder, env=env,
                                            capture_output=True, text=True)
                    self.assertEqual(result.returncode == 0, build == formatter == 0)
                    if result.returncode:
                        self.assertIn(f"xcodebuild={build}, xcbeautify={formatter}", result.stdout)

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
