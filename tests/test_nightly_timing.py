#!/usr/bin/env python3
"""Regression tests for the recorded-duration nightly timing model.

The model is intentionally deterministic for a fixed seed. These tests keep the
PR guard's threshold explicit so a change cannot silently turn the p90 budget
into a percentage-only or seconds-only check.
"""
from __future__ import annotations

import importlib.util
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("nightly_timing", ROOT / "scripts/ci/nightly_timing.py")
assert SPEC and SPEC.loader
timing = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(timing)


class TimingBudget(unittest.TestCase):
    @staticmethod
    def report(p90: float, reach_ok: float = 1.0) -> dict:
        return {"wall_p90_s": p90, "reach_ok": reach_ok}

    def test_absolute_floor_applies_to_short_workflows(self):
        base = self.report(1_000)
        self.assertEqual(timing.regressions(base, self.report(1_120)), [])
        self.assertEqual(len(timing.regressions(base, self.report(1_121))), 1)

    def test_percentage_applies_after_absolute_floor(self):
        base = self.report(2_000)
        self.assertEqual(timing.regressions(base, self.report(2_200)), [])
        self.assertEqual(len(timing.regressions(base, self.report(2_201))), 1)

    def test_success_rate_regression_remains_a_separate_guard(self):
        base = self.report(2_000, reach_ok=0.80)
        self.assertEqual(timing.regressions(base, self.report(2_100, reach_ok=0.77)), [])
        self.assertEqual(len(timing.regressions(base, self.report(2_100, reach_ok=0.76))), 1)


class RecordedDurations(unittest.TestCase):
    def test_simulation_uses_recorded_queue_and_run_seconds(self):
        graph = {
            "build": {"name": "Build", "needs": [], "on_failure": False, "class": "linux", "steps": []},
            "publish": {"name": "Publish", "needs": ["build"], "on_failure": False, "class": "linux", "steps": []},
        }
        history = {
            "build_runs": 10,
            "jobs": {
                "Build": {"ran": 10, "fail": 0, "queue": [7], "run": [11], "steps": {}},
                "Publish": {"ran": 10, "fail": 0, "queue": [13], "run": [17], "steps": {}},
            },
        }
        result = timing.simulate(graph, history, trials=20, targets=["Publish"], seed=3, base=graph)
        self.assertEqual(result["wall_p50_s"], 48)
        self.assertEqual(result["wall_p90_s"], 48)


if __name__ == "__main__":
    unittest.main()
