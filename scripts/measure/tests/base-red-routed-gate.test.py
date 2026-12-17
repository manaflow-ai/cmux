#!/usr/bin/env python3
"""base_red_routed_gate routes a culprit's files to the batch suites and judges its red checks, with no GitHub read."""
from __future__ import annotations

import importlib.util
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
spec = importlib.util.spec_from_file_location("brrg", ROOT / "scripts/measure/base_red_routed_gate.py")
brrg = importlib.util.module_from_spec(spec)
import sys  # noqa: E402
sys.modules["brrg"] = brrg
spec.loader.exec_module(brrg)

Suite = brrg.pmb.Suite
SUITES = {
    "web": Suite(key="web", workflow="ci-web.yml", paths=[]),
    "cmux-tui-sdks": Suite(key="cmux-tui-sdks", workflow="cmux-tui-sdks.yml", paths=["cmux-tui/crates/acpmux/**"]),
    "gallery-health": Suite(key="gallery-health", workflow="gallery-health.yml", paths=["webviews/**"]),
}


class RedSuites(unittest.TestCase):
    def test_batch_checks_name_their_suite_and_others_name_none(self):
        checks = ["cmux-next post-merge batch / web / Web tests › tests/vm-guest-prompt.test.ts",
                  "cmux-next post-merge batch / web / web-typecheck",
                  "cmux-next guards / cmux-next Rust notices generate",
                  "cmux-next post-merge batch / no-such-suite / x"]
        self.assertEqual(brrg.red_suites(checks, SUITES), ["web"])
        self.assertEqual(brrg.red_suites([], SUITES), [])


class Verdict(unittest.TestCase):
    def test_paths_hit_beats_every_change_hit(self):
        route = brrg.routed(["cmux-tui/crates/acpmux/src/lib.rs"], SUITES)
        self.assertEqual(route, {"web": "every", "cmux-tui-sdks": "paths"})
        self.assertEqual(brrg.verdict(["cmux-tui-sdks", "web"], route), "paths")
        self.assertEqual(brrg.verdict(["web"], route), "every")
        self.assertEqual(brrg.verdict(["gallery-health"], route), "missed")
        self.assertEqual(brrg.verdict([], route), "unjudged")


class Minutes(unittest.TestCase):
    def test_median_per_run_skips_skipped_jobs(self):
        def job(name, a, b, c="success"):
            return {"name": name, "conclusion": c, "started_at": f"2026-11-30T03:{a:02d}:00Z",
                    "completed_at": f"2026-11-30T03:{b:02d}:00Z"}
        runs = [
            [job("web / web-typecheck", 0, 4), job("web / Web tests (1/4)", 0, 6), job("gallery-health", 0, 0, "skipped")],
            [job("web / web-typecheck", 0, 2, "failure"), job("plan", 0, 1)],
            [job("web / web-typecheck", 0, 30)],
        ]
        self.assertEqual(brrg.suite_minutes(runs, SUITES), {"web": 10.0})


if __name__ == "__main__":
    unittest.main()
