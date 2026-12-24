#!/usr/bin/env python3
"""Focused tests for the launch-budget host gate (CPU idle, never a load average)."""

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
    def test_a_known_cpu_with_no_idle_skips_and_an_idle_one_runs(self):
        self.assertTrue(gate.should_skip(0.0))
        self.assertTrue(gate.should_skip(5.0))
        self.assertFalse(gate.should_skip(5.1))
        self.assertFalse(gate.should_skip(None))

    def test_main_records_the_four_figures_and_the_skip_decision(self):
        r = {"cpu_idle_pct": 2.0, "ram_unused_gb": 12.5, "swap_used_gb": 1.0, "disk_free_gb": 300.0, "cpus": 15}
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory, "output")
            summary = Path(directory, "summary")
            self.assertEqual(gate.main(["--output", str(output), "--summary", str(summary)], read=lambda: r), 0)
            receipt = output.read_text()
            self.assertIn("skip=true", receipt)
            self.assertIn("cpu_idle_pct=2.0", receipt)
            self.assertIn("ram_unused_gb=12.5", receipt)
            self.assertIn("swap_used_gb=1.0", receipt)
            self.assertIn("disk_free_gb=300.0", receipt)
            self.assertNotIn("load", receipt)
            self.assertIn("CPU 2% idle, RAM 12.5 GB unused, swap 1 GB used, disk 300 GB free", summary.read_text())
            self.assertIn("skipped launch-time budget", summary.read_text())

    def test_the_reader_reads_this_host_and_never_raises(self):
        r = gate.host_headline.read(0.05)
        self.assertEqual(set(r), {"cpu_idle_pct", "ram_unused_gb", "swap_used_gb", "disk_free_gb", "cpus"})
        self.assertEqual(gate.host_headline.text({}), "CPU ? idle, RAM ? unused, swap ? used, disk ? free")

    def test_linux_cpu_idle_reads_the_tick_delta(self):
        reads = iter([(1000.0, 800.0), (1400.0, 1000.0)])
        with mock.patch.object(gate.host_headline.sys, "platform", "linux"):
            self.assertEqual(gate.host_headline.cpu_idle_pct(0, sleep=lambda s: None, ticks=lambda: next(reads)), 50.0)

