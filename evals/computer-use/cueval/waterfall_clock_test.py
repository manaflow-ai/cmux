# SPDX-License-Identifier: MIT
"""Observed tool wall time must account for concurrent calls."""
import random
import sys
import unittest
from pathlib import Path

if __package__:
    from .waterfall import waterfall
else:
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
    from cueval.waterfall import waterfall


def call(start, latency, name="cmux.cu_screenshot"):
    return {"name": name, "t_use": start, "latency_s": latency}


class WaterfallClockTests(unittest.TestCase):
    def summary(self, calls, end=12):
        return waterfall(calls, {"t_init": 1, "t_result": end}, 2, 0.5)

    def test_disjoint_intervals_preserve_elapsed_time(self):
        w = self.summary([call(2, 2), call(6, 3)])
        self.assertEqual((w["tool_busy_s"], w["tool_overlap_s"]), (5, 0))
        self.assertEqual((w["tool_timed_calls"], w["tool_call_count"]), (2, 2))
        self.assertEqual(w["final_s"], 3.5)

    def test_parallel_calls_use_union_and_latest_result(self):
        # The last listed call finishes before the first one. Both clocks
        # are observed, so the tail starts at 10, not 5.
        w = self.summary([call(2, 8), call(3, 2, "cmux.browser_repl_eval")])
        self.assertEqual(w["final_s"], 2.5)
        self.assertEqual((w["tool_busy_s"], w["tool_overlap_s"]), (8, 2))

    def test_chained_overlaps_nested_and_touching_intervals(self):
        calls = [call(5, 3), call(2, 4), call(3, 1), call(8, 2), call(10, 0)]
        w = self.summary(calls)
        self.assertEqual((w["tool_busy_s"], w["tool_overlap_s"]), (8, 2))
        self.assertEqual((w["tool_timed_calls"], w["tool_call_count"]), (5, 5))
        self.assertEqual(w["final_s"], 2.5)
        self.assertEqual(self.summary(list(reversed(calls)))["tool_busy_s"], 8)

    def test_partial_clock_is_lower_bound_and_tail_unknown(self):
        w = self.summary([call(2, 4), call(None, 3), call(8, None)])
        self.assertEqual((w["tool_busy_s"], w["tool_overlap_s"]), (4, 0))
        self.assertEqual((w["tool_timed_calls"], w["tool_call_count"]), (1, 3))
        self.assertIsNone(w["final_s"])

    def test_unobserved_and_invalid_intervals_are_unknown(self):
        w = self.summary([call(None, None), call(-1, 1), call(3, -1), call(float("inf"), 1)])
        self.assertEqual((w["tool_timed_calls"], w["tool_call_count"]), (0, 4))
        self.assertIsNone(w["tool_busy_s"])
        self.assertIsNone(w["tool_overlap_s"])
        self.assertIsNone(w["final_s"])

    def test_integer_interval_oracle(self):
        rng = random.Random(42)
        for _ in range(200):
            calls = [call(rng.randrange(20), rng.randrange(8)) for _ in range(rng.randrange(12))]
            rng.shuffle(calls)
            occupied = {tick for c in calls for tick in range(c["t_use"], c["t_use"] + c["latency_s"])}
            w = self.summary(calls, end=30)
            self.assertEqual(w["tool_busy_s"], len(occupied))
            self.assertEqual(w["tool_overlap_s"], sum(c["latency_s"] for c in calls) - len(occupied))

    def test_zero_calls_are_observed_zero(self):
        w = self.summary([])
        self.assertEqual((w["tool_busy_s"], w["tool_overlap_s"]), (0, 0))
        self.assertEqual((w["tool_timed_calls"], w["tool_call_count"]), (0, 0))
        self.assertEqual(w["final_s"], 11.5)


if __name__ == "__main__":
    unittest.main()
