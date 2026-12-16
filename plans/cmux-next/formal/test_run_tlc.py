#!/usr/bin/env python3
"""Deterministic shell-runner regression; no Java, TLC download or model proof."""

import os
from pathlib import Path
import subprocess
import tempfile
import unittest


RUNNER = Path(__file__).with_name("run-tlc.sh")
EXPECTED = "Error: Invariant DP1_DragPresentation is violated."


class RunnerTest(unittest.TestCase):
    def run_case(self, status, output, mode="buggy"):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            bin_dir = root / "bin"
            bin_dir.mkdir()
            cache = root / "cache"
            cache.mkdir()
            (cache / "tla2tools-1.7.4.jar").touch()
            stubs = {
                "shasum": "exit 0\n",  # synthetic jar fixture only
                "curl": "exit 99\n",  # must never fetch a jar in this test
                "java": (
                    'if [ "$1" = -version ]; then exit 0; fi\n'
                    'printf "%s\\n" "$TLC_TEST_OUTPUT"\n'
                    'exit "$TLC_TEST_STATUS"\n'
                ),
            }
            for name, script in stubs.items():
                stub = bin_dir / name
                stub.write_text("#!/bin/sh\n" + script, encoding="utf-8")
                stub.chmod(0o755)
            env = dict(os.environ, PATH=str(bin_dir) + os.pathsep + os.environ["PATH"],
                       CMUX_TLA_CACHE=str(cache), TMPDIR=str(root),
                       TLC_TEST_STATUS=str(status), TLC_TEST_OUTPUT=output)
            result = subprocess.run(["bash", str(RUNNER), mode], env=env,
                                    capture_output=True, text=True, timeout=10)
            self.assertFalse(list(root.glob("tlc-*")), "temporary TLC data leaked")
            return result

    def test_expected_counterexample(self):
        result = self.run_case(12, EXPECTED)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("OK: buggy model violated DP1_DragPresentation", result.stdout)

    def test_success_or_wrong_invariant_is_not_a_killed_mutant(self):
        for status, output in [(0, "Model checking completed. No error has been found."),
                               (12, "Error: Invariant I1_TabConservation is violated."),
                               (12, "")]:
            with self.subTest(status=status, output=output):
                result = self.run_case(status, output)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("did not produce the expected", result.stderr)

    def test_execution_failures_even_with_expected_text(self):
        for status in (1, 75, 76, 150, 151, 137, 143, 255):
            with self.subTest(status=status):
                result = self.run_case(status, EXPECTED)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(f"TLC exit {status}", result.stderr)

    def test_positive_model_must_pass(self):
        for mode in ("fixed", "live", "respawn"):
            with self.subTest(mode=mode):
                self.assertEqual(self.run_case(0, "success", mode).returncode, 0)
                self.assertNotEqual(self.run_case(12, EXPECTED, mode).returncode, 0)


if __name__ == "__main__":
    unittest.main()
