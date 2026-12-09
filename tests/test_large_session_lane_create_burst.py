#!/usr/bin/env python3
"""scripts/cmux-next/large_session_lane_create_burst.py: the pure parts (no app, no Mac mini).

A burst of one create key is read press by press: which dispatch ran each press, how long a hold kept it, which presses
ran after the key's release, how many the daemon made while no reply was let go, and what a run plays when the
environment narrows it. The lane is opt-in.
"""

from __future__ import annotations

import os
import sys
import unittest
from unittest import mock

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "scripts", "cmux-next"))
import large_session_lane_create_burst as lane  # noqa: E402

NARROW = ("CMUX_CREATE_BURST_COMMANDS", "CMUX_CREATE_BURST_ROWS", "CMUX_CREATE_BURST_PHASES")


def interval(name, at, ms, **fields):
    return {"name": name, "category": name.split(".")[0], "at_s": at, "ms": ms, "fields": {k: str(v) for k, v in fields.items()}}


def press(at, age=1.0, turn=6.0, action="newSurface"):
    """One press that ran in its own dispatch `age` ms after its key."""
    start = at + age / 1000
    return [interval("key.frame", start, turn, age_ms=age), interval("action.perform", start + 0.001, 2.0, id=action, origin="user", input_age_ms=age + 1),
            interval("action.commit", start + 0.001, 4.0, id=action, origin="user", input_age_ms=age + 1)]


class CreateBurstLane(unittest.TestCase):
    def test_the_lane_is_opt_in(self):
        self.assertIs(lane.DEFAULT, False)

    def test_a_run_that_does_not_name_the_lane_plays_nothing(self):
        class Arm:
            opts = type("Opts", (), {"lanes": "all", "only_lanes": ""})()

            def __getattr__(self, name):
                raise AssertionError(f"an unnamed lane touched arm.{name}")

        self.assertEqual(lane.run(Arm()), {"skipped": "opt-in: name it with --lanes or --only-lanes"})

    def test_its_own_checks_pass(self):
        self.assertEqual(lane.self_test(), 0)

    def test_a_held_key_sends_the_press_and_its_repeats(self):
        steps, offsets, up = lane.sequence(("ctrl",), "`", lane.held_presses(lane.HELD), held=lane.HELD)
        self.assertEqual(len(offsets), 61)
        self.assertAlmostEqual(offsets[1] - offsets[0], 225.0)
        self.assertAlmostEqual(offsets[2] - offsets[1], 30.0)
        self.assertGreater(up, offsets[-1])
        self.assertEqual(sum(1 for s in steps if s.get("repeat")), 60)

    def test_presses_that_run_in_their_own_dispatch_are_not_kept_by_the_hold(self):
        times = [1.0, 1.1, 1.2]
        pressed = lane.per_press(times, press(1.0) + press(1.1) + press(1.2), "newSurface")
        row = lane.summarize(times, pressed, 3, False)
        self.assertEqual((row["ran"], row["made"], row["kept_by_hold"]), (3, 3, 0))

    def test_a_press_kept_for_a_later_dispatch_is_counted(self):
        times = [1.0, 1.1]
        kept = [interval("key.frame", 1.101, 1.0, age_ms=1.0), interval("key.frame", 1.251, 9.0, age_ms=151.0),
                interval("action.perform", 1.252, 2.0, id="newSurface", origin="user", input_age_ms=152.0),
                interval("action.commit", 1.252, 5.0, id="newSurface", origin="user", input_age_ms=152.0)]
        row = lane.summarize(times, lane.per_press(times, press(1.0) + kept, "newSurface"), 2, False)
        self.assertEqual(row["kept_by_hold"], 1)

    def test_what_the_daemon_made_while_replies_were_held(self):
        before = {"tab_ids": ["a"]}
        self.assertEqual(lane.made_meanwhile(before, {"tab_ids": ["a", "pending_1", "pending_2", "tab_9"]}, "tabs"), {"stand_ins": 2, "daemon_made": 1})
        self.assertEqual(lane.made_meanwhile(before, {"tab_ids": ["a"]}, "tabs"), {"stand_ins": 0, "daemon_made": 0})

    def test_the_named_work_beside_the_presses(self):
        made = [dict(interval("terminal.surface", at, ms), category="create") for at, ms in ((1.02, 18.0), (1.12, 22.0), (9.0, 9.0))]
        self.assertEqual(lane.other_work(press(1.0) + made, 1.0, 2.2),
                         [{"name": "terminal.surface", "category": "create", "what": "", "count": 2, "total_ms": 40.0, "p50_ms": 18.0, "max_ms": 22.0}])

    def test_a_busy_turn_is_named_by_its_stage_and_a_task_by_its_owner(self):
        tasks = [dict(interval("stall.main_task", 1.05, 12.0, owner="terminal.standIn"), category="stall"),
                 dict(interval("stall.main_task", 1.15, 14.0, owner="terminal.standIn"), category="stall"),
                 dict(interval("stall.main_task", 1.16, 2.0, owner="sidebar"), category="stall")]
        busy = [{"name": "stall.busy_turn", "category": "stall", "at_s": 1.3, "fields": {"ms": "31", "stage": "display"}},
                {"name": "action.stage", "category": "action", "at_s": 1.3, "fields": {"ms": "9.00", "stage": "chrome"}},
                {"name": "stall.busy_turn", "category": "stall", "at_s": 7.0, "fields": {"ms": "80", "stage": "event"}}]
        self.assertEqual([(r["name"], r["what"], r["count"], r["total_ms"]) for r in lane.other_work(press(1.0) + tasks, 1.0, 2.2, busy)],
                         [("stall.busy_turn", "display", 1, 31.0), ("stall.main_task", "terminal.standIn", 2, 26.0), ("stall.main_task", "sidebar", 1, 2.0)])

    def test_the_environment_narrows_a_run(self):
        with mock.patch.dict(os.environ, {}, clear=False):
            for name in NARROW:
                os.environ.pop(name, None)
            whole = lane.plan(None)
            self.assertEqual((whole["commands"], whole["rates"], whole["slow"], whole["phases"]),
                             (list(lane.COMMANDS), lane.RATES, (660, 2000), ["quiet", "streaming"]))
            os.environ.update(CMUX_CREATE_BURST_COMMANDS="terminal_tab,unknown", CMUX_CREATE_BURST_ROWS="held", CMUX_CREATE_BURST_PHASES="quiet")
            self.assertEqual(lane.plan(None), {"commands": ["terminal_tab"], "rates": (), "held": ("fastest", "default"), "slow": (), "phases": ["quiet"]})

    def test_a_row_that_missed_or_did_not_run_is_named(self):
        phases = {"quiet": {"terminal_tab": {"held_fastest": {"errors": ["debug.key: refused"]}, "held_default": {"target": {"ok": True}},
                                             "presses_8_per_s": {"target": {"ok": False, "why": ["3 ran after the release"]}}}}}
        self.assertEqual(lane.misses(phases), ["quiet terminal_tab held_fastest: debug.key: refused", "quiet terminal_tab presses_8_per_s: 3 ran after the release"])


if __name__ == "__main__":
    unittest.main()
