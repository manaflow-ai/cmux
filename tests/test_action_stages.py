#!/usr/bin/env python3
"""scripts/cmux-next/action_stages.py: the pure reductions of a staged action's rounds (no app, no fleet).

A row's summary must name the stage the time went to, say when an action waited for something before it applied
locally, and never read a round that did not run as a fast one.
"""

from __future__ import annotations

import os, sys, types, unittest
from unittest import mock

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "scripts", "cmux-next"))
import action_stage_rows as more  # noqa: E402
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


class FakeArm:
    """An arm that answers from a script and keeps what it was asked: `stages` by row id and `acts` by action id (a
    reply, or a function of the request). Its topology is `pane_ids` and `focus`, which the functions may change."""

    def __init__(self, stages_by_row=None, acts=None, rounds=2):
        self.bench_ws, self.far_ws, self.created = "ws_bench", "ws_far", []
        self.report, self.opts = {"agents": {}}, types.SimpleNamespace(rounds=rounds)
        self.pages = types.SimpleNamespace(url=lambda *_: "http://127.0.0.1:1/light")
        self.stages_by_row, self.acts = stages_by_row or {}, acts or {}
        self.pane_ids, self.focus = ["pane_bench"], {"pane": "pane_bench", "tab": "tab_bench"}
        self.staged, self.acted, self.lines = [], [], []

    def say(self, text):
        self.lines.append(text)

    def call(self, method, params=None, timeout=120):
        if method != "debug.action_stages":
            return {}
        self.staged.append(params)
        answer = self.stages_by_row.get(params.get("id"), reply())
        return answer(params) if callable(answer) else answer

    def act(self, action, target=None, focus=True, **args):
        self.acted.append((action, target, args))
        answer = self.acts.get(action, {"ran": True})
        return answer(target, args) if callable(answer) else answer

    def topo(self):
        return {"focus": dict(self.focus)}

    def view(self, ref, topology=None):
        return {"panes": [{"id": pane, "selected_tab": None, "tabs": []} for pane in self.pane_ids]}

    def rows_staged(self, row):
        return [params for params in self.staged if params.get("id") == row]


class Clock(unittest.TestCase):
    def test_sent_at_is_on_the_apps_clock_and_on_the_monotonic_one_where_that_does_not_exist(self):
        mac, linux = types.SimpleNamespace(CLOCK_UPTIME_RAW=8, CLOCK_MONOTONIC=6), types.SimpleNamespace(CLOCK_MONOTONIC=1)
        self.assertEqual((stages.uptime_clock(mac), stages.uptime_clock(linux)), (8, 1))
        with mock.patch.object(stages, "uptime_clock", lambda: stages.time.CLOCK_MONOTONIC):  # a host without the app's clock
            self.assertGreater(stages.uptime(), 0.0)
        self.assertGreater(stages.uptime(), 0.0)


class Said(unittest.TestCase):
    def test_a_reply_says_why_in_the_apps_own_words(self):
        rejected = {"error": {"code": "invalid_params", "message": "splitBrowserRight has no argument 'url'"}}
        self.assertEqual(stages.said(rejected), "invalid_params: splitBrowserRight has no argument 'url'")
        self.assertEqual(stages.said({"error": "no such window"}), "no such window")
        self.assertEqual(stages.said({"id": "row", "refused": True, "refusal": "No pane in that direction"}), "refused: No pane in that direction")
        self.assertEqual(stages.said({"id": "row", "refused": True, "dispatch": {"refused_action": "focusLeft"}}), "refused: focusLeft")
        self.assertIn("never held", stages.said(reply(missing=("local", "commit"), local=None, commit=None)))
        self.assertEqual(stages.said(reply()), "")
        self.assertEqual(stages.said({"ran": True, "created": ["tab_1"]}), "")
        self.assertIn("no reply", stages.said(None))

    def test_a_setup_that_failed_is_a_row_with_no_round_and_no_time(self):
        row = stages.no_rounds("openBrowser.chromium: unavailable: Chromium is not in this build")
        self.assertEqual((row["rounds"], row["ran"]), (0, 0))
        self.assertIn("Chromium is not in this build", row["error"])
        self.assertNotIn("stages_ms", row)
        self.assertEqual(stages.made(row), 0)
        self.assertEqual(lane.misses({"quiet": {"chromium_split_right": row}}),
                         ["quiet chromium_split_right: did not run (openBrowser.chromium: unavailable: Chromium is not in this build)"])


class ChromiumRows(unittest.TestCase):
    def setUp(self):
        patch = mock.patch.object(stages.time, "sleep", lambda _seconds: None)
        patch.start()
        self.addCleanup(patch.stop)

    def beside(self, arm, kind="chromium"):
        """The setup's staged move: the tab in a pane of its own, the keyboard on it, the pane's content `kind`."""
        def moved(params):
            arm.pane_ids.append("pane_page")
            arm.focus = {"pane": "pane_page", "tab": "tab_page"} if kind == "chromium" else arm.focus
            return dict(reply(), content_kind=kind)
        return moved

    def test_the_setup_is_judged_by_what_the_app_says_the_focused_pane_shows(self):
        opened = {"ran": True, "created": ["tab_page"]}
        self.assertIsNone(stages.chromium_beside(opened, dict(reply(), content_kind="chromium")))
        self.assertEqual(stages.chromium_beside(opened, dict(reply(), content_kind="terminal")),
                         "the focused pane shows terminal, not a Chromium page")
        self.assertIn("openBrowser.chromium: unavailable", stages.chromium_beside({"error": {"code": "unavailable", "message": "no Chromium"}}, None))
        self.assertIn("tab.moveToNewSplit: refused", stages.chromium_beside(opened, {"id": "chromium_setup", "refused": True}))

    def test_the_rows_run_in_a_chromium_pane_and_say_so(self):
        arm = FakeArm(acts={"openBrowser.chromium": {"ran": True, "created": ["tab_page"]}})
        arm.stages_by_row["chromium_setup"] = self.beside(arm)
        arm.stages_by_row["chromium_close_split"] = dict(reply(), content_kind="chromium")
        driver = stages.Driver(arm, 2)
        driver.chromium()
        setup = arm.rows_staged("chromium_setup")[0]
        self.assertEqual((setup["run"], setup["target"], setup["focus"]), ("tab.moveToNewSplit", "tab:tab_page", False))
        self.assertEqual([driver.rows[name]["ran"] for name in stages.CHROMIUM_ROWS], [2, 2, 4])
        for name in stages.CHROMIUM_ROWS:
            self.assertEqual(driver.rows[name]["beside"], "chromium")
            self.assertNotIn("error", driver.rows[name])
            self.assertNotIn("setup_error", driver.rows[name])
        # The page's pane is closed by its id, whatever pane holds the keyboard then.
        self.assertIn(("closePane", "pane:pane_page", {}), arm.acted)
        self.assertNotIn("url", [name for action, _, args in arm.acted if action.startswith("splitBrowser") for name in args])

    def test_a_refused_page_runs_no_round_and_each_row_carries_the_apps_words(self):
        arm = FakeArm(acts={"openBrowser.chromium": {"error": {"code": "unavailable", "message": "Chromium is not in this build"}}})
        driver = stages.Driver(arm, 3)
        driver.chromium()
        self.assertEqual(arm.staged, [])
        for name in stages.CHROMIUM_ROWS:
            self.assertEqual(driver.rows[name], stages.no_rounds("openBrowser.chromium: unavailable: Chromium is not in this build"))

    def test_a_pane_that_is_not_a_chromium_page_runs_no_round_and_is_put_back(self):
        arm = FakeArm(acts={"openBrowser.chromium": {"ran": True, "created": ["tab_page"]}})
        arm.stages_by_row["chromium_setup"] = self.beside(arm, kind="terminal")
        driver = stages.Driver(arm, 3)
        driver.chromium()
        self.assertEqual([params["id"] for params in arm.staged], ["chromium_setup"])
        for name in stages.CHROMIUM_ROWS:
            self.assertEqual((driver.rows[name]["ran"], driver.rows[name]["error"]), (0, "the focused pane shows terminal, not a Chromium page"))
        self.assertIn(("closePane", "pane:pane_page", {}), arm.acted)

    def test_a_page_whose_tab_is_not_the_focused_one_runs_no_round(self):
        arm = FakeArm(acts={"openBrowser.chromium": {"ran": True, "created": ["tab_page"]}})

        def moved(params):  # the app says Chromium, and its topology names another tab as the focused one
            arm.pane_ids.append("pane_page")
            return dict(reply(), content_kind="chromium")
        arm.stages_by_row["chromium_setup"] = moved
        driver = stages.Driver(arm, 2)
        driver.chromium()
        self.assertEqual(len(arm.staged), 1)
        self.assertIn("not the Chromium tab this setup opened (tab_page)", driver.rows["chromium_split_down"]["error"])

    def test_a_close_that_left_the_keyboard_elsewhere_is_followed_by_a_focus_or_ends_the_rows(self):
        arm = FakeArm(acts={"openBrowser.chromium": {"ran": True, "created": ["tab_page"]}})
        arm.stages_by_row["chromium_setup"] = self.beside(arm)

        def closed(params):  # the keyboard lands in the bench pane after the close
            arm.focus = {"pane": "pane_bench", "tab": "tab_bench"}
            return dict(reply(), content_kind="terminal")
        arm.stages_by_row["chromium_close_split"] = closed
        refocus = lambda target, args: arm.focus.update(pane="pane_page", tab="tab_page") or {"ran": True}  # noqa: E731
        arm.acts["tab.focus"] = refocus
        driver = stages.Driver(arm, 2)
        driver.chromium()
        self.assertEqual(driver.rows["chromium_close_split"]["ran"], 4)
        self.assertNotIn("error", driver.rows["chromium_close_split"])
        self.assertEqual(sum(1 for action, target, _ in arm.acted if (action, target) == ("tab.focus", "tab:tab_page")), 4)

        arm = FakeArm(acts={"openBrowser.chromium": {"ran": True, "created": ["tab_page"]}})
        arm.stages_by_row["chromium_setup"] = self.beside(arm)
        arm.stages_by_row["chromium_close_split"] = closed  # and `tab.focus` does not bring it back
        driver = stages.Driver(arm, 3)
        driver.chromium()
        self.assertEqual(len(arm.rows_staged("chromium_split_right")), 1)
        self.assertEqual(arm.rows_staged("chromium_split_down"), [])
        self.assertIn("could not be focused again", driver.rows["chromium_split_right"]["error"])


class EvictedSwitch(unittest.TestCase):
    def test_the_evicted_switch_runs_its_own_ten_rounds_whatever_the_runs_rounds(self):
        arm = FakeArm(rounds=1)
        arm.created = [f"ws_{index}" for index in range(40)]
        arm.stages_by_row["switch_workspace_warm_setup"] = dict(reply(), workspace="ws_neighbour")
        with mock.patch.object(stages.time, "sleep", lambda _seconds: None), mock.patch.object(stages.Driver, "chromium", lambda self: None):
            rows = stages.Driver(arm, 1).run()
        self.assertEqual(stages.EVICTED_ROUNDS, 10)
        self.assertEqual(rows["switch_workspace_evicted"]["ran"], 10)
        self.assertEqual(rows["switch_workspace_cold"]["ran"], 1)
        shown = [args["workspace"] for action, _, args in arm.acted if action == "goToWorkspace"]
        self.assertEqual(sum(1 for ref in shown if ref == "ws_11"), 10)  # the twelfth of the crowd, once a round


class TimerArm(FakeArm):
    """A fake arm whose app has the switch timer (`debug.workspace_switch`): `timed` is what each `stop` answers, in order."""

    def __init__(self, timed):
        super().__init__(rounds=1)
        self.timed, self.timer_calls = list(timed), []

    def call(self, method, params=None, timeout=120):
        if method != "debug.workspace_switch":
            return super().call(method, params, timeout)
        self.timer_calls.append(params["action"])
        return {"recording": True, "switches": []} if params["action"] == "start" else {"recording": False, "switches": self.timed.pop(0)}


class SwitchTimer(unittest.TestCase):
    def test_a_switch_row_says_where_its_turn_went_from_the_apps_own_switch_timer(self):
        one = {"park_ms": 9.5, "content_ms": 14.0, "sidebar_ms": 15.0, "root_ms": 15.5, "theme_ms": 15.6, "did_show_ms": 17.0, "apply_ms": 17.7,
               "commit_ms": 26.0, "commit_end_ms": 30.2, "refresh_ms": 16.67, "input_ms": 90000.0, "late_vsyncs": 0, "kind": "cold"}
        arm = TimerArm([[one], [], [one, dict(one, kind="warm")]])
        driver = stages.Driver(arm, 1)
        first, none, two = [driver.switch_stage("switch_workspace_cold", "selectWorkspaceByNumber", index=1) for _ in range(3)]
        self.assertEqual(first["switch_ms"], {"park": 9.5, "content": 14.0, "sidebar": 15.0, "root": 15.5, "theme": 15.6, "did_show": 17.0,
                                              "apply": 17.7, "commit": 26.0, "commit_end": 30.2})  # no refresh, no event age
        self.assertEqual(first["switch_kind"], "cold")
        self.assertNotIn("switch_ms", none)  # the timer recorded no switch by the time the stages were read
        self.assertNotIn("switch_ms", two)  # two switches in the recording: neither is known to be this one
        self.assertEqual(arm.timer_calls, ["start", "stop"] * 3)
        self.assertEqual([(p["id"], p["expect"], p["run"], p["args"]) for p in arm.staged],
                         [("switch_workspace_cold", "workspace", "selectWorkspaceByNumber", {"index": 1})] * 3)
        row = stages.summary([first, none, two])
        self.assertEqual(list(row["switch_ms"]), ["park", "content", "sidebar", "root", "theme", "did_show", "apply", "commit", "commit_end"])
        self.assertEqual((row["ran"], row["switch_timed"], row["switch_kinds"]), (3, 1, ["cold"]))

    def test_the_marks_of_a_row_are_each_parts_median_over_the_rounds_the_timer_recorded(self):
        rounds = [dict(reply(), switch_ms={"park": park, "apply": park + 4.0}, switch_kind=kind) for park, kind in ((3.0, "warm"), (5.0, "warm"), (40.0, "cold"))]
        row = stages.summary(rounds + [reply()])
        self.assertEqual(row["switch_ms"], {"park": 5.0, "apply": 9.0})
        self.assertEqual((row["switch_timed"], row["switch_kinds"]), (3, ["cold", "warm"]))

    def test_an_app_without_the_switch_timer_stages_the_switch_as_before(self):
        arm = FakeArm(rounds=1)
        answer = stages.Driver(arm, 1).switch_stage("switch_workspace_warm", "nextSidebarTab")
        self.assertNotIn("switch_ms", answer)
        self.assertEqual([(p["expect"], p["run"]) for p in arm.staged], [("workspace", "nextSidebarTab")])
        self.assertNotIn("switch_ms", stages.summary([answer]))

    def test_the_switch_rows_are_the_ones_the_timer_is_put_around(self):
        timed = {"park_ms": 2.0, "apply_ms": 6.0, "commit_ms": 12.0, "kind": "warm"}
        arm = TimerArm([[timed]] * 400)
        arm.created = [f"ws_{index}" for index in range(40)]
        arm.stages_by_row["switch_workspace_warm_setup"] = dict(reply(), workspace="ws_neighbour")
        with mock.patch.object(stages.time, "sleep", lambda _seconds: None), mock.patch.object(stages.Driver, "chromium", lambda self: None):
            rows = stages.Driver(arm, 1).run()
        timed_rows = sorted(name for name, row in rows.items() if "switch_ms" in row)
        self.assertEqual(timed_rows, ["switch_workspace_cold", "switch_workspace_evicted", "switch_workspace_warm"])
        self.assertEqual(rows["switch_workspace_evicted"]["switch_timed"], stages.EVICTED_ROUNDS)
        self.assertEqual(rows["switch_workspace_warm"]["switch_ms"], {"park": 2.0, "apply": 6.0, "commit": 12.0})
        self.assertEqual(len(arm.timer_calls), 2 * sum(rows[name]["ran"] for name in timed_rows))  # no other row starts the timer


def missed():
    """A staged round whose result never held."""
    return reply(missing=("local", "commit"), local=None, commit=None)


class SimArm(FakeArm):
    """A fake arm with the app state the added rows read. `read` answers from `state`, plus `sidebar_rows[target]` or
    `groups[target]` for a target; a staged row or an action changes it through `on` ({row or action id: function}),
    whose answer (None: an applied round, or a plain `ran`) is the reply."""

    def __init__(self, rounds=2, has_read=True):
        super().__init__(rounds=rounds)
        self.has_read = has_read
        self.state = {"sidebar_hidden": False, "rail_open": False, "palette_open": False, "palette_query": "", "full_screen": False,
                      "in_transition": False, "tab": "tab_bench", "tabs": ["tab_bench"], "windows": [{"id": "w0", "space": "default"}]}
        self.sidebar_rows, self.groups, self.listed_groups, self.on, self.keys = {}, {}, [], {}, []

    def call(self, method, params=None, timeout=120):
        params = params or {}
        if method == "debug.key":
            self.keys.append(params)
            if params.get("key") == "escape" and not self.on.get("escape"):
                self.state["palette_open"] = False
            return {}
        if method != "debug.action_stages":
            return {}
        if params.get("read"):
            if not self.has_read:
                return {"error": "expect and one of run, key are required"}
            target = params.get("target") or ""
            return dict(self.state, read=True, **self.sidebar_rows.get(target, {}), **self.groups.get(target, {}))
        self.staged.append(params)
        effect = self.on.get(params.get("id"))
        answer = effect(params) if effect else None
        return reply() if answer is None else answer

    def act(self, action, target=None, focus=True, **args):
        self.acted.append((action, target, args))
        effect = self.on.get(action)
        answer = effect(target, args) if effect else None
        return {"ran": True} if answer is None else answer

    def topo(self):
        return {"focus": dict(self.focus), "workspace_groups": [{"id": group} for group in self.listed_groups]}

    def did(self, action):
        return [(target, args) for name, target, args in self.acted if name == action]

    def with_scratch(self, ref="ws_scratch"):
        """`workspace.newAtBottom` makes `ref`, listed last in the sidebar; `closeWorkspace` takes it away."""
        def make(_target, _args):
            self.sidebar_rows[f"workspace:{ref}"] = {"row_position": 40, "row_archived": False, "row_group": None}
            return {"created": [ref]}
        self.on["workspace.newAtBottom"] = make
        self.on["closeWorkspace"] = lambda target, _args: self.sidebar_rows.pop(target, None) and None
        return f"workspace:{ref}"


class AddedRows(unittest.TestCase):
    def setUp(self):
        patch = mock.patch.object(stages.time, "sleep", lambda _seconds: None)
        patch.start()
        self.addCleanup(patch.stop)

    def rows(self, arm, rounds=2):
        driver = stages.Driver(arm, rounds)
        return driver, more.Rows(driver)

    def test_every_row_is_in_one_group_and_the_slow_ones_wait_for_all(self):
        names = [row for row, *_rest in more.TABLE]
        self.assertEqual(len(names), len(set(names)))
        self.assertEqual(set(more.NEW_ROWS) | set(more.SLOW_ROWS), set(names))
        self.assertFalse(set(more.NEW_ROWS) & set(more.SLOW_ROWS))
        self.assertEqual(set(more.SLOW_ROWS), {"full_screen_enter", "full_screen_exit", "new_window", "close_window"})
        self.assertEqual(more.wanted("core"), ())
        self.assertEqual(more.wanted("default"), ("sidebar", "panes", "tabs", "workspace", "fold", "palette"))
        self.assertEqual(more.wanted("all"), more.wanted("default") + ("full_screen", "windows"))
        for group in more.GROUPS:
            self.assertTrue(callable(getattr(more.Rows, group)), group)
            self.assertTrue(more.rows_of(group), group)
        older = set(stages.CHROMIUM_ROWS) | {"new_tab", "close_tab", "split_right", "close_pane", "rename", "switch_tab"}
        self.assertFalse(older & set(names))

    def test_a_workspace_joins_the_fold_group_only_when_ungrouping_leaves_it_as_it_was(self):
        self.assertTrue(more.eligible({"row_position": 3, "row_archived": False, "row_group": None}))
        self.assertFalse(more.eligible({"row_position": None, "row_archived": False, "row_group": None}))  # pinned as a tile, or not listed
        self.assertFalse(more.eligible({"row_position": 3, "row_archived": True, "row_group": None}))
        self.assertFalse(more.eligible({"row_position": 3, "row_archived": False, "row_group": "grp_mix"}))
        self.assertFalse(more.eligible({"error": "no such window"}))

    def test_the_new_window_is_the_one_in_a_space_of_its_own(self):
        before = [{"id": "w0", "space": "default"}]
        self.assertIsNone(more.new_window(before, before))
        self.assertIsNone(more.new_window(before, before + [{"id": "w1", "space": "default"}]))  # not in its space yet
        self.assertEqual(more.new_window(before, before + [{"id": "w1", "space": "prof_1"}]), (1, {"id": "w1", "space": "prof_1"}))
        self.assertIsNone(more.new_window(before, before + [{"id": "w1", "space": "prof_1"}, {"id": "w2", "space": "prof_2"}]))

    def test_a_build_without_read_attempts_none_of_the_added_rows_and_says_why(self):
        arm = SimArm(has_read=False)
        driver, rows = self.rows(arm)
        why = rows.run("default")
        self.assertIn("has no `read`", why)
        self.assertIn("expect and one of run, key are required", why)  # the app's own words
        self.assertEqual((driver.rows, arm.staged, arm.acted), ({}, [], []))  # no row, so no `error` and no failure line
        self.assertIn("not run", arm.lines[-1])

    def old_build(self):
        """An arm whose app has the verb and its older rows, and no `read`."""
        arm = FakeArm(rounds=1)
        arm.created = [f"ws_{index}" for index in range(40)]
        arm.stages_by_row["switch_workspace_warm_setup"] = dict(reply(), workspace="ws_neighbour")
        arm.stages_by_row[None] = {"error": "expect and one of run, key are required"}  # the probe, and the `read` it lacks
        return arm

    def test_a_build_without_read_keeps_its_older_rows_and_notes_why_the_added_ones_are_missing(self):
        notes: dict = {}
        with mock.patch.object(stages.Driver, "chromium", lambda self: None):
            rows = stages.measure(self.old_build(), 1, notes)
        self.assertIn("has no `read`", notes["not_run"])
        self.assertEqual(rows["new_tab"]["ran"], 1)
        self.assertFalse(set(rows) & set(more.NEW_ROWS + more.SLOW_ROWS))
        self.assertNotIn("error", rows)

    def test_the_lane_says_once_a_phase_that_the_added_rows_were_not_run_and_counts_no_miss_for_them(self):
        arm = self.old_build()
        arm.start_turns = lambda _seconds, _name: (None, None)  # no mock chats: the quiet phase alone
        with mock.patch.object(stages.Driver, "chromium", lambda self: None):
            out = lane.run(arm)
        report = out["new_rows"]
        self.assertEqual(list(report["not_run"]), ["quiet"])
        self.assertIn("has no `read`", report["not_run"]["quiet"])
        self.assertEqual((report["rows"], report["misses"]), ([], []))
        added = set(more.NEW_ROWS + more.SLOW_ROWS)
        self.assertFalse(added & set(out["quiet"]))
        self.assertFalse([line for line in out["misses"] if any(name in line.split() for name in added)])

    def test_a_build_with_read_has_no_note(self):
        arm = SimArm()
        driver, rows = self.rows(arm)
        self.assertEqual(rows.run("core"), "")
        notes: dict = {}
        self.assertEqual(lane.new_rows({"quiet": {}}, notes).get("not_run"), None)

    def test_core_runs_none_of_them(self):
        arm = SimArm()
        driver, rows = self.rows(arm)
        rows.run("core")
        self.assertEqual((driver.rows, arm.staged, arm.acted), ({}, [], []))

    def test_the_sidebar_is_toggled_an_even_number_of_times(self):
        arm = SimArm()
        arm.on["toggle_sidebar"] = lambda _params: arm.state.update(sidebar_hidden=not arm.state["sidebar_hidden"])
        driver, rows = self.rows(arm, rounds=3)
        rows.sidebar()
        staged = arm.rows_staged("toggle_sidebar")
        self.assertEqual(len(staged), 4)
        self.assertEqual((staged[0]["key"], staged[0]["modifiers"], staged[0]["expect"], staged[0]["focus"]), ("b", ["command"], "sidebar", False))
        self.assertFalse(arm.state["sidebar_hidden"])
        self.assertEqual(arm.did("toggleSidebar"), [])
        self.assertNotIn("error", driver.rows["toggle_sidebar"])

    def test_a_sidebar_row_cut_short_puts_the_sidebar_back(self):
        arm = SimArm()

        def toggle(_params):
            if len(arm.rows_staged("toggle_sidebar")) > 1:
                return missed()
            arm.state["sidebar_hidden"] = True
        arm.on["toggle_sidebar"] = toggle
        arm.on["toggleSidebar"] = lambda _target, _args: arm.state.update(sidebar_hidden=False)
        driver, rows = self.rows(arm, rounds=4)
        rows.sidebar()
        self.assertEqual(len(arm.rows_staged("toggle_sidebar")), 1 + stages.MAX_MISSES)
        self.assertEqual(len(arm.did("toggleSidebar")), 1)
        self.assertFalse(arm.state["sidebar_hidden"])
        self.assertNotIn("error", driver.rows["toggle_sidebar"])
        arm.on["toggleSidebar"] = lambda _target, _args: {"error": "no window"}
        arm.staged.clear()
        rows.sidebar()
        self.assertIn("not left as it was found", driver.rows["toggle_sidebar"]["error"])

    def test_the_workspace_rows_act_on_a_workspace_of_their_own_and_close_it(self):
        arm = SimArm()
        target = arm.with_scratch()
        driver, rows = self.rows(arm)
        rows.workspace()
        driver.close_rows()
        for name in more.rows_of("workspace"):
            self.assertEqual(driver.rows[name]["ran"], 2, name)
            self.assertTrue(all(params["target"] == target and params["expect"] == "row" for params in arm.rows_staged(name)), name)
        self.assertEqual([params["args"] for params in arm.rows_staged("pin_workspace")], [{"pinned": True}] * 2)
        self.assertEqual([params["args"] for params in arm.rows_staged("unpin_workspace")], [{"pinned": False}] * 2)
        self.assertEqual(arm.did("closeWorkspace"), [(target, {"confirm": True})])
        self.assertEqual(arm.sidebar_rows, {})

    def test_an_undo_that_failed_ends_the_workspace_rows_and_says_so(self):
        arm = SimArm()
        target = arm.with_scratch()
        arm.on["unpin_workspace"] = lambda _params: dict(missed(), refused=True, refusal="This workspace is not pinned")
        driver, rows = self.rows(arm)
        rows.workspace()
        driver.close_rows()
        self.assertEqual(driver.rows["move_workspace_down"]["ran"], 2)
        self.assertEqual(len(arm.rows_staged("pin_workspace")), 1)  # no second pin on a workspace left pinned
        for name in ("pin_workspace", "unpin_workspace"):
            self.assertIn("unpin_workspace", driver.rows[name]["error"])
        for name in ("archive_workspace", "unarchive_workspace"):
            self.assertEqual(driver.rows[name]["rounds"], 0)
            self.assertIn("not run", driver.rows[name]["error"])
        self.assertEqual(arm.rows_staged("archive_workspace"), [])
        self.assertEqual(arm.did("closeWorkspace"), [(target, {"confirm": True})])

    def test_a_workspace_the_sidebar_never_lists_runs_no_round(self):
        arm = SimArm()
        arm.on["workspace.newAtBottom"] = lambda _target, _args: {"created": ["ws_lost"]}
        driver, rows = self.rows(arm)
        rows.workspace()
        self.assertEqual(arm.staged, [])
        self.assertIn("never listed", driver.rows["archive_workspace"]["error"])
        self.assertEqual(arm.did("closeWorkspace"), [("workspace:ws_lost", {"confirm": True})])

    def fold_arm(self):
        arm = SimArm()
        arm.with_scratch()
        arm.created = [f"ws_{index}" for index in range(6)]
        for index, ref in enumerate(arm.created):
            arm.sidebar_rows[f"workspace:{ref}"] = {"row_position": index, "row_archived": ref == "ws_1", "row_group": "grp_mix" if ref == "ws_4" else None}

        def group(_target, _args):
            arm.listed_groups.append("grp_fold")
            arm.groups["workspace-group:grp_fold"] = {"group_folded": False, "group_rows": 1}

        def move(_target, _args):
            arm.groups["workspace-group:grp_fold"]["group_rows"] += 1

        def ungroup(_target, _args):
            arm.listed_groups.remove("grp_fold")
        arm.on.update({"newWorkspaceGroup": group, "moveWorkspaceToGroup": move, "workspaceGroup.ungroup": ungroup})
        return arm

    def test_the_fold_rows_fold_a_group_made_of_ungrouped_workspaces_and_say_what_it_held(self):
        arm = self.fold_arm()
        driver, rows = self.rows(arm)
        rows.fold()
        driver.close_rows()
        moved = [target for target, _args in arm.did("moveWorkspaceToGroup")]
        self.assertEqual(moved, ["workspace:ws_0", "workspace:ws_2", "workspace:ws_3", "workspace:ws_5"])  # not the archived or the grouped one
        self.assertTrue(all(args == {"group": "grp_fold"} for _target, args in arm.did("moveWorkspaceToGroup")))
        for name in ("fold_group", "unfold_group"):
            row = driver.rows[name]
            self.assertEqual((row["ran"], row["group_rows"], row["rows_back_in_place"]), (2, 5, True))
            self.assertIn("4 of the session's own ungrouped workspaces", row["made_from"])
            self.assertNotIn("error", row)
            self.assertTrue(all(params["target"] == "workspace-group:grp_fold" and params["run"] == "toggleFocusedWorkspaceGroupCollapsed"
                                for params in arm.rows_staged(name)))
        self.assertEqual(arm.did("workspaceGroup.ungroup"), [("workspace-group:grp_fold", {})])
        self.assertEqual(len(arm.did("closeWorkspace")), 1)

    def test_a_fold_that_can_not_be_undone_still_ungroups_and_closes(self):
        arm = self.fold_arm()
        arm.on["unfold_group"] = lambda _params: missed()
        driver, rows = self.rows(arm)
        rows.fold()
        driver.close_rows()
        self.assertEqual(len(arm.rows_staged("fold_group")), 1)
        self.assertIn("unfold_group: the result never held", driver.rows["fold_group"]["error"])
        self.assertEqual(len(arm.did("workspaceGroup.ungroup")), 1)
        self.assertEqual(len(arm.did("closeWorkspace")), 1)

    def test_a_group_the_app_did_not_make_runs_no_round_and_closes_the_workspace(self):
        arm = SimArm()
        arm.with_scratch()
        arm.on["newWorkspaceGroup"] = lambda _target, _args: {"error": {"code": "refused", "message": "Groups need a personal session"}}
        driver, rows = self.rows(arm)
        rows.fold()
        self.assertEqual(arm.staged, [])
        self.assertIn("Groups need a personal session", driver.rows["fold_group"]["error"])
        self.assertEqual(arm.did("workspaceGroup.ungroup"), [])
        self.assertEqual(len(arm.did("closeWorkspace")), 1)

    def test_the_palette_rows_type_into_the_palette_and_close_it_each_round(self):
        arm = SimArm()
        opened = lambda _params: arm.state.update(palette_open=True)  # noqa: E731
        arm.on.update({"command_palette_open": opened, "go_to_workspace_open": opened,
                       "go_to_workspace_filter": lambda _params: arm.state.update(palette_query="b")})
        driver, rows = self.rows(arm)
        rows.palette()
        driver.close_rows()
        self.assertEqual([driver.rows[name]["ran"] for name in more.rows_of("palette")], [2, 2, 2])
        self.assertEqual(arm.rows_staged("command_palette_open")[0]["modifiers"], ["command", "shift"])
        typed = arm.rows_staged("go_to_workspace_filter")[0]
        self.assertEqual((typed["key"], typed["modifiers"], typed["key_target"], typed["expect"], typed["content"]), ("b", [], "palette", "palette_query", "palette"))
        self.assertEqual(len(arm.keys), 4)
        self.assertTrue(all(key == {"key": "escape", "target": "palette"} for key in arm.keys))
        self.assertFalse(arm.state["palette_open"])

    def test_a_palette_that_stays_open_ends_the_rows(self):
        arm = SimArm()
        arm.on.update({"command_palette_open": lambda _params: arm.state.update(palette_open=True), "escape": True})
        driver, rows = self.rows(arm)
        rows.palette()
        driver.close_rows()
        self.assertEqual(len(arm.rows_staged("command_palette_open")), 1)
        self.assertEqual(arm.rows_staged("go_to_workspace_open"), [])
        self.assertIn("stayed open", driver.rows["command_palette_open"]["error"])
        self.assertIn("stayed open", driver.rows["go_to_workspace_open"]["error"])

    def test_close_other_tabs_never_runs_in_a_pane_with_tabs_of_its_own(self):
        arm = SimArm()
        arm.state["tabs"] = ["tab_bench", "tab_kept"]
        arm.on["newSurface"] = lambda _target, _args: {"error": "no pty"}
        arm.on["openBrowser"] = lambda _target, _args: {"error": "no browser"}
        driver, rows = self.rows(arm)
        rows.tabs()
        driver.close_rows()
        self.assertEqual(arm.staged, [])
        self.assertIn("would close them", driver.rows["close_other_tabs"]["error"])
        self.assertIn("newSurface: no pty", driver.rows["reorder_tab"]["error"])
        self.assertIn("openBrowser: no browser", driver.rows["reopen_closed_tab"]["error"])
        self.assertEqual(arm.did("closeTab"), [])

    def test_the_tab_rows_close_every_tab_they_open(self):
        arm = SimArm()
        count = iter(range(100))

        def open_tab(*_):
            tab = f"tab_new{next(count)}"
            arm.state["tabs"].append(tab)
            arm.state["tab"] = tab

        def close_tab(target, _args):
            arm.state["tabs"].remove(target.split(":", 1)[1])
            arm.state["tab"] = "tab_bench"

        def close_shown(_params):
            arm.state["tabs"].remove(arm.state["tab"])
            arm.state["tab"] = "tab_bench"

        def close_others(_params):
            arm.state["tabs"] = ["tab_bench"]
        arm.on.update({"newSurface": open_tab, "openBrowser": open_tab, "close_other_tabs_setup": open_tab, "reopen_closed_tab": open_tab,
                       "closeTab": close_tab, "reopen_closed_tab_setup": close_shown, "close_other_tabs": close_others,
                       "tab.focus": lambda target, _args: arm.state.update(tab=target.split(":", 1)[1])})
        driver, rows = self.rows(arm)
        rows.tabs()
        driver.close_rows()
        self.assertEqual(arm.state["tabs"], ["tab_bench"])
        self.assertEqual((driver.rows["reorder_tab"]["ran"], driver.rows["close_other_tabs"]["ran"], driver.rows["reopen_closed_tab"]["ran"]), (4, 2, 2))
        self.assertEqual([params["run"] for params in arm.rows_staged("reorder_tab")], ["moveSurfaceLeft", "moveSurfaceRight"] * 2)
        self.assertTrue(all(params["target"] == "tab:tab_bench" for params in arm.rows_staged("close_other_tabs")))
        self.assertEqual(len(arm.rows_staged("close_other_tabs_setup")), 4)
        for name in more.rows_of("tabs"):
            self.assertNotIn("error", driver.rows[name], name)

    def test_the_pane_rows_start_from_the_focused_pane_and_close_what_they_split(self):
        arm = SimArm()

        def split(*_):
            arm.pane_ids.append(f"pane_{len(arm.pane_ids)}")
            arm.focus["pane"] = arm.pane_ids[-1]

        def close(target, _args):
            arm.pane_ids.remove(target.split(":", 1)[1])
            arm.focus["pane"] = "pane_bench"
        arm.on.update({"splitRight": split, "closePane": close, "new_column": split, "new_row": split})
        driver, rows = self.rows(arm)
        rows.panes()
        self.assertEqual(arm.pane_ids, ["pane_bench"])
        self.assertEqual([params["run"] for params in arm.rows_staged("focus_pane")], ["focusLeft", "focusRight"] * 2)  # the split left the keyboard in the new pane
        self.assertEqual(arm.did("pane.focus"), [("pane:pane_bench", {})])
        self.assertEqual(len(arm.did("resizePaneRight")), 2)
        self.assertEqual([driver.rows[name]["ran"] for name in more.rows_of("panes")], [4, 2, 2, 2])
        for name in more.rows_of("panes"):
            self.assertNotIn("error", driver.rows[name], name)

    def test_full_screen_is_entered_and_left_in_the_window_and_never_left_on(self):
        arm = SimArm()
        flip = lambda _params: arm.state.update(full_screen=not arm.state["full_screen"])  # noqa: E731
        arm.on.update({"full_screen_enter": flip, "full_screen_exit": flip, "full_screen_restore": flip})
        driver, rows = self.rows(arm)
        rows.full_screen()
        driver.close_rows()
        self.assertEqual((driver.rows["full_screen_enter"]["ran"], driver.rows["full_screen_exit"]["ran"]), (more.SLOW_ROUNDS, more.SLOW_ROUNDS))
        first = arm.rows_staged("full_screen_enter")[0]
        self.assertEqual((first["run"], first["window"], first["content"], first["expect"]), ("toggleFullScreen", 0, "transition", "full_screen"))
        self.assertFalse(arm.state["full_screen"])
        arm.on["full_screen_exit"] = lambda _params: missed()
        arm.staged.clear()
        rows.full_screen()
        driver.close_rows()
        self.assertEqual(len(arm.rows_staged("full_screen_restore")), 1)
        self.assertFalse(arm.state["full_screen"])
        self.assertIn("full_screen_exit", driver.rows["full_screen_enter"]["error"])

    def test_the_window_rows_close_the_window_they_opened_and_delete_its_space(self):
        arm = SimArm()
        count = iter(range(1, 100))

        def open_window(_params):
            index = next(count)
            arm.state["windows"] = arm.state["windows"] + [{"id": f"w{index}", "space": f"prof_{index}"}]

        def close_window(params):
            arm.state["windows"] = [w for i, w in enumerate(arm.state["windows"]) if i != params["window"]]
        arm.on.update({"new_window": open_window, "close_window": close_window})
        driver, rows = self.rows(arm)
        rows.windows()
        driver.close_rows()
        self.assertEqual(arm.state["windows"], [{"id": "w0", "space": "default"}])
        self.assertEqual((driver.rows["new_window"]["ran"], driver.rows["close_window"]["ran"]), (more.SLOW_ROUNDS, more.SLOW_ROUNDS))
        self.assertTrue(all(params["window"] == 1 and params["run"] == "closeWindow" for params in arm.rows_staged("close_window")))
        self.assertEqual(arm.did("space.delete"), [(f"room:prof_{index}", {"confirm": True}) for index in range(1, more.SLOW_ROUNDS + 1)])
        for name in more.rows_of("windows"):
            self.assertNotIn("error", driver.rows[name], name)

    def test_the_window_rows_need_one_window_and_say_what_a_failed_close_left(self):
        arm = SimArm()
        arm.state["windows"] = [{"id": "w0", "space": "default"}, {"id": "w9", "space": "default"}]
        driver, rows = self.rows(arm)
        rows.windows()
        self.assertEqual(arm.staged, [])
        self.assertIn("2 main windows", driver.rows["new_window"]["error"])
        arm = SimArm()
        arm.on.update({"new_window": lambda _params: arm.state.update(windows=arm.state["windows"] + [{"id": "w1", "space": "prof_1"}]),
                       "close_window": lambda _params: missed()})
        driver, rows = self.rows(arm)
        rows.windows()
        driver.close_rows()
        self.assertEqual(len(arm.rows_staged("new_window")), 1)
        self.assertIn("the window w1 and its space are left", driver.rows["close_window"]["error"])
        self.assertEqual(arm.did("space.delete"), [])

    def test_each_group_says_what_it_cost_and_one_that_raised_does_not_stop_the_next(self):
        arm = SimArm()
        arm.on["toggle_sidebar"] = lambda _params: arm.state.update(sidebar_hidden=not arm.state["sidebar_hidden"])
        driver, rows = self.rows(arm)
        with mock.patch.object(more.Rows, "panes", lambda self: 1 / 0), mock.patch.object(more, "GROUPS", ("sidebar", "panes")), \
                mock.patch.object(more, "SLOW_GROUPS", ()):
            rows.run("default")
        self.assertEqual((driver.rows["toggle_sidebar"]["group"], driver.rows["toggle_sidebar"]["ran"]), ("sidebar", 2))
        self.assertIsInstance(driver.rows["toggle_sidebar"]["group_s"], float)
        for name in more.rows_of("panes"):
            self.assertIn("ZeroDivisionError", driver.rows[name]["error"])
            self.assertEqual(driver.rows[name]["group"], "panes")
        self.assertEqual(arm.did("goToWorkspace"), [(None, {"workspace": "ws_bench"})] * 2)

    def test_the_lane_keeps_the_added_rows_out_of_the_verdict_and_reports_them_apart(self):
        good, late = stages.summary([reply()]), stages.summary([reply(commit=64.0, chrome=80.0, frames=5)])
        phases = {"quiet": {"split_right": good, "toggle_sidebar": dict(late, group="sidebar", group_s=4.5),
                            "new_window": dict(stages.no_rounds("2 main windows"), group="windows", group_s=0.1)},
                  "streaming": {"error": "RuntimeError: the socket closed"}}
        old, new = lane.split(phases)
        self.assertEqual(set(old["quiet"]), {"split_right"})
        self.assertEqual(old["streaming"], {"error": "RuntimeError: the socket closed"})
        self.assertEqual(set(new["quiet"]), {"toggle_sidebar", "new_window"})
        self.assertEqual(lane.misses(old), ["streaming: RuntimeError: the socket closed"])
        self.assertTrue(lane.chrome_next_frame({"quiet": old["quiet"]}))
        report = lane.new_rows(new)
        self.assertEqual(report["rows"], ["new_window", "toggle_sidebar"])
        self.assertEqual(len(report["misses"]), 2)
        self.assertIn("quiet toggle_sidebar: the action's own turn took 64 ms", report["misses"][0])
        self.assertEqual(report["group_seconds"]["quiet"], {"sidebar": 4.5, "windows": 0.1})
        self.assertEqual(report["seconds"], {"quiet": 4.6, "streaming": 0})

    def test_a_row_names_the_action_its_key_reached(self):
        row = stages.summary([dict(reply(), action="toggleSidebar"), dict(reply(), action="toggleSidebar")])
        self.assertEqual(row["actions"], ["toggleSidebar"])
        self.assertNotIn("actions", stages.summary([reply()]))


if __name__ == "__main__":
    unittest.main()
