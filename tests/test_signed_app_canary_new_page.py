"""Preserve the New Tab acceptance budget while allowing the CLI to explain a refusal."""
from pathlib import Path
import runpy
import subprocess
import time
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
CANARY = runpy.run_path(str(ROOT / "scripts/cmux-next/signed-app-canary-checks.py"))


class Deadline(unittest.TestCase):
    def test_success_keeps_existing_budget(self):
        with mock.patch.object(time, "monotonic", side_effect=[0, 1]), mock.patch.object(
                subprocess, "run", return_value=subprocess.CompletedProcess([], 0, "", "")) as run:
            CANARY["new_page"]("cmux", "socket")
        self.assertEqual(run.call_args.kwargs["timeout"], 55)
        self.assertIn("--json", run.call_args.args[0])

    def test_slow_success_fails(self):
        with mock.patch.object(time, "monotonic", side_effect=[0, 31]), mock.patch.object(
                subprocess, "run", return_value=subprocess.CompletedProcess([], 0, "", "")):
            with self.assertRaisesRegex(CANARY["Failed"], "budget 30s"):
                CANARY["new_page"]("cmux", "socket")

    def test_refusal_is_preserved(self):
        with mock.patch.object(time, "monotonic", side_effect=[0, 45]), mock.patch.object(
                subprocess, "run", return_value=subprocess.CompletedProcess(
                    [], 1, '{"not_run_waited_ms":45000}', "generic error")):
            with self.assertRaisesRegex(CANARY["Failed"], "not_run_waited_ms"):
                CANARY["new_page"]("cmux", "socket")

    def test_hung_subprocess_still_times_out(self):
        with mock.patch.object(time, "monotonic", return_value=0), mock.patch.object(
                subprocess, "run", side_effect=subprocess.TimeoutExpired(["cmux"], 55)):
            with self.assertRaises(subprocess.TimeoutExpired):
                CANARY["new_page"]("cmux", "socket")

    def test_failed_canary_samples_the_live_app_before_teardown(self):
        shell = (ROOT / "scripts/smoke-signed-app-cli.sh").read_text(encoding="utf-8")
        block = shell.split('STEP="canary: window, New Tab, agent prompt"', 1)[1]
        block = block.split('STEP="canary: ${CANARY_SECONDS}s with no crash"', 1)[0]
        self.assertIn('kill -0 "$APP_PID"', block)
        self.assertLess(block.index('/usr/bin/sample "$APP_PID"'), block.index('fail "a canary check failed"'))


if __name__ == "__main__":
    unittest.main()
