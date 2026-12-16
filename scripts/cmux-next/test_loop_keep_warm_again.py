#!/usr/bin/env python3
"""keep-warm does not build the tip a second time while its slot is still inside the warm-serve claim limit.

2026-12-16: each tip build took 9-20 min (cargo: the tip's tree is not published yet) and the tip moved 3, 8, 14
and 16 commits meanwhile. keep-warm built it again after each, so the slot sat busy building and was never usable
(a build is served from a slot at most WARM_SERVE_NEAR_COMMITS = 10 commits from its commit).
Leo, 2026-12-16: "these should all be warm and <1min!".
Run: python3 scripts/cmux-next/test_loop_keep_warm_again.py
"""
import importlib.util
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("cmux_next_loop", HERE / "loop.py")
loop = importlib.util.module_from_spec(spec)
spec.loader.exec_module(loop)

IDLE = {"cpu": {"startable": True}}


class BuildAgain(unittest.TestCase):
    def test_a_slot_inside_the_claim_limit_is_left_claimable(self):
        for behind in (3, 8, loop.CLAIM_NEAR_COMMITS):
            self.assertFalse(loop.keep_warm_build_again(behind, IDLE), behind)

    def test_a_slot_past_the_claim_limit_builds_again(self):
        self.assertTrue(loop.keep_warm_build_again(loop.CLAIM_NEAR_COMMITS + 1, IDLE))
        self.assertTrue(loop.keep_warm_build_again(16, IDLE))

    def test_nothing_behind_or_unknown_stops(self):
        self.assertFalse(loop.keep_warm_build_again(0, IDLE))
        self.assertFalse(loop.keep_warm_build_again(None, IDLE))

    def test_swap_pressure_stops(self):
        self.assertFalse(loop.keep_warm_build_again(30, {"cpu": {"startable": True}, "swap": {"pressured": True}}))

    def test_claim_limit_matches_the_serve_queue(self):
        self.assertEqual(loop.CLAIM_NEAR_COMMITS, 10)


if __name__ == "__main__":
    unittest.main()
