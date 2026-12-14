#!/usr/bin/env python3
"""The warm-slot simulator still reproduces the lease log, and no policy's simulated warm-hit rate drops below the rate
recorded when it was last measured. A routing or disk-floor change that lowers the hit rate turns this red.

    python3 scripts/cmux-next/tests/test_warm_slot_sim.py

Leo, 2026-12-14: "you guys need to get into the habit of doing faster-than-real-time sims and benches ... use them to
time virtual clocks and simulate far more often".
"""
import importlib.util
import sys
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent.parent / "warm_slot_sim.py"

# Mean over seeds 0-19 of the 3-day window before cmux-infra#7487, at the shipped floors (30 / 60 GiB) and 6 GB/h CI
# burn on the M6s. Raise a number when a change raises it; never lower one to make a change pass.
BASELINE = {"old": 0.331, "nearest": 0.357, "evict": 0.334}
SLACK = 0.005


def load():
    spec = importlib.util.spec_from_file_location("warm_slot_sim", SCRIPT)
    mod = importlib.util.module_from_spec(spec)
    sys.modules["warm_slot_sim"] = mod
    spec.loader.exec_module(mod)
    return mod


class WarmSlotSim(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.sim = load()
        fx = cls.sim.load()
        cls.before = [lease for lease in fx["leases"] if lease["t"] < fx["merge_s"]]
        cls.observed = sum(lease["hit"] for lease in cls.before) / len(cls.before)

    def test_old_policy_reproduces_the_log(self):
        # The model is only worth its verdicts while the old policy lands near what the log saw.
        self.assertAlmostEqual(self.sim.mean_rate("old", self.before), self.observed, delta=0.05)

    def test_no_policy_drops_below_its_recorded_rate(self):
        for policy, floor in BASELINE.items():
            with self.subTest(policy=policy):
                self.assertGreaterEqual(self.sim.mean_rate(policy, self.before), floor - SLACK)

    def test_nearest_routing_beats_the_old_order(self):
        self.assertGreater(self.sim.mean_rate("nearest", self.before), self.sim.mean_rate("old", self.before))

    def test_replay_is_deterministic(self):
        a = self.sim.simulate("evict", self.before, seed=3)
        b = self.sim.simulate("evict", self.before, seed=3)
        self.assertEqual(a, b)

    def test_evict_frees_disk_under_the_floor_only(self):
        hot = self.sim.simulate("evict", self.before, burn={"m6": 9.0})
        cool = self.sim.simulate("evict", self.before, burn={"m6": 0.0, "m4": 0.0, "m4pro": 0.0, "ultra": 0.0})
        self.assertGreater(hot["evictions"], 0)
        self.assertEqual(cool["evictions"], 0)

    def test_ci_disk_side_is_scored(self):
        # At 9 GB/h of CI burn on the small-disk Macs, evict-coldest trades warm hits for CI jobs that would fail for
        # disk; at 6 GB/h (measured) it frees disk no job needed. Both sides land in cost_min.
        hot = {"burn": {"m6": 9.0}, "job_gb": 15.0}
        self.assertGreater(self.sim.mean_of("nearest", self.before, "ci_failed", seeds=range(5), **hot),
                           self.sim.mean_of("evict", self.before, "ci_failed", seeds=range(5), **hot))
        self.assertLess(self.sim.mean_of("nearest", self.before, "cost_min", seeds=range(5)),
                        self.sim.mean_of("evict", self.before, "cost_min", seeds=range(5)))


if __name__ == "__main__":
    unittest.main()
