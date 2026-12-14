#!/usr/bin/env python3
"""scripts/cmux-next/large_session_lane_motion.py, and the opt-in rule of large-session-bench.py's `lanes` (no app, no
fleet).

A span's frames are the display link's ticks inside it, a span whose place on the frame clock is unknown has no frame
count (None, never 0), an act that did not apply reports no number, the phase leaves the session as it found it and
says so, and a lane module that says `DEFAULT = False` runs only when it is named.
"""

from __future__ import annotations

import importlib.util
import os
import sys
import tempfile
import types
import unittest
from unittest import mock

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "scripts", "cmux-next"))
import action_stages  # noqa: E402
import large_session_frames as frames  # noqa: E402
import large_session_lane_input as input_lane  # noqa: E402
import large_session_lane_motion as lane  # noqa: E402

BENCH = os.path.join(ROOT, "scripts/cmux-next/large-session-bench.py")
REFRESH = 16.667


def stats(first, intervals, refresh=REFRESH):
    return {"first_frame_s": first, "intervals_ms": list(intervals), "refresh_ms": refresh}


def report(spans, started=200.0, clock=(), **over):
    out = {"recording": True, "speed": "normal", "reduce_motion": False, "animations_enabled": True, "pane_animations": True,
           "disabled_categories": [], "enabled_kinds": ["newTab"], "display_links": 0, "active_clients": ["debug.frames"],
           "spans": [{"name": name, "at_ms": at, "ms": ms} for name, at, ms in spans],
           "samples": [{"name": "clock.dt_ms", "t_ms": t, "v": 16.67} for t in clock] + [{"name": "layout.travel", "t_ms": 170.0, "v": 3.0}],
           "notes": [], "work": {"layout": {"frames": 6, "p50_ms": 0.4, "p95_ms": 0.9, "max_ms": 1.1, "over_4_ms": 0, "each_ms": [0.4] * 6}}}
    if started is not None:
        out["started_s"] = started
    out.update(over)
    return out


CLOCK = (166.7, 183.3, 200.0, 216.7, 233.3, 250.0, 300.0)


class Spans(unittest.TestCase):
    def test_a_name_says_what_moves_and_what_steps_it(self):
        self.assertEqual(lane.animates("layout")[0], "clock")
        self.assertEqual(lane.animates("layout.place")[0], "work")
        self.assertEqual(lane.animates("sidebar.width")[0], "clock")
        self.assertEqual(lane.animates("tabs.autoscroll")[0], "clock")
        self.assertEqual(lane.animates("layer.opacity.fade")[0], "render_server")
        self.assertEqual(lane.animates("appkit.standard")[0], "render_server")
        self.assertEqual(lane.animates("card")[0], "render_server")
        self.assertEqual(lane.animates("cardboard"), ("unknown", ""))
        self.assertTrue(all(what for _, _, what in lane.ANIMATES))

    def test_the_recordings_start_is_the_apps_own_or_the_middle_of_the_call(self):
        self.assertEqual(lane.origin({"started_s": 200.0}, 199.0, 201.0), {"started_s": 200.0, "source": "app", "error_ms": 0.0})
        self.assertEqual(lane.origin({"recording": True}, 199.999, 200.001)["source"], "bracket")
        self.assertAlmostEqual(lane.origin({"recording": True}, 199.999, 200.001)["started_s"], 200.0, places=6)
        self.assertEqual(lane.origin({"recording": True}, 199.999, 200.001)["error_ms"], 1.0)
        self.assertEqual(lane.origin({"started_s": 0}, None, None), {"started_s": None, "source": "none", "error_ms": None})

    def test_a_spans_frames_are_the_ticks_inside_it(self):
        motion = report([("layout", 150.0, 100.0), ("layer.opacity.fade", 160.0, 50.0), ("layout.place", 149.0, 2.0)], clock=CLOCK)
        rows = lane.span_rows(motion, stats(200.0, [REFRESH] * 30), 200.0)
        self.assertEqual([r["name"] for r in rows], ["layout.place", "layout", "layer.opacity.fade"])
        layout = rows[1]
        self.assertEqual((layout["driver"], layout["ms"], layout["at_ms"]), ("clock", 100.0, 150.0))
        self.assertEqual((layout["frames"], layout["missed"], layout["longest_frame_ms"], layout["first_frame_ms"]), (6, 0, 16.67, 0.0))
        self.assertEqual((layout["clock_frames"], layout["first_frame_to_rest_ms"]), (6, 100.0))
        fade = rows[2]
        self.assertEqual((fade["driver"], fade["frames"], fade["missed"]), ("render_server", 3, 0))
        self.assertNotIn("first_frame_to_rest_ms", fade)

    def test_a_stall_inside_a_span_is_its_missed_frames_and_its_longest_frame(self):
        motion = report([("layout", 150.0, 100.0)], clock=(166.7, 233.3, 250.0))
        ticks = [REFRESH] * 10 + [66.668] + [REFRESH] * 10  # the tick after 166.67 ms comes four frames later
        row = lane.span_rows(motion, stats(200.0, ticks), 200.0)[0]
        self.assertEqual((row["frames"], row["missed"], row["longest_frame_ms"]), (3, 3, 66.67))
        self.assertEqual(row["clock_frames"], 3)

    def test_a_span_that_can_not_be_placed_has_no_frame_count(self):
        motion = report([("layout", 150.0, 100.0)], started=None, clock=CLOCK)
        row = lane.span_rows(motion, stats(200.0, [REFRESH] * 30), lane.origin(motion, None, None)["started_s"])[0]
        self.assertEqual((row["frames"], row["missed"], row["longest_frame_ms"], row["first_frame_ms"]), (None, None, None, None))
        self.assertEqual((row["ms"], row["clock_frames"]), (100.0, 6))
        unread = lane.span_rows(motion, {"error": "no frames"}, 200.0)[0]
        self.assertIsNone(unread["frames"])

    def test_the_whole_act_runs_from_its_first_span_to_its_last_rest_without_work_spans(self):
        motion = report([("layout", 150.0, 100.0), ("layer.opacity.fade", 160.0, 150.0), ("layout.place", 100.0, 2.0)])
        rows = lane.span_rows(motion, stats(200.0, [REFRESH] * 30), 200.0)
        got = lane.whole(rows, stats(200.0, [REFRESH] * 30), 200.0)
        self.assertEqual((got["ms"], got["spans"], got["frames"], got["missed"]), (160.0, 2, 10, 0))
        self.assertIsNone(lane.whole([r for r in rows if r["driver"] == "work"], stats(200.0, [REFRESH]), 200.0))

    def test_a_row_without_a_span_says_why_in_the_apps_settings(self):
        placed = {"started_s": 200.0, "source": "app", "error_ms": 0.0}
        self.assertIn("Reduce Motion is on", lane.summary(report([], reduce_motion=True), stats(200.0, [REFRESH] * 9), placed)["no_span"])
        off = lane.summary(report([("layout.place", 10.0, 1.0)], animations_enabled=False, speed="off"), stats(200.0, [REFRESH] * 9), placed)
        self.assertIn("animations are off (speed off)", off["no_span"])
        self.assertIsNone(off["whole"])
        self.assertIn("no traced animation began", lane.summary(report([]), stats(200.0, [REFRESH] * 9), placed)["no_span"])

    def test_a_row_keeps_a_bound_of_spans_and_says_how_many_there_were(self):
        motion = report([("layer.opacity.fade", 10.0 * n, 5.0) for n in range(40)], active_clients=["Motion.clock", "debug.frames"])
        row = lane.summary(motion, stats(200.0, [REFRESH] * 60), {"started_s": 200.0, "source": "bracket", "error_ms": 0.4})
        self.assertEqual((len(row["spans"]), row["span_count"]), (lane.MAX_SPANS, 40))
        self.assertEqual(row["align"], {"source": "bracket", "error_ms": 0.4})
        self.assertIs(row["moving_at_end"], True)
        self.assertEqual(row["work_ms"], {"layout": {"frames": 6, "p95_ms": 0.9, "max_ms": 1.1}})
        self.assertEqual(row["recording"]["frames"], 60)
        self.assertNotIn("no_span", row)

    def test_a_staged_run_that_did_not_apply_is_no_measurement(self):
        self.assertEqual(lane.staged({"id": "row", "ok": True, "stages_ms": {"local": 1.5}}), "")
        self.assertIn("refused", lane.staged({"id": "row", "ok": False, "refused": True}))
        self.assertIn("did not apply", lane.staged({"id": "row", "ok": False, "stages_ms": {"dispatched": 0.2}, "missing": ["local"]}))
        self.assertEqual(lane.staged({"error": "no window"}), "no window")


class App:
    """A stand-in for one arm: the bench workspace's panes and tabs, the workspaces, the sidebar, and the replies of
    the verbs the lane calls."""

    def __init__(self, **over):
        self.bench_ws, self.far_ws = "ws_bench", "ws_far"
        self.panes, self.workspaces, self.shown, self.hidden = [2], ["ws_far", "ws_bench"], "ws_bench", False
        self.calls, self.said, self.chats = [], [], over.pop("chats", False)
        self.over, self.turns_ended, self.recording = over, 0, False

    def call(self, method, params=None, timeout=120):
        params = params or {}
        self.calls.append((method, params))
        if method in self.over:
            return self.over[method](params) if callable(self.over[method]) else self.over[method]
        if method == "debug.frames":
            return stats(1000.0, [REFRESH] * 120) if params.get("raw") else {"running": True, "frames": 0}
        if method == "debug.motion":
            self.recording = params.get("action") in ("start", "read") and (self.recording or params.get("action") == "start")
            spans = [("layout", 160.0, 250.0)] if params.get("action") == "stop" else []
            return report(spans, started=1000.0, clock=(170.0, 186.7, 203.3), recording=self.recording or params.get("action") == "start")
        if method == "debug.action_stages":
            return self.stage(params)
        if method == "debug.key":
            if not params.get("dry_run"):
                self.hidden = not self.hidden
            return {"decision": "run", "handled_by": "app", "action": "toggleSidebar", "window_kind": "shell", "trace": []}
        if method == "debug.windows":
            return {"windows": [{"id": "window_1", "sidebar_hidden": self.hidden, "sidebar_width": 240.0}], "displays": 1}
        return {"error": f"unknown method {method}"}

    def stage(self, params):
        expect, run = params["expect"], params.get("run")
        if expect == "pane_added":
            self.panes.append(1)
        elif expect == "pane_removed":
            self.panes.pop()
        elif expect == "tab":
            self.panes[-1] += 1
        elif expect == "tab_removed":
            self.panes[-1] -= 1
        elif expect == "workspace" and run == "closeWorkspace":
            self.workspaces.remove(self.shown)
            self.shown = "ws_far"
        elif expect == "workspace":
            self.workspaces.append("ws_new")
            self.shown = "ws_new"
        return {"id": params["id"], "ok": True, "stages_ms": {"local": 2.0, "commit": 6.0}, "workspace": self.shown, "missing": []}

    def act(self, action, target=None, focus=True, **args):
        self.calls.append(("action.run", {"action": action}))
        if action == "splitRight":
            self.panes.append(1)
        elif action == "closePane":
            self.panes.pop()
        elif action == "toggleSidebar":
            self.hidden = not self.hidden
        return {"ran": True}

    def go(self, ref):
        if ref not in self.workspaces:
            return {"error": f"goToWorkspace {ref}: no such workspace"}
        self.shown = ref
        return {}

    def topo(self):
        return {"workspaces": [{"id": ref} for ref in self.workspaces], "focus": {"workspace": self.shown}}

    def view(self, ref, topology=None):
        return {"panes": [{"id": f"pane_{n}", "tabs": [f"tab_{t}" for t in range(count)]} for n, count in enumerate(self.panes)]}

    def focused(self):
        return {"workspace": self.shown}

    def start_turns(self, seconds, name, rate=None):
        return ("driver", "log") if self.chats else (None, None)

    def end_turns(self, driver, log, wait=60):
        self.turns_ended += 1
        return {"turns": 9, "failed": 0}

    def say(self, text):
        self.said.append(text)


ACTS = ["split_right", "close_pane", "zoom_in", "zoom_out", "resize_divider", "new_tab", "close_tab", "new_workspace",
        "close_workspace", "sidebar_hide", "sidebar_show"]


class Lane(unittest.TestCase):
    def setUp(self):
        for target, name in ((lane.time, "sleep"), (action_stages, "uptime"), (frames, "uptime")):
            patch = mock.patch.object(target, name, lambda *_: 0.0)
            patch.start()
            self.addCleanup(patch.stop)

    def test_every_act_is_recorded_and_the_session_ends_as_it_began(self):
        app = App()
        out = lane.run(app)
        quiet = out["quiet"]
        self.assertEqual(list(quiet["actions"]), ACTS)
        for name, row in quiet["actions"].items():
            self.assertNotIn("error", row, name)
            self.assertEqual(row["spans"][0]["name"], "layout", name)
            self.assertEqual(row["spans"][0]["ms"], 250.0, name)
            self.assertEqual((row["spans"][0]["frames"], row["spans"][0]["missed"]), (15, 0), name)
            self.assertEqual(row["align"]["source"], "app", name)
            self.assertIsInstance(row["seconds"], float)
        self.assertIs(quiet["restored"], True)
        self.assertEqual((app.panes, app.workspaces, app.shown, app.hidden), ([2], ["ws_far", "ws_bench"], "ws_bench", False))
        self.assertEqual(quiet["actions"]["sidebar_hide"]["driven_by"], "Cmd-B (debug.key)")
        self.assertEqual(out["streaming"], {"skipped": "no mock chat in this arm"})
        self.assertTrue(out["limits"] and out["clocks"])

    def test_each_act_runs_as_a_persons_between_the_two_recordings(self):
        app = App()
        lane.run(app)
        methods = [m for m, _ in app.calls]
        first = methods.index("debug.action_stages")
        self.assertEqual(methods[first - 2: first + 4],
                         ["debug.frames", "debug.motion", "debug.action_stages", "debug.motion", "debug.motion", "debug.frames"])
        split = app.calls[first][1]
        self.assertEqual((split["key"], split["modifiers"], split["expect"], split["content"]), ("d", ["command"], "pane_added", "none"))
        stops = [p for m, p in app.calls if m == "debug.frames" and p.get("action") == "stop"]
        self.assertTrue(stops and all(p.get("raw") for p in stops))
        close = next(p for m, p in app.calls if m == "debug.action_stages" and p.get("run") == "closeWorkspace")
        self.assertEqual(close["args"], {"confirm": True})

    def test_the_streaming_phase_runs_while_the_chats_take_turns(self):
        app = App(chats=True)
        out = lane.run(app)
        self.assertEqual(list(out["streaming"]["actions"]), ACTS)
        self.assertIs(out["streaming"]["restored"], True)
        self.assertEqual((out["turns"], app.turns_ended), ({"turns": 9, "failed": 0}, 1))
        self.assertNotIn("chrome_next_frame", out)
        self.assertNotIn("content_ready", out)

    def test_a_build_without_the_verb_reports_its_words_and_no_number(self):
        missing = {"error": {"code": "method_not_found", "message": "unknown method debug.motion"}}
        app = App(**{"debug.motion": missing})
        quiet = lane.run(app)["quiet"]
        for name in ACTS:
            row = quiet["actions"][name]
            self.assertIn("error", row, name)
            self.assertEqual({k for k, v in row.items() if k != "seconds" and isinstance(v, (int, float)) and not isinstance(v, bool)}, set(), name)
        self.assertIn("unknown method debug.motion", quiet["actions"]["split_right"]["error"])
        self.assertIn("split_right did not apply", quiet["actions"]["close_pane"]["error"])
        # Nothing ran as a person's: no recording, no act.
        self.assertNotIn("debug.action_stages", [m for m, _ in app.calls])
        self.assertIs(quiet["restored"], True)

    def test_an_act_the_app_refused_has_no_row_and_its_undo_does_not_run(self):
        def stage(params):
            if params["expect"] == "pane_added":
                return {"id": params["id"], "ok": False, "refused": True}
            return app.stage(params)

        app = App(**{"debug.action_stages": stage})
        quiet = lane.run(app)["quiet"]
        self.assertIn("refused", quiet["actions"]["split_right"]["error"])
        self.assertNotIn("spans", quiet["actions"]["split_right"])
        self.assertIn("no pane of this lane's to close", quiet["actions"]["close_pane"]["error"])
        self.assertNotIn("error", quiet["actions"]["new_tab"])
        self.assertIs(quiet["restored"], True)

    def test_a_sidebar_that_did_not_toggle_is_an_error_and_a_session_left_changed_is_said(self):
        app = App(**{"debug.key": lambda p: {"decision": "run", "handled_by": "app", "action": "toggleSidebar"}})
        quiet = lane.run(app)["quiet"]
        self.assertIn("stayed False", quiet["actions"]["sidebar_hide"]["error"])
        self.assertIn("sidebar_hide did not apply", quiet["actions"]["sidebar_show"]["error"])
        self.assertIs(quiet["restored"], True)
        # A close that says it applied and left its pane behind: the phase ends with one pane more.
        left = App()
        left.stage = lambda params: App.stage(left, params) if params["expect"] != "pane_removed" else {"id": "x", "ok": True, "stages_ms": {"local": 1.0}}
        changed = lane.run(left)["quiet"]
        self.assertIs(changed["restored"], False)
        self.assertIn("'panes': 1", changed["restore_error"])
        self.assertIn("'panes': 2", changed["restore_error"])

    def test_an_act_that_ran_is_undone_even_when_its_row_is_no_measurement(self):
        # The frame recording can not be read back: every row is an error, and every act still ran and was undone.
        def recorder(params):
            return {"error": "frames: no display link"} if params.get("raw") else {"running": True}

        app = App(**{"debug.frames": recorder})
        quiet = lane.run(app)["quiet"]
        for name in ACTS:
            self.assertIn("no display link", quiet["actions"][name]["error"], name)
            self.assertNotIn("spans", quiet["actions"][name])
        self.assertEqual(sum(1 for m, _ in app.calls if m == "debug.action_stages"), 9)
        self.assertIs(quiet["restored"], True)
        self.assertEqual((app.panes, app.workspaces, app.hidden), ([2], ["ws_far", "ws_bench"], False))

    def test_a_workspace_that_was_there_before_is_never_closed(self):
        def stage(params):
            if params["expect"] == "workspace" and params.get("run") != "closeWorkspace":
                app.shown = "ws_far"  # Cmd-N made nothing and the window shows another workspace
                return {"id": params["id"], "ok": True, "stages_ms": {"local": 1.0}, "workspace": "ws_far"}
            return app.stage(params)

        app = App(**{"debug.action_stages": stage})
        quiet = lane.run(app)["quiet"]
        self.assertIn("nothing was closed", quiet["actions"]["close_workspace"]["error"])
        self.assertEqual(app.workspaces, ["ws_far", "ws_bench"])
        self.assertIs(quiet["restored"], True)

    def test_cmd_b_bound_elsewhere_falls_back_to_the_action(self):
        def key(params):
            return {"decision": "run", "action": "browser.bold"} if params.get("dry_run") else {"error": "must not be sent"}

        app = App(**{"debug.key": key})
        quiet = lane.run(app)["quiet"]
        self.assertEqual(quiet["actions"]["sidebar_hide"]["driven_by"], "action.run toggleSidebar")
        self.assertNotIn("error", quiet["actions"]["sidebar_show"])
        self.assertIs(app.hidden, False)


class OptIn(unittest.TestCase):
    """`Arm.lanes`: a lane module that says `DEFAULT = False` runs only when --lanes or --only-lanes names it."""

    @classmethod
    def setUpClass(cls):
        spec = importlib.util.spec_from_file_location("large_session_bench_for_lanes", BENCH)
        cls.bench = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(cls.bench)

    def ran(self, lanes="all", only=""):
        with tempfile.TemporaryDirectory() as here:
            for name, body in (("always", "def run(arm):\n    return {'ran': 1}\n"),
                               ("optin", "DEFAULT = False\n\ndef run(arm):\n    return {'ran': 1}\n"),
                               ("stated", "DEFAULT = True\n\ndef run(arm):\n    return {'ran': 1}\n")):
                with open(os.path.join(here, f"large_session_lane_{name}.py"), "w") as handle:
                    handle.write(body)
            arm = types.SimpleNamespace(report={}, opts=types.SimpleNamespace(lanes=lanes, only_lanes=only), lane_modules={},
                                        say=lambda text: None, note_agents=lambda phase: None)
            with mock.patch.object(self.bench, "HERE", here):
                self.bench.Arm.lanes(arm)
            self.assertEqual(sorted(arm.lane_modules), sorted(arm.report["competitors"]))
            for row in arm.report["competitors"].values():
                self.assertEqual(row["ran"], 1)
                self.assertIn("seconds", row)
            return sorted(arm.report["competitors"])

    def test_an_opt_in_lane_does_not_run_by_default(self):
        self.assertEqual(self.ran(), ["always", "stated"])
        self.assertEqual(self.ran(lanes=""), ["always", "stated"])

    def test_naming_it_runs_it(self):
        self.assertEqual(self.ran(lanes="always,optin"), ["always", "optin"])
        self.assertEqual(self.ran(only="optin"), ["optin"])
        self.assertEqual(self.ran(lanes="optin", only="optin"), ["optin"])

    def test_naming_another_lane_does_not(self):
        self.assertEqual(self.ran(only="always"), ["always"])
        self.assertEqual(self.ran(lanes="stated"), ["stated"])

    def test_this_branchs_lanes_declare_themselves(self):
        self.assertIs(input_lane.DEFAULT, True)
        self.assertIs(lane.DEFAULT, False)
        names = sorted(name[len("large_session_lane_"):-3] for name in os.listdir(os.path.join(ROOT, "scripts/cmux-next"))
                       if name.startswith("large_session_lane_") and name.endswith(".py"))
        self.assertIn("input", names)
        self.assertIn("motion", names)
        self.assertNotIn("frames", names)


if __name__ == "__main__":
    unittest.main()
