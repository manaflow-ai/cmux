#!/usr/bin/env python3
"""The Chief conversation bench's summary holds each phase to the right number.

Run on Linux: python3 -I tests/test_ios_chief_bench_summary.py
"""

from __future__ import annotations

import importlib.util
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "cmux-next-ios/scripts/chief-bench.py"

spec = importlib.util.spec_from_file_location("chief_bench", SCRIPT)
assert spec and spec.loader
bench = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bench)

FRAME = 1000.0 / 60


def pooled(scenario: str, phase: str, metrics: dict) -> dict:
    return {"phases": {(scenario, phase): metrics}, "limits": {"windowCap": 1500, "windowSlack": 200}, "order": [(scenario, phase)]}


class ResponseTurn(unittest.TestCase):
    """A phase that answers one action in one long turn is held to its lateness without that turn."""

    def test_an_open_whose_only_late_frame_is_its_response_turn_is_not_late_after_it(self):
        # An open on a simulator slot, 2026-12-10: one frame of 417.9 ms, nothing else late. Its
        # rate is over the frames' 3.73 s; the phase's wall time was 5.02 s. Taking the turn out
        # of `rate * wall time` read 27.5 ms/s "after its response turn".
        late_ms = 417.9 - FRAME
        phase = {"cpuLate60MsPerSecond": late_ms / 3.73, "cpuLate60Ms": late_ms, "cpuSeconds": 3.73,
                 "seconds": 5.015, "cpuMaxMs": 417.9, "cpuOver60Frames": 1}
        self.assertAlmostEqual(bench.late("open-cold", phase), 0.0, places=6)

    def test_what_is_late_beside_the_turn_still_counts_over_the_frames_span(self):
        # The keyboard coming up: a 28.2 ms turn, then the 82.7 ms one.
        late_ms = (82.7 - FRAME) + (28.2 - FRAME)
        phase = {"cpuLate60MsPerSecond": late_ms / 1.57, "cpuLate60Ms": late_ms, "cpuSeconds": 1.57,
                 "seconds": 2.199, "cpuMaxMs": 82.7, "cpuOver60Frames": 2}
        self.assertAlmostEqual(bench.late("keyboard-open", phase), (28.2 - FRAME) / 1.57, places=6)

    def test_a_result_without_the_total_takes_one_late_frame_as_the_turn(self):
        phase = {"cpuLate60MsPerSecond": 107.46, "seconds": 5.015, "cpuMaxMs": 417.9, "cpuOver60Frames": 1}
        self.assertEqual(bench.late("open-cold", phase), 0.0)

    def test_a_result_without_the_total_and_more_late_frames_keeps_the_upper_bound(self):
        phase = {"cpuLate60MsPerSecond": 49.47, "seconds": 2.199, "cpuMaxMs": 82.66, "cpuOver60Frames": 2}
        expected = (49.47 * 2.199 - (82.66 - FRAME)) / 2.199
        self.assertAlmostEqual(bench.late("keyboard-open", phase), expected, places=6)
        self.assertGreater(bench.late("keyboard-open", phase), (28.2 - FRAME) / 1.57)

    def test_any_other_phase_is_held_to_its_lateness_as_it_is(self):
        phase = {"cpuLate60MsPerSecond": 8.9, "cpuLate60Ms": 14.2, "cpuSeconds": 1.6, "seconds": 1.75,
                 "cpuMaxMs": 25.3, "cpuOver60Frames": 2}
        self.assertEqual(bench.late("keyboard-close", phase), 8.9)


class TopTap(unittest.TestCase):
    """After a status-bar tap's scroll is at the top of what is loaded, nothing may move."""

    def test_a_row_that_moved_after_the_top_misses(self):
        misses = bench.check(pooled("top", "top-tap", {"topRestShiftMax": 61.33, "cpuLateHeld": 0.0}))
        self.assertEqual(len(misses), 1, misses)
        self.assertIn("top/top-tap", misses[0])
        self.assertIn("61.33", misses[0])

    def test_a_transcript_that_jumped_away_misses(self):
        # The page landed, the scroll animation wrote its own offset, the next page was asked for:
        # frames that share no row with the rows at the top (2026-12-10, before the fix).
        misses = bench.check(pooled("top", "top-tap", {"topRestShiftMax": 0.33, "topRestLostFrames": 14, "cpuLateHeld": 0.0}))
        self.assertEqual(len(misses), 1, misses)
        self.assertIn("14 frames", misses[0])

    def test_rows_that_stayed_put_pass(self):
        self.assertEqual(bench.check(pooled("top", "top-tap", {"topRestShiftMax": 0.33, "topRestLostFrames": 0, "cpuLateHeld": 0.0})), [])

    def test_only_the_tap_phases_are_held_to_it(self):
        # A fling that reaches the top and bounces is the reader's own motion.
        self.assertEqual(bench.check(pooled("history", "fling-older", {"topRestShiftMax": 80.0, "topRestLostFrames": 9, "cpuLateHeld": 0.0})), [])


if __name__ == "__main__":
    unittest.main()
