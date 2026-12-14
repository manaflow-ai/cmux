#!/usr/bin/env python3
"""Detector: a Mac fallback row that never got a runner says "no runner", not a test failure's exit 124.

2026-12-13: at c389be64, 9b950f10 and aa18c494 every Mac fallback row of swift-linux-packages.yml queued for
30 min, ran nothing, and the job printed "failed on Linux and on a fleet Mac (exit 124; the log above names the
worker)" for each: a verdict about the package that was only a queue wait. scripts/ci/mac_fallback_row.py
reads a row's exit and log; the job still fails on a row with no verdict, but names it.
Run: python3 tests/test_mac_fallback_row.py
"""
from __future__ import annotations

import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/mac_fallback_row.py"
WORKFLOW = ROOT / ".github/workflows/swift-linux-packages.yml"

QUEUED = """cmux-ci: step d3807c5e7ce085df78e24ded (light, key cmux-runner-pool-w4a-0053-49173070514-1-7a66e0d823ac)
cmux-ci: step d3807c5e7ce085df78e24ded still queued after 10 min (class light); controller: waiting_for_worker: 17 online worker(s) can run [ci-steps suites]: 16 busy
cmux-ci: step d3807c5e7ce085df78e24ded still queued after 30 min (class light); controller: waiting_for_worker: 16 online worker(s) can run [ci-steps suites]: 14 busy
"""
RAN = """cmux-ci: step 1cfc065354f6881546e67a54 (light, key k)
cmux-ci: step 1cfc065354f6881546e67a54 still queued after 10 min (class light)
Test Suite 'All tests' started
error: testFoo failed
cmux-ci: step 1cfc065354f6881546e67a54 failed on cmux30
"""
NO_TIME = "not run: 120 s of the job's time left\n"


def verdict(rc: int, log: str) -> str:
    with tempfile.NamedTemporaryFile("w", suffix=".log", delete=False) as f:
        f.write(log)
    out = subprocess.run([sys.executable, "-I", str(SCRIPT), str(rc), f.name], capture_output=True, text=True, check=True)
    Path(f.name).unlink()
    return out.stdout.strip()


class MacFallbackRow(unittest.TestCase):
    def test_a_row_that_only_queued_says_no_runner(self):
        self.assertEqual(verdict(124, QUEUED), "no-runner")

    def test_a_row_left_no_time_says_no_runner(self):
        self.assertEqual(verdict(124, NO_TIME), "no-runner")

    def test_a_row_that_ran_and_failed_is_a_failure(self):
        self.assertEqual(verdict(1, RAN), "failed")
        self.assertEqual(verdict(124, RAN), "failed")

    def test_a_row_that_passed(self):
        self.assertEqual(verdict(0, RAN), "passed")

    def test_the_workflow_names_a_row_with_no_runner(self):
        text = WORKFLOW.read_text()
        self.assertIn("scripts/ci/mac_fallback_row.py", text)
        self.assertIn("no-runner)", text)


if __name__ == "__main__":
    unittest.main()
