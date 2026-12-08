#!/usr/bin/env python3
"""scripts/cmux-next/action_stages.py: the pure reductions of a staged action's rounds (no app, no fleet).

A row's summary must name the stage the time went to, say when an action waited for something before it applied
locally, and never read a round that did not run as a fast one.
"""

from __future__ import annotations

import os, sys, unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "scripts", "cmux-next"))
import action_stages as stages  # noqa: E402
import large_session_lane_stages as lane  # noqa: E402


def reply(local_in_turn=True, wait=1.0, frames=1, missing=(), **ms):
    base = {"dispatched": 0.2, "handler": 2.0, "local": 2.0, "commit": 6.0, "chrome": 14.0, "work_done": 40.0, "ack": 45.0,
            "content": 180.0, "focus": 15.0}
    base.update(ms)
    return {"id": "row", "ok": not missing, "timed_out": bool(missing), "input_wait_ms": wait, "local_in_turn": local_in_turn,
            "stages_ms": base, "frames_to_chrome": frames, "missing": list(missing), "content_kind": "terminal",
            "terminal_ms": {"reply": 30.0, "prompt_contents": 170.0}, "spans": [{"name": "split.layout", "at": 1, "ms": 1.5}]}


class Summary(unittest.TestCase):
    def test_a_fast_row_meets_the_target_and_names_content_as_the_longest_step(self):
        row = stages.summary([reply(), reply(), reply()])
        self.assertEqual(row["ran"], 3)
        self.assertTrue(row["target"]["ok"], row["target"])
        self.assertEqual(row["dominant"]["stage"], "content")
        self.assertEqual(row["dominant"]["after"], "ack")
        self.assertEqual(row["terminal_ms"]["prompt_contents"], 170.0)
        self.assertEqual(row["spans_ms"], {"split.layout": 1.5})

    def test_an_action_that_applied_after_its_handler_returned_misses_the_target(self):
        row = stages.summary([reply(local_in_turn=False, local=220.0, commit=220.0, chrome=230.0), reply()])
        self.assertFalse(row["target"]["ok"])
        self.assertIn("waited for something", row["target"]["why"][0])

    def test_a_change_left_to_a_block_of_the_same_pass_is_no_wait(self):
        row = stages.summary([dict(reply(local_in_turn=False, local=5.0, commit=5.0), local_in_pass=True)] * 2)
        self.assertEqual((row["local_in_turn"], row["local_in_pass"]), (0, 2))
        self.assertTrue(row["target"]["ok"], row["target"])

    def test_a_long_turn_and_a_late_chrome_miss_the_target(self):
        row = stages.summary([reply(commit=64.0, chrome=80.0, frames=5)] * 3)
        why = " ".join(row["target"]["why"])
        self.assertIn("own turn took 64 ms", why)
        self.assertIn("5 display frames", why)

    def test_the_wait_for_the_main_thread_can_be_the_longest_step(self):
        row = stages.summary([reply(wait=900.0)] * 3)
        self.assertEqual(row["dominant"], {"stage": "input_wait", "ms": 900.0, "after": "sent"})

    def test_a_round_that_did_not_run_is_counted_apart_and_never_as_a_time(self):
        row = stages.summary([{"id": "row", "ok": False, "refused": True}, reply()])
        self.assertEqual((row["rounds"], row["ran"], row["refused"]), (2, 1, 1))
        self.assertEqual(row["stages_ms"]["commit"]["n"], 1)
        none = stages.summary([{"error": "no such window"}])
        self.assertIn("no such window", none["error"])
        self.assertNotIn("target", none)

    def test_a_stage_never_reached_is_missing_not_zero(self):
        row = stages.summary([reply(missing=("content",), content=None)] * 2)
        self.assertEqual(row["missed"], ["content"])
        self.assertIsNone(row["stages_ms"]["content"])
        self.assertEqual(row["timed_out"], 2)

    def test_the_launch_timeline_keeps_each_round_that_ran_in_order(self):
        early, late = dict(reply(wait=800.0), since_launch_s=4.0), dict(reply(), since_launch_s=90.0)
        self.assertEqual(stages.timeline([early, {"refused": True}, late]), [[4.0, 800.0, 6.0, 14.0], [90.0, 1.0, 6.0, 14.0]])

    def test_only_a_round_that_applied_is_undone(self):
        missed = reply(missing=("local", "commit", "chrome"), local=None, commit=None, chrome=None)
        self.assertTrue(stages.applied(reply()))
        self.assertFalse(stages.applied(missed))
        self.assertFalse(stages.applied({"refused": True}))
        self.assertEqual(stages.made(stages.summary([reply(), missed, {"refused": True}])), 1)

    def test_a_picture_the_app_keeps_is_reported_with_the_time_to_live_content_and_is_no_miss(self):
        row = stages.summary([dict(reply(live=210.0), stand_in_at_chrome="launch_image"), reply(live=14.0)])
        self.assertEqual(row["stand_ins"], ["chrome:launch_image"])
        self.assertEqual(row["stages_ms"]["live"]["max"], 210.0)
        self.assertTrue(row["target"]["ok"], row["target"])

    def test_the_lane_passes_only_when_every_row_of_every_phase_met_the_target(self):
        good, late = stages.summary([reply()]), stages.summary([reply(commit=64.0, chrome=80.0, frames=5)])
        self.assertTrue(lane.chrome_next_frame({"quiet": {"split_right": good}, "streaming": {"split_right": good}}))
        phases = {"quiet": {"split_right": good}, "streaming": {"split_right": late, "rename": stages.summary([{"error": "x"}])}}
        self.assertFalse(lane.chrome_next_frame(phases))
        self.assertEqual(len(lane.misses(phases)), 2)
        self.assertIn("streaming split_right: the action's own turn took 64 ms", lane.misses(phases)[0])
        self.assertIsNone(lane.chrome_next_frame({"quiet": {"error": "this build has no debug.action_stages"}}))

    def test_a_result_the_app_lays_out_at_the_next_frame_is_no_wait(self):
        rounds = [reply(local_in_turn=False, local=9.0, commit=9.0, chrome=9.0)] * 2
        self.assertFalse(stages.summary(rounds)["target"]["ok"])
        self.assertTrue(stages.summary(rounds, at_frame=True)["target"]["ok"])

    def test_a_chat_row_keeps_the_page_steps_in_the_order_they_ran(self):
        row = stages.summary([dict(reply(), chat_ms={"page_painted": 610.0, "pane_made": 4.0, "committed": 220.0, "hold_end": None},
                                   chat_engine="chromium")] * 2)
        self.assertEqual(list(row["chat_ms"].items()), [("pane_made", 4.0), ("committed", 220.0), ("page_painted", 610.0)])
        self.assertEqual(row["chat_engines"], ["chromium"])

    def test_compare_pairs_the_rows_both_arms_ran(self):
        small = {"split_right": stages.summary([reply()]), "rename": stages.summary([{"error": "x"}])}
        large = {"split_right": stages.summary([reply(commit=90.0, chrome=100.0, frames=6)]), "rename": stages.summary([reply()])}
        rows = stages.compare(small, large)
        self.assertEqual([r["row"] for r in rows], ["split_right"])
        self.assertEqual((rows[0]["small_commit_ms"], rows[0]["large_commit_ms"], rows[0]["large_target_ok"]), (6.0, 90.0, False))


if __name__ == "__main__":
    unittest.main()
