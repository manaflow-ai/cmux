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
        self.assertEqual(bench.late("stream-one", phase), 8.9)


class Response(unittest.TestCase):
    """A response is the phase's frames until something moved, however many turns that took."""

    # The keyboard coming up on a simulator slot, 2026-12-10: the turn that takes focus
    # (37.2 ms), then the system's that builds the keyboard (56.1 ms); the composer first
    # moved in the second one's frame. Nothing was late after it.
    KEYBOARD = {"cpuLate60MsPerSecond": 37.9, "cpuLate60Ms": (37.2 - FRAME) + (56.1 - FRAME), "cpuSeconds": 1.58,
                "seconds": 2.2, "cpuMaxMs": 56.1, "cpuOver60Frames": 2,
                "cpuLeadMs": 93.3, "cpuLeadLate60Ms": (37.2 - FRAME) + (56.1 - FRAME), "cpuLeadOver60Frames": 2}

    def test_both_turns_of_a_response_are_left_out_of_what_is_late_after_it(self):
        self.assertAlmostEqual(bench.late("keyboard-open", self.KEYBOARD), 0.0, places=6)
        self.assertEqual(bench.late_frames("keyboard-open", self.KEYBOARD), 0)

    def test_a_response_is_held_to_its_bar_as_a_whole(self):
        metrics = dict(self.KEYBOARD, cpuLateHeld=0.0, cpuLateFramesHeld=0)
        self.assertEqual(bench.check(pooled("keyboard", "keyboard-open", metrics)), [])
        slow = dict(metrics, cpuLeadMs=131.0)
        misses = bench.check(pooled("keyboard", "keyboard-open", slow))
        self.assertEqual(len(misses), 1, misses)
        self.assertIn("131 ms of main thread before anything moved", misses[0])

    def test_a_late_frame_after_the_response_still_counts(self):
        # One more late frame, once the keyboard was moving.
        phase = dict(self.KEYBOARD, cpuLate60Ms=self.KEYBOARD["cpuLate60Ms"] + 10.0, cpuOver60Frames=3)
        self.assertAlmostEqual(bench.late("keyboard-open", phase), 10.0 / 1.58, places=6)
        self.assertEqual(bench.late_frames("keyboard-open", phase), 1)

    def test_a_phase_that_answers_nothing_has_no_response_to_leave_out(self):
        phase = dict(self.KEYBOARD)
        self.assertEqual(bench.late_frames("stream-one", phase), 2)
        self.assertEqual(bench.late("stream-one", phase), 37.9)

    def test_an_older_result_leaves_out_one_turn(self):
        phase = {"cpuLate60MsPerSecond": 8.9, "seconds": 1.75, "cpuMaxMs": 25.3, "cpuOver60Frames": 2}
        self.assertEqual(bench.late_frames("keyboard-close", phase), 1)
        self.assertIsNone(bench.late_frames("keyboard-close", {"cpuMaxMs": 25.3}))


class NoLateFrames(unittest.TestCase):
    """No frame takes more main-thread time than a 60 Hz frame has, outside a response."""

    def test_one_late_frame_misses_even_under_the_rate(self):
        # A 45 s fling with one frame of 17.1 ms: 0.01 ms/s, far under the rate's bar.
        misses = bench.check(pooled("history", "fling-older", {"cpuLateHeld": 0.01, "cpuLateFramesHeld": 1}))
        self.assertEqual(len(misses), 1, misses)
        self.assertIn("1 frames took more main-thread time", misses[0])

    def test_no_late_frame_passes(self):
        self.assertEqual(bench.check(pooled("history", "fling-older", {"cpuLateHeld": 0.0, "cpuLateFramesHeld": 0})), [])


class OtherPages(unittest.TestCase):
    """What the pages under other tabs did while a phase ran is listed: the worst of the runs."""

    def run_of(self, bodies: int) -> dict:
        return {"scenario": "reading", "phases": [{"name": "stream-flinging", "otherPageBodies": bodies,
                                                    "otherPages": {"ws.list.body": bodies, "ws.apply": bodies}}]}

    def test_the_table_lists_the_worst_run(self):
        pooled = bench.pool([self.run_of(0), self.run_of(2), self.run_of(0)])
        self.assertEqual(pooled["phases"][("reading", "stream-flinging")]["otherPageBodies"], 2)
        table = bench.markdown(["head"], {"head": pooled})
        self.assertIn("other pages' bodies", table.split("\n")[0])

    def test_a_pass_is_listed_and_misses_no_target(self):
        self.assertEqual(bench.check(bench.pool([self.run_of(2)])), [])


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


class LateFrameDetail(unittest.TestCase):
    """Each late frame is printed with what the host did during it and where the main thread was."""

    RESULT = {"scenario": "history", "phases": [
        {"name": "deep-older", "hostWaitMsPerSecond": 31.5, "hostPerformanceShare": 0.42, "cpuOver60Frames": 1, "lateFrames": [
            {"t": 1.98, "ms": 35.2, "intervalMs": 134.0, "response": False, "hostWaitMs": 61.4, "hostPerformanceShare": 0.31,
             "stacks": ["a;b;c;d;e;f;g;makeCell 9", "a;b;layout 2"]}]},
        {"name": "deep-rest", "lateFrames": []},
        {"name": "fling-older"},
    ]}

    def test_a_late_frame_says_when_how_long_and_what_the_host_did(self):
        text = bench.late_frames_detail([self.RESULT])
        self.assertIn("history/deep-older (run 1): 1 late frame(s); host: threads waited 31.5 ms/s for a core, 42% of CPU time on performance cores", text)
        self.assertIn("t=1.980 s  35.2 ms of main thread in a 134.0 ms interval (frame); waited 61.4 ms for a core; 31% on performance cores", text)

    def test_its_stacks_show_the_innermost_functions_and_their_time(self):
        text = bench.late_frames_detail([self.RESULT], stack_frames=3)
        self.assertIn("  18 ms  f > g > makeCell", text)
        self.assertIn("   4 ms  a > b > layout", text)

    def test_the_functions_most_often_on_its_stack_come_first(self):
        result = {"scenario": "top", "phases": [{"name": "top-tap", "lateFrames": [
            {"t": 1.5, "ms": 48.0, "intervalMs": 80.9, "response": False, "on": ["cellForItemAt (App) 30", "-[CALayer display] (QuartzCore) 12"],
             "stacks": ["a;b 1"]}]}]}
        lines = bench.late_frames_detail([result]).split("\n")
        self.assertEqual(lines[2], "      on the stack (ms): 30 cellForItemAt (App); 12 -[CALayer display] (QuartzCore)")
        self.assertIn("2 ms  a > b", lines[3])

    def test_phases_without_late_frames_print_nothing(self):
        self.assertNotIn("deep-rest", bench.late_frames_detail([self.RESULT]))
        self.assertEqual(bench.late_frames_detail([{"scenario": "open", "phases": [{"name": "open-cold"}]}]), "")

    def test_a_result_without_the_hosts_figures_still_prints(self):
        old = {"scenario": "keyboard", "phases": [{"name": "keyboard-open", "lateFrames": [{"t": 0.1, "ms": 60.0, "intervalMs": 101.0, "response": True}]}]}
        text = bench.late_frames_detail([old])
        self.assertIn("keyboard/keyboard-open (run 1): 1 late frame(s)\n", text + "\n")
        self.assertIn("(response)", text)
        self.assertNotIn("waited", text)

    def test_the_hosts_figures_never_change_the_verdict(self):
        # A late frame on a busy host is still a miss: the figures say which run to repeat.
        misses = bench.check(pooled("history", "deep-older", {"cpuLateHeld": 0.0, "cpuLateFramesHeld": 1, "hostWaitMsPerSecond": 900.0}))
        self.assertEqual(len(misses), 1, misses)


if __name__ == "__main__":
    unittest.main()
