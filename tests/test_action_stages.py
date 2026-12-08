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


if __name__ == "__main__":
    unittest.main()
