#!/usr/bin/env python3
"""scripts/cmux-next/large_session_lane_input.py and large_session_frames.py: the pure parts, and the lane driven
against a stand-in for the app (no app, no fleet).

A frame the app did not get is counted from the display link's own ticks, a number that could not be read is None and
never 0, a held key is the press and its repeats at the host's own repeat, and a scenario whose verb failed says so in
the app's words and reports no number.
"""

from __future__ import annotations

import os
import sys
import unittest
from unittest import mock

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "scripts", "cmux-next"))
import action_stages  # noqa: E402
import large_session_frames as frames  # noqa: E402
import large_session_lane_input as lane  # noqa: E402

REFRESH = 16.667


def stats(first, intervals, refresh=REFRESH):
    return {"first_frame_s": first, "intervals_ms": list(intervals), "refresh_ms": refresh, "frames": len(intervals)}


class Frames(unittest.TestCase):
    def test_a_steady_stretch_has_every_frame_and_none_missed(self):
        got = frames.window(stats(100.0, [REFRESH] * 10), 99.999, 100.0835)
        self.assertEqual((got["frames"], got["missed"]), (6, 0))
        self.assertEqual(got["longest_frame_ms"], 16.67)
        self.assertEqual(got["first_frame_ms"], 1.0)

    def test_a_long_interval_is_the_display_frames_it_spans_less_one(self):
        got = frames.window(stats(100.0, [REFRESH, 50.0, REFRESH]), 100.01, 100.09)
        self.assertEqual((got["frames"], got["missed"], got["longest_frame_ms"]), (3, 2, 50.0))
        self.assertEqual(got["first_frame_ms"], 6.67)

    def test_a_stall_that_began_before_the_stretch_counts_only_its_part_inside(self):
        got = frames.window(stats(100.0, [100.0]), 100.05, 100.12)
        self.assertEqual((got["frames"], got["missed"]), (1, 2))
        self.assertEqual((got["longest_frame_ms"], got["first_frame_ms"]), (50.0, 50.0))

    def test_no_tick_inside_is_no_frame_and_nothing_else_is_known(self):
        got = frames.window(stats(100.0, [REFRESH] * 3), 200.0, 200.1)
        self.assertEqual(got, {"frames": 0, "missed": None, "longest_frame_ms": None, "first_frame_ms": None})

    def test_a_reply_that_is_not_raw_gives_none_never_zero(self):
        for reply in ({"frames": 12, "refresh_ms": REFRESH}, {"error": "no window"}, None, stats(100.0, [REFRESH], refresh=0)):
            got = frames.window(reply, 100.0, 100.1)
            self.assertEqual(set(got.values()), {None}, reply)
        self.assertEqual(frames.ticks({"intervals_ms": [16.0]}), [])

    def test_the_whole_recording(self):
        got = frames.recording(stats(100.0, [REFRESH, 50.0, REFRESH]))
        self.assertEqual((got["frames"], got["missed"], got["longest_frame_ms"], got["seconds"]), (3, 2, 50.0, 0.08))
        self.assertIsNone(frames.recording({"refresh_ms": REFRESH})["missed"])

    def test_the_apps_own_words_for_a_failure(self):
        self.assertEqual(frames.why({"error": "the shell window did not become key (app active: false)"}),
                         "the shell window did not become key (app active: false)")
        self.assertEqual(frames.why({"error": {"code": "perf.probes_disabled", "message": "perf probes are off"}}),
                         "perf.probes_disabled: perf probes are off")
        self.assertIn("refused", frames.why({"id": "row", "ok": False, "refused": True}))
        self.assertEqual(frames.why({"scheduled": 3}), "")
        self.assertIn("no reply", frames.why(None))

    def test_a_hang_window_keeps_its_counts_and_drops_its_records(self):
        got = frames.stalls({"stalls": 2, "stall_ms": 310.0, "max_ms": 200.0, "over_100ms": 2, "over_250ms": 0, "max_gap_ms": 200.0,
                             "records": [{"sequence": 1}], "longest": [{}]})
        self.assertEqual(got, {"stalls": 2, "stall_ms": 310.0, "max_ms": 200.0, "over_100ms": 2, "over_250ms": 0, "max_gap_ms": 200.0})
        self.assertEqual(frames.stalls({"stalls": None, "journal_error": "no journal"})["journal_error"], "no journal")


class Keys(unittest.TestCase):
    def test_the_repeat_is_the_hosts_own_and_says_where_it_came_from(self):
        got = lane.key_repeat({"key_repeat_delay_s": 0.25, "key_repeat_interval_s": 0.033, "sequence_playing": False})
        self.assertEqual((got["delay_ms"], got["interval_ms"]), (250.0, 33.0))
        self.assertIn("NSEvent.keyRepeatInterval", got["source"])

    def test_no_usable_repeat_falls_back_to_appkits_and_says_why(self):
        for facts in ({"error": "unknown method debug.burst"}, {}, {"key_repeat_delay_s": 0.5, "key_repeat_interval_s": 0}, None,
                      {"key_repeat_delay_s": 0.5, "key_repeat_interval_s": 1e9}):
            got = lane.key_repeat(facts)
            self.assertEqual((got["delay_ms"], got["interval_ms"]), lane.APPKIT_REPEAT_MS, facts)
            self.assertIn("AppKit's defaults", got["source"])
        self.assertIn("unknown method debug.burst", lane.key_repeat({"error": "unknown method debug.burst"})["source"])

    def test_a_held_key_is_one_press_and_its_repeats(self):
        steps = lane.held_steps(30, 500.0, 83.0)
        downs = [s for s in steps if s["key_code"] == lane.KEY["]"] and s["down"]]
        self.assertEqual(len(downs), 31)
        self.assertEqual([bool(s.get("repeat")) for s in downs], [False] + [True] * 30)
        self.assertEqual([s["after_ms"] for s in downs[1:]], [500.0] + [83.0] * 29)
        # The modifiers go down before the key and come up after it.
        self.assertEqual([s["key_code"] for s in steps[:2]], [lane.KEY["control"], lane.KEY["command"]])
        self.assertEqual([(s["key_code"], s["down"]) for s in steps[-3:]],
                         [(lane.KEY["]"], False), (lane.KEY["command"], False), (lane.KEY["control"], False)])
        self.assertEqual(sum(s.get("after_ms", 0) for s in steps), 5 + 10 + 500.0 + 29 * 83.0 + 8 + 2 + 2)

    def test_typing_is_letters_only_at_the_gap(self):
        steps, text = lane.typing_steps(30, 100.0)
        self.assertEqual(text, "abcdefghijklmnopqrstuvwxyzabcd")
        self.assertEqual(len(steps), 60)
        self.assertTrue(all(s["key_code"] in lane.ANSI.values() for s in steps))
        self.assertTrue(all("repeat" not in s for s in steps))
        downs = [s for s in steps if s["down"]]
        self.assertEqual([s["after_ms"] for s in downs], [0] + [80.0] * 29)
        self.assertEqual(sum(s["after_ms"] for s in steps), 29 * 100.0 + 20.0)


def run_row(sequence, ms=5.0, wait=1.0, outcome="committed", action=lane.ACTION, entrypoint="key"):
    return {"sequence": sequence, "id": action, "entrypoint": entrypoint, "commit_ms": ms, "input_age_ms": wait, "outcome": outcome,
            "start_uptime_ns": 1.0}


class Held(unittest.TestCase):
    def test_only_this_holds_runs_of_the_action_count(self):
        budget = {"recent": [run_row(9), run_row(8, action="newSurface"), run_row(7), run_row(5), run_row(4)]}
        self.assertEqual(lane.newest(budget), 9)
        self.assertEqual([r["sequence"] for r in lane.runs(budget, 5, lane.ACTION)], [7, 9])
        self.assertEqual((lane.newest({}), lane.runs({"error": "x"}, 0, lane.ACTION)), (0, []))

    def test_a_hold_that_ran_every_key(self):
        ran = [run_row(n, ms=4.0 + n % 3) for n in range(1, 32)]
        switches = [{"commit_ms": 9.0, "late_vsyncs": 0.0} for _ in range(31)]
        got = lane.held_summary(31, ran, switches, stats(100.0, [REFRESH] * 400), 100.5, 2500.0)
        self.assertEqual((got["keys_sent"], got["repeats_sent"], got["ran"], got["refused"], got["applied"]), (31, 30, 31, 0, 31))
        self.assertEqual(got["own_turn_ms"]["n"], 31)
        self.assertEqual(got["own_turn_ms"]["max"], 6.0)
        self.assertEqual(got["over_target"], {"main_ms": 20.0, "runs": 0})
        self.assertEqual(got["ran_by"], ["key"])
        self.assertEqual(got["frames"]["missed"], 0)
        self.assertGreater(got["frames"]["frames"], 180)
        self.assertEqual(got["frames"]["refresh_ms"], REFRESH)

    def test_keys_that_ran_nothing_are_refused_and_a_slow_turn_is_counted(self):
        ran = [run_row(1, ms=30.0), run_row(2, ms=10.0, wait=-1.0), run_row(3, ms=900.0, outcome="missed")]
        got = lane.held_summary(31, ran, [{"commit_ms": 40.0, "late_vsyncs": 2.0}], stats(100.0, [REFRESH, 200.0, REFRESH]), 100.0, 100.0)
        self.assertEqual((got["ran"], got["refused"], got["applied"]), (3, 28, 1))
        self.assertEqual(got["outcomes"], {"committed": 2, "missed": 1})
        # A run that ended after the loop slept is no turn time, and an unknown wait (-1) is no wait.
        self.assertEqual((got["own_turn_ms"]["n"], got["own_turn_ms"]["max"]), (2, 30.0))
        self.assertEqual(got["over_target"]["runs"], 1)
        self.assertEqual(got["input_wait_ms"]["n"], 2)
        self.assertEqual(got["switch_late_frames"]["max"], 2.0)
        self.assertEqual(got["frames"]["missed"], 11)

    def test_what_could_not_be_read_is_none_never_zero(self):
        got = lane.held_summary(31, None, None, {"error": "no frames"}, 100.0, 100.0)
        self.assertEqual((got["ran"], got["refused"], got["applied"]), (None, None, None))
        self.assertNotIn("own_turn_ms", got)
        self.assertEqual((got["frames"]["frames"], got["frames"]["missed"]), (None, None))


class Typing(unittest.TestCase):
    REPLY = {"running": False, "keys": 30, "pending": 0, "overflow": 0, "refresh_ms": 16.667, "dispatch_p50_ms": 1.2, "dispatch_p99_ms": 4.0,
             "dispatch_max_ms": 4.5, "frame_p50_ms": 12.1234, "frame_p95_ms": 18.0, "frame_p99_ms": 31.0, "frame_max_ms": 33.0,
             "frame_over_50_ms": 0, "dispatch_over_refresh": 0, "frame_ms": [12.0] * 30}

    def test_the_latency_row_is_the_apps_percentiles_and_its_count(self):
        got = lane.latency(self.REPLY)
        self.assertEqual(got["key_to_frame_ms"], {"p50": 12.12, "p95": 18.0, "p99": 31.0, "max": 33.0, "n": 30})
        self.assertEqual(got["key_to_turn_end_ms"], {"p50": 1.2, "p99": 4.0, "max": 4.5, "n": 30})
        self.assertEqual((got["frames_over_50_ms"], got["unfinished"], got["dropped"]), (0, 0, 0))

    def test_no_key_timed_is_no_row(self):
        self.assertIsNone(lane.latency(dict(self.REPLY, keys=0)))
        self.assertIsNone(lane.latency({"error": {"code": "perf.probes_disabled", "message": "off"}}))
        self.assertIsNone(lane.latency(None))

    def test_typed_reads_the_focused_terminal_of_the_workspace(self):
        def surfaces(text, focused=True, workspace="ws_bench"):
            return {"windows": [{"window": "1", "panes": [{"workspace": "ws_other", "focused": True, "text": "abcdefghijklmnop"},
                                                          {"workspace": workspace, "focused": focused, "text": text}]}]}
        self.assertIs(lane.typed(surfaces("% abcdefghij\nklmnopqrst"), "ws_bench", "abcdefghijklmnopqrst"), True)
        self.assertIs(lane.typed(surfaces("% "), "ws_bench", "abcdefghijklmnopqrst"), False)
        self.assertIsNone(lane.typed(surfaces("% abcdefghijkl", focused=False), "ws_bench", "abcdefghijkl"))
        self.assertIsNone(lane.typed({"error": "unknown method"}, "ws_bench", "abc"))


class App:
    """A stand-in for one arm: the session's workspaces in sidebar order, the bench workspace's tabs, and the replies of
    the verbs the lane calls."""

    def __init__(self, **over):
        self.bench_ws, self.far_ws = "ws_bench", "ws_10"
        self.order = [f"ws_{n}" for n in range(100)] + ["ws_bench"]
        self.shown, self.tabs, self.sequence, self.recent, self.switches = "ws_bench", 1, 40, [], []
        self.calls, self.said, self.over, self.chats = [], [], over, over.pop("chats", False)
        self.turns_ended = 0

    def step(self, count, entrypoint):
        for _ in range(count):
            self.shown = self.order[min(len(self.order) - 1, self.order.index(self.shown) + 1)]
            self.sequence += 1
            self.recent.insert(0, run_row(self.sequence, entrypoint=entrypoint))
            self.switches.append({"commit_ms": 8.0, "late_vsyncs": 0.0, "apply_ms": 3.0})

    def call(self, method, params=None, timeout=120):
        params = params or {}
        self.calls.append((method, params))
        if method in self.over:
            return self.over[method](params) if callable(self.over[method]) else self.over[method]
        if method == "debug.burst":
            return {"key_repeat_delay_s": 0.5, "key_repeat_interval_s": 0.083, "sequence_playing": False, "recording": False}
        if method == "debug.key" and params.get("dry_run"):
            return {"decision": "run", "action": lane.ACTION, "focus": "pane"}
        if method == "debug.key":
            downs = [s for s in params["sequence"] if s["down"] and s["key_code"] == lane.KEY["]"]]
            self.step(len(downs), "key")
            return {"scheduled": len(params["sequence"]), "base_s": 100.5, "duration_ms": 3000.0, "key_window": "shell", "delivery": "addressed"}
        if method == "debug.action_budget":
            return {"recent": self.recent[: params.get("limit", 64)]}
        if method == "debug.workspace_switch":
            if params.get("action") == "start":
                self.switches = []
            return {"recording": params.get("action") == "start", "switches": list(self.switches), "confirms_ms": []}
        if method == "debug.frames":
            return stats(100.0, [REFRESH] * 300) if params.get("raw") else {"running": True, "frames": 0}
        if method == "debug.action_stages":
            self.tabs += 1
            return {"id": params["id"], "ok": True, "stages_ms": {"local": 2.0, "content": 150.0}, "missing": []}
        if method == "perf.probes.enable":
            return {"enabled": True, "expires_in_s": 3600}
        if method == "perf.input_latency":
            return dict(Typing.REPLY, running=params.get("action") == "start")
        if method == "debug.surfaces":
            return {"windows": [{"window": "1", "panes": [{"workspace": self.bench_ws, "focused": True, "text": "% "}]}]}
        return {"error": f"unknown method {method}"}

    def act(self, action, target=None, focus=True, **args):
        self.calls.append(("action.run", {"action": action}))
        if action == lane.ACTION:
            self.step(1, "script")
        if action == "closeTab":
            self.tabs -= 1
        return {"ran": True}

    def go(self, ref):
        if ref not in self.order:
            return {"error": f"goToWorkspace {ref}: no such workspace"}
        self.shown = ref
        return {}

    def focused(self):
        return {"workspace": self.shown}

    def count(self, what, ref=None):
        return self.tabs if what == "tabs" else len(self.order)

    def hang_window(self):
        return {"after": 0, "records": {}}

    def hang_close(self, window):
        return {"stalls": 0, "stall_ms": 0.0, "max_ms": 0.0, "over_100ms": 0, "over_250ms": 0, "max_gap_ms": 4.0, "records": [], "longest": []}

    def start_turns(self, seconds, name, rate=None):
        return ("driver", "log") if self.chats else (None, None)

    def end_turns(self, driver, log, wait=60):
        self.turns_ended += 1
        return {"turns": 12, "failed": 0}

    def say(self, text):
        self.said.append(text)


def numbers(row):
    """The numeric leaves of a row, by key, except its cost."""
    return {key: value for key, value in row.items() if key != "seconds" and isinstance(value, (int, float)) and not isinstance(value, bool)}


class Lane(unittest.TestCase):
    def setUp(self):
        for target, name in ((lane.time, "sleep"), (action_stages, "uptime")):
            patch = mock.patch.object(target, name, lambda *_: 0.0)
            patch.start()
            self.addCleanup(patch.stop)

    def test_a_quiet_arm_holds_from_the_far_workspace_and_ends_on_the_bench_one(self):
        app = App()
        out = lane.run(app)
        held = out["quiet"]["held_next_workspace"]
        self.assertNotIn("error", held, held)
        self.assertEqual((held["start"], held["ended_on"], held["expected"], held["as_expected"]), ("ws_10", "ws_41", "ws_41", True))
        self.assertEqual((held["keys_sent"], held["ran"], held["refused"], held["applied"], held["ran_by"]), (31, 31, 0, 31, ["key"]))
        self.assertEqual((held["delivery"], held["returned"], held["moved"]), ("addressed", True, True))
        self.assertEqual(app.shown, "ws_bench")
        self.assertEqual(out["key_repeat"]["interval_ms"], 83.0)
        self.assertEqual(out["streaming"], {"skipped": "no mock chat in this arm"})
        for row in out["quiet"].values():
            self.assertIsInstance(row["seconds"], float)
        # The sequence the app got is the hold at the host's repeat, addressed to the shell window.
        sent = next(p for m, p in app.calls if m == "debug.key" and "sequence" in p and len(p["sequence"]) == 36)
        self.assertEqual((sent["key_window"], sent["address_when_inactive"]), ("shell", True))
        self.assertEqual(sent["sequence"][3]["after_ms"], 500.0)

    def test_typing_reports_the_probes_numbers_and_closes_its_tab(self):
        app = App()
        typing = lane.run(app)["quiet"]["typing"]
        self.assertEqual(typing["key_to_frame_ms"]["p95"], 18.0)
        self.assertEqual((typing["keys_sent"], typing["delivery"], typing["typed"], typing["returned"]), (30, "addressed", False, True))
        self.assertEqual(app.tabs, 1)
        self.assertNotIn("restore_error", typing)
        stage = next(p for m, p in app.calls if m == "debug.action_stages")
        self.assertEqual((stage["run"], stage["expect"], stage["content"]), ("newSurface", "tab", "prompt"))
        self.assertIn(("perf.probes.enable", {"on": True, "ttl_s": 3600}), app.calls)

    def test_the_streaming_phase_goes_on_from_where_the_quiet_hold_ended(self):
        app = App(chats=True)
        out = lane.run(app)
        self.assertEqual(out["streaming"]["held_next_workspace"]["start"], "ws_41")
        self.assertEqual(out["streaming"]["held_next_workspace"]["ended_on"], "ws_72")
        self.assertEqual((out["turns"], app.turns_ended), ({"turns": 12, "failed": 0}, 1))

    def test_the_lane_never_feeds_the_perfect_lines(self):
        out = lane.run(App(chats=True))
        self.assertNotIn("chrome_next_frame", out)
        self.assertNotIn("content_ready", out)
        self.assertIs(lane.DEFAULT, True)

    def test_a_refused_sequence_is_the_apps_words_and_no_number(self):
        refusal = "the shell window did not become key (app active: true)"
        app = App(**{"debug.key": lambda p: {"error": refusal} if "sequence" in p else {"decision": "run", "action": lane.ACTION}})
        out = lane.run(app)["quiet"]
        for name in ("held_next_workspace", "typing"):
            self.assertIn(refusal, out[name]["error"], name)
            self.assertEqual(numbers(out[name]), {}, name)
            self.assertTrue(out[name]["returned"])
        self.assertEqual(app.tabs, 1)

    def test_a_key_bound_to_something_else_is_not_held(self):
        app = App(**{"debug.key": lambda p: {"decision": "run", "action": "nextSurface"} if p.get("dry_run") else {"error": "must not be sent"}})
        held = lane.run(app)["quiet"]["held_next_workspace"]
        self.assertIn("does not run nextSidebarTab", held["error"])
        self.assertEqual(numbers(held), {})

    def test_probes_that_are_off_and_a_probe_that_timed_nothing_are_errors(self):
        off = {"error": {"code": "perf.probes_disabled", "message": "perf probes are off"}}
        typing = lane.run(App(**{"perf.input_latency": off}))["quiet"]["typing"]
        self.assertIn("perf.probes_disabled: perf probes are off", typing["error"])
        self.assertEqual(numbers(typing), {})
        none = lane.run(App(**{"perf.input_latency": dict(Typing.REPLY, keys=0, pending=30)}))["quiet"]["typing"]
        self.assertIn("timed none of the 30 keys", none["error"])
        self.assertEqual(numbers(none), {})

    def test_a_budget_the_app_does_not_have_leaves_the_runs_unknown(self):
        held = lane.run(App(**{"debug.action_budget": {"error": "unknown method debug.action_budget"}}))["quiet"]["held_next_workspace"]
        self.assertEqual((held["ran"], held["refused"], held["applied"]), (None, None, 31))
        self.assertIn("unknown method debug.action_budget", held["budget_error"])
        self.assertTrue(held["as_expected"])

    def test_no_bench_workspace_is_an_error(self):
        app = App()
        app.bench_ws = None
        self.assertEqual(lane.run(app), {"error": "no bench workspace"})


if __name__ == "__main__":
    unittest.main()
