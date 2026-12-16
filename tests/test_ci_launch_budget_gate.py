#!/usr/bin/env python3
"""Focused tests for the busy-host launch-budget gate."""

from __future__ import annotations

import importlib.util
import tempfile
import unittest
from pathlib import Path
from unittest import mock


ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location(
    "launch_budget_gate", ROOT / "scripts/ci/launch_budget_gate.py"
)
assert SPEC and SPEC.loader
gate = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(gate)


class LaunchBudgetGate(unittest.TestCase):
    def test_a_fully_busy_cpu_skips_and_a_spare_one_runs(self):
        self.assertTrue(gate.should_skip(95.0))
        self.assertTrue(gate.should_skip(100.0))
        self.assertFalse(gate.should_skip(94.9))
        self.assertFalse(gate.should_skip(None))

    def test_the_cpu_read_is_a_percent_or_none(self):
        busy, _ = gate.read_cpu()
        self.assertTrue(busy is None or 0.0 <= busy <= 100.0, busy)

    def test_main_records_the_cpu_and_skip_decision(self):
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory, "output")
            summary = Path(directory, "summary")
            with mock.patch.object(gate, "read_cpu", return_value=(98.5, 15)):
                self.assertEqual(gate.main(["--output", str(output), "--summary", str(summary)]), 0)
            self.assertIn("skip=true", output.read_text())
            self.assertIn("cpu_busy_pct=98.5", output.read_text())
            self.assertIn("threshold_pct=95", output.read_text())
            self.assertIn("skipped launch-time budget", summary.read_text())


if __name__ == "__main__":
    unittest.main()
