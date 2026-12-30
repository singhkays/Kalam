"""Check the public runner's exit codes without downloading models or building."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

RUNNER = Path(__file__).resolve().with_name("parakeet-smoke.sh")
CASE = "Test Case '-[KalamTests.RealModelSmokeTests testParakeetV2Smoke]' "
PASS = CASE + "passed (0.01 seconds)."
SKIP = CASE + "skipped (0.01 seconds)."
SUITE = "Test Suite 'RealModelSmokeTests' passed at 12:00:00."


class SmokeRunnerTests(unittest.TestCase):
    def test_exit_codes(self):
        scenarios = [
            ([PASS, SUITE], 0, 0),
            ([CASE + "failed (0.01 seconds)."], 65, 1),
            ([SKIP, SUITE], 0, 2),
            ([PASS, "** TEST FAILED **"], 65, 1),
            (["error: cannot compile"], 65, 1),
            ([PASS, CASE + "failed (0.01 seconds)."], 0, 1),
            (["Test case 'RealModelSmokeTests.testExample()' passed on 'My Mac'"], 0, 0),
            (["Test Suite 'OtherRealModelSmokeTests' passed"], 0, 2),
        ]
        with tempfile.TemporaryDirectory() as folder:
            stub = Path(folder) / "xcodebuild"
            stub.write_text('#!/bin/bash\ncat\nexit "$STATUS"\n')
            stub.chmod(0o755)
            for lines, code, expected in scenarios:
                with self.subTest(lines=lines):
                    env = dict(os.environ, PATH=folder + os.pathsep + os.environ["PATH"],
                               TMPDIR=folder, STATUS=str(code))
                    result = subprocess.run([str(RUNNER)], input="\n".join(lines) + "\n",
                                            capture_output=True, text=True, env=env)
                    self.assertEqual(result.returncode, expected, result.stdout + result.stderr)


if __name__ == "__main__":
    unittest.main()
