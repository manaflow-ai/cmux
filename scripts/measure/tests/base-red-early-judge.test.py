#!/usr/bin/env python3
"""base_red_early_judge replays a batch run's jobs: an early-suite red's bisect starts when the fast suites end."""
from __future__ import annotations

import importlib.util
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
spec = importlib.util.spec_from_file_location("brej", ROOT / "scripts/measure/base_red_early_judge.py")
brej = importlib.util.module_from_spec(spec)
spec.loader.exec_module(brej)

JOBS = [
    ("plan", "success", "2026-12-01T01:00:00Z", "2026-12-01T01:01:00Z"),
    ("web / lint", "failure", "2026-12-01T01:01:00Z", "2026-12-01T01:40:00Z"),
    ("tooling-tests / t", "success", "2026-12-01T01:01:00Z", "2026-12-01T01:06:00Z"),
    ("pr-pipeline-linux / linux", "failure", "2026-12-01T01:01:00Z", "2026-12-01T02:45:00Z"),
    ("judge", "success", "2026-12-01T02:46:00Z", "2026-12-01T03:01:00Z"),
]


class Replay(unittest.TestCase):
    def test_the_early_red_starts_at_the_last_fast_suite_end(self):
        r = brej.replay(JOBS, ["web", "tooling-tests"])
        self.assertEqual(r, {"early_judge_start": 40.0, "final_judge_start": 106.0, "judge_minutes": 15.0,
                             "reds": 2, "early_reds": 1})

    def test_an_unjudged_run_is_left_out(self):
        self.assertIsNone(brej.replay([j for j in JOBS if j[0] != "judge"], ["web"]))

    def test_the_summary_prices_one_judge_per_batch(self):
        s = brej.summarize({"1": brej.replay(JOBS, ["web", "tooling-tests"]), "2": None}, 12)
        self.assertEqual((s["runs"], s["early_share"], s["saved_min_per_early_red_median"]), (1, 0.5, 66.0))
        self.assertEqual(s["cost_runner_min_per_day"], 180.0)

    def test_the_early_suites_come_from_the_workflow(self):
        early = brej.early_suites()
        self.assertIn("web", early)
        self.assertNotIn("pr-pipeline-linux", early)


if __name__ == "__main__":
    unittest.main()
