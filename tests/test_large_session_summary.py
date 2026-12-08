#!/usr/bin/env python3
"""large_session_summary.py: the reductions of a base-against-head run (no app, no Mac mini).

The summary decides two things a person acts on: which metrics held still enough to gate on, and which changed between
base and head. Both are rules on plain numbers, checked here.
"""

from __future__ import annotations

import os, sys, tempfile, unittest, json

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "scripts", "cmux-next"))
import large_session_summary as summary  # noqa: E402


def report(rows_made=1501.0, stalled=740.0, call=200.0, verdict="fail", reproduced=True, error=None):
    load = {"stalled_ms_per_tab": {"min": stalled - 50, "median": stalled, "max": stalled + 300}, "longest_ms": 455.0, "over_100ms": 9,
            "owners": ["AgentPaneLinkPlaces.swift:130"], "watched_owner_runs": {"AgentPaneLinkPlaces": 1500.0}}
    if error:
        load["error"] = error
    return {"verdict": verdict, "reasons": ["new_chat_tab: rows_made 1501 per action in the large session"], "seconds": 1200,
            "count_rows": [{"ok": False}, {"ok": True}], "perfect": [{"name": "no agent died", "pass": True, "detail": "0"},
                        {"name": "state correct after bursts", "pass": True, "detail": "4 bursts checked"}],
            "repro": {"reproduced": None if error else reproduced, "large": {"stalled_ms_per_tab": load["stalled_ms_per_tab"], "owners": load["owners"]}},
            "arms": {"large": {"actions": {"new_chat_tab": {"counts": {"rows_made": rows_made}, "main_task_runs": 1600.0, "call_ms_p95": call},
                                           "split": {"error": "refused", "counts": {"rows_made": 9}}},
                               "chat_tab_load": load, "bursts": {"keys": {"steps_per_s": 6.0, "over_100ms": 8, "call_ms": {"p95": 500.0}}},
                               "relaunch": {"first_window_frame_ms": 4400.0}},
                     "huge": {"not_run": "no fixture"}}}


class Flatten(unittest.TestCase):
    def test_metrics_carry_arm_and_row_and_a_failed_row_gives_none(self):
        flat = summary.flatten(report())
        self.assertEqual(flat["large.new_chat_tab.counts.rows_made"], 1501.0)
        self.assertEqual(flat["large.chat_tab_load.stalled_ms_per_tab.median"], 740.0)
        self.assertEqual(flat["large.burst_keys.call_ms_p95"], 500.0)
        self.assertFalse(any(name.startswith(("large.split", "huge")) for name in flat))
        self.assertFalse(any("chat_tab_load" in name for name in summary.flatten(report(error="5 of 5 chat tabs were not made"))))

    def test_counts_and_times_are_told_apart(self):
        self.assertEqual(summary.kind_of("large.new_chat_tab.counts.rows_made"), "count")
        self.assertEqual(summary.kind_of("large.burst_keys.over_100ms"), "count")
        self.assertEqual(summary.kind_of("large.chat_tab_load.stalled_ms_per_tab.median"), "time")
        self.assertEqual(summary.kind_of("large.relaunch.first_window_frame_ms"), "time")


class Spread(unittest.TestCase):
    def test_two_runs_say_nothing_about_noise(self):
        self.assertIsNone(summary.spread([100, 100])["stable"])
        self.assertEqual(summary.spread([])["n"], 0)

    def test_stable_is_within_ten_percent_of_the_median(self):
        self.assertTrue(summary.spread([100, 104, 109])["stable"])
        self.assertFalse(summary.spread([100, 104, 120])["stable"])

    def test_small_counts_are_stable_within_one(self):
        self.assertTrue(summary.spread([0, 0, 1])["stable"])
        self.assertTrue(summary.spread([2.0, 2.2, 3.0])["stable"])
        self.assertFalse(summary.spread([0, 0, 4])["stable"])


class Compare(unittest.TestCase):
    def test_a_change_needs_ranges_apart_and_over_ten_percent(self):
        base, head = summary.spread([700, 740, 760]), summary.spread([20, 30, 40])
        self.assertTrue(summary.compare(base, head)["changed"])
        self.assertEqual(summary.compare(base, head)["delta_pct"], -95.9)
        self.assertFalse(summary.compare(summary.spread([700, 740, 900]), summary.spread([690, 720, 880]))["changed"])  # overlap
        self.assertFalse(summary.compare(summary.spread([100, 100, 100]), summary.spread([104, 104, 104]))["changed"])  # 4%
        self.assertIsNone(summary.compare(summary.spread([]), head)["changed"])


class Launch(unittest.TestCase):
    def arm(self, **more):
        return dict({"launch_ready_s": 1.3, "churn": {"turns": {"turns": 9}}, "relaunch": {"ready_s": 1.2}}, **more)

    def test_every_arm_up_and_no_crash_report_is_ok(self):
        runs = [{"side": "head", "n": 1, "report": {"arms": {"small": self.arm(), "huge": {"not_run": "no fixture"}}}}]
        out = summary.launch_check(runs, [])
        self.assertEqual((out["launch_ok"], out["arms"], out["launched"], out["alive_at_end"]), (True, 1, 1, 1))

    def test_a_crash_report_or_an_arm_that_died_is_not_ok(self):
        runs = [{"side": "head", "n": 1, "report": {"arms": {"small": self.arm()}}}]
        self.assertFalse(summary.launch_check(runs, ["cmux-2026-12-07-150200.ips"])["launch_ok"])
        died = [{"side": "head", "n": 1, "report": {"arms": {"small": {"launch_ready_s": 1.3, "error": "ConnectionRefusedError"}}}}]
        out = summary.launch_check(died, [])
        self.assertFalse(out["launch_ok"])
        self.assertIn("ConnectionRefusedError", out["problems"][0])
        self.assertFalse(summary.launch_check([{"side": "head", "n": 1, "report": {"crashed": "small: app did not launch: crashed"}}], [])["launch_ok"])
        self.assertFalse(summary.launch_check([], [])["launch_ok"])  # nothing launched is not a pass


class Verify(unittest.TestCase):
    def pair(self, head_rows=3.0, head_call=200.0, head_stalled=20.0):
        runs = [{"side": "base", "n": 1, "report": report()},
                {"side": "head", "n": 1, "report": report(rows_made=head_rows, call=head_call, stalled=head_stalled, verdict="pass", reproduced=False)}]
        out = summary.summarize(runs)
        out["launch"] = {"launch_ok": True, "crash_reports": []}
        return out

    def test_a_fix_passes_when_its_target_moved_and_nothing_is_worse(self):
        check = summary.verify(self.pair(), None, "large.new_chat_tab.counts.rows_made", "76339")
        self.assertEqual((check["verdict"], check["target"]["moved_as_claimed"], check["worse_total"]), ("pass", True, 0))

    def test_a_target_that_did_not_move_fails(self):
        check = summary.verify(self.pair(head_rows=1501.0), None, "large.new_chat_tab.counts.rows_made", "1")
        self.assertEqual(check["verdict"], "fail")
        self.assertIn("did not move", " ".join(check["reasons"]))

    def test_a_worse_stable_metric_fails_and_an_unlisted_one_is_not_judged(self):
        slower = self.pair(head_call=400.0)
        self.assertEqual(summary.verify(slower, None, None, "1")["verdict"], "pass")  # counts only: a time is not judged
        check = summary.verify(slower, ["large.new_chat_tab.call_ms_p95"], None, "1")
        self.assertEqual((check["verdict"], check["worse"][0]["metric"]), ("fail", "large.new_chat_tab.call_ms_p95"))

    def test_an_unmeasured_line_never_passes(self):
        out = self.pair()
        for run in out["runs"]:
            run["perfect"] = [p for p in run["perfect"] if p["name"] != "state correct after bursts"]
        check = summary.verify(out, None, "large.new_chat_tab.counts.rows_made", "1")
        self.assertEqual(check["verdict"], "fail")
        self.assertIn("not measured", " ".join(check["reasons"]))

    def test_a_crash_report_fails_whatever_the_numbers(self):
        out = self.pair()
        out["launch"] = {"launch_ok": False, "crash_reports": ["cmux-2026-12-07-150200.ips"]}
        self.assertEqual(summary.verify(out, None, "large.new_chat_tab.counts.rows_made", "1")["verdict"], "fail")


class Summarize(unittest.TestCase):
    def runs(self):
        return ([{"side": "base", "n": n, "report": report(stalled=700 + 20 * n)} for n in (1, 2, 3)]
                + [{"side": "head", "n": n, "report": report(rows_made=3.0, stalled=20 + n, verdict="pass", reproduced=False)} for n in (1, 2, 3)])

    def test_the_fix_shows_as_a_change_and_the_repro_is_counted_on_the_base(self):
        out = summary.summarize(self.runs())
        self.assertEqual(out["repro"], {"runs": 3, "reproduced": 3, "not_measured": 0})
        self.assertIn("large.new_chat_tab.counts.rows_made", out["changed"])
        self.assertIn("large.chat_tab_load.stalled_ms_per_tab.median", out["changed"])
        self.assertIn("large.new_chat_tab.counts.rows_made", out["noise"]["stable"])
        self.assertNotIn("large.new_chat_tab.call_ms_p95", out["changed"])

    def test_one_side_three_times_is_a_noise_measurement(self):
        runs = [{"side": "head", "n": n, "report": report(call=call)} for n, call in ((1, 200.0), (2, 205.0), (3, 320.0))]
        out = summary.summarize(runs)
        self.assertIn("large.new_chat_tab.call_ms_p95", out["noise"]["unstable"])
        self.assertIn("large.new_chat_tab.counts.rows_made", out["noise"]["stable"])
        self.assertEqual(out["repro"]["reproduced"], 3)
        self.assertEqual(out["changed"], [])

    def test_a_run_with_no_report_is_listed_and_has_no_numbers(self):
        out = summary.summarize([{"side": "head", "n": 1, "report": {}}])
        self.assertEqual((out["runs"][0]["verdict"], out["metrics"], out["repro"]["not_measured"]), ("no report", {}, 1))

    def test_the_page_and_the_files(self):
        with tempfile.TemporaryDirectory() as folder:
            for run in self.runs():
                os.makedirs(os.path.join(folder, f"{run['side']}-{run['n']}"))
                with open(os.path.join(folder, f"{run['side']}-{run['n']}", "report.json"), "w") as handle:
                    json.dump(run["report"], handle)
            self.assertEqual(summary.main(["--run", folder, "--base", "a" * 40, "--head", "b" * 40, "--host", "mini"]), 0)
            with open(os.path.join(folder, "summary.html")) as handle:
                text = handle.read()
            self.assertIn("Reproduced in 3 of 3 base runs", text)
            self.assertIn("NOT MEASURED never passes".lower(), text.lower())
            with open(os.path.join(folder, "summary.json")) as handle:
                self.assertEqual(len(json.load(handle)["runs"]), 6)
        with tempfile.TemporaryDirectory() as folder:
            self.assertEqual(summary.main(["--run", folder]), 1)  # no report: not a success



def scroll_report(dropped, worst=40.0, rows=0.0, scenarios=("idle_wheel_fling", "stress_wheel_fling")):
    body = report()
    body["arms"]["large"]["competitors"] = {"scroll_frames": {"summary": {
        name: {"frames": 900, "dropped_pct": dropped, "worst_ms": worst, "rows_walked_per_frame": rows} for name in scenarios}}}
    return body


def scroll_runs(base, head, **more):
    return ([{"side": "base", "n": i + 1, "report": scroll_report(v)} for i, v in enumerate(base)]
            + [{"side": "head", "n": i + 1, "report": scroll_report(v, **more)} for i, v in enumerate(head)])


class ScrollFrames(unittest.TestCase):
    RULES = {"large.scroll_frames.stress_wheel_fling.dropped_pct": {"pct": 30.0, "abs": 2.0},
             "large.scroll_frames.idle_wheel_fling.dropped_pct": {"pct": 30.0, "abs": 2.0},
             "large.scroll_frames.stress_wheel_fling.rows_walked_per_frame": {"pct": 10.0, "abs": 1.0}}

    def test_the_lane_s_numbers_are_metrics(self):
        flat = summary.flatten(scroll_report(12.5))
        self.assertEqual(flat["large.scroll_frames.stress_wheel_fling.dropped_pct"], 12.5)
        self.assertEqual(flat["large.scroll_frames.idle_wheel_fling.worst_ms"], 40.0)

    def test_thresholds_are_one_and_a_half_times_the_widest_control_range(self):
        rules = summary.scroll_noise([{"large.scroll_frames.stress_wheel_fling.dropped_pct": [10.0, 12.0, 11.0]},
                                      {"large.scroll_frames.stress_wheel_fling.dropped_pct": [20.0, 26.0, 24.0],
                                       "large.scroll_frames.stress_wheel_fling.worst_ms": [50.0, 50.0]}])
        rule = rules["large.scroll_frames.stress_wheel_fling.dropped_pct"]
        self.assertEqual(rule["control_range_abs"], 6.0)
        self.assertEqual(rule["abs"], 9.0)
        self.assertEqual(rule["pct"], 37.5)  # 6 of a median of 24 is 25%, times 1.5
        self.assertNotIn("large.scroll_frames.stress_wheel_fling.worst_ms", rules)  # two runs say nothing about noise

    def test_one_build_over_several_runs_is_one_control_and_two_builds_are_refused(self):
        import large_session_scroll_noise as noise
        with tempfile.TemporaryDirectory() as root:
            def run(name, side, values, commit):
                for n, value in enumerate(values, 1):
                    folder = os.path.join(root, name, f"{side}-{n}")
                    os.makedirs(folder)
                    with open(os.path.join(folder, "report.json"), "w") as handle:
                        json.dump(dict(scroll_report(value), run_here={"commit": commit}), handle)
            run("a", "base", [10.0, 12.0], "aaaa")
            run("b", "head", [11.0, 16.0], "aaaa")
            run("c", "head", [30.0, 31.0, 32.0], "bbbb")
            a, b, c = (os.path.join(root, name) for name in "abc")
            # Two runs of two are no control each (under three runs); joined they are one of four.
            alone, _ = noise.controls([f"{a}:base", f"{b}:head"])
            self.assertEqual(summary.scroll_noise(alone), {})
            joined, sources = noise.controls([f"{a}:base+{b}:head"])
            rule = summary.scroll_noise(joined)["large.scroll_frames.stress_wheel_fling.dropped_pct"]
            self.assertEqual((rule["control_range_abs"], rule["control_runs"]), (6.0, 4))
            self.assertEqual((sources[0]["runs"], sources[0]["commit"]), (4, "aaaa"))
            with self.assertRaises(SystemExit):
                noise.controls([f"{a}:base+{c}:head"])
            self.assertIsNone(sources[0]["path"])  # these reports are from a lane that did not read its path
            # One file of thresholds is one path: the controls say theirs, and one that mixes or did not prove it is refused.
            def run_on(name, took, values=(10.0, 11.0, 12.0)):
                for n, value in enumerate(values, 1):
                    folder = os.path.join(root, name, f"head-{n}")
                    os.makedirs(folder)
                    body = dict(scroll_report(value), run_here={"commit": "cccc"})
                    body["arms"]["large"]["competitors"]["scroll_frames"]["input"] = {"path": took[n - 1] if isinstance(took, list) else took}
                    with open(os.path.join(folder, "report.json"), "w") as handle:
                        json.dump(body, handle)
            run_on("app1", "app")
            run_on("app2", "app")
            run_on("short1", "short")
            run_on("lost", ["app", "unknown", "app"])
            app1, app2, short1, lost = (os.path.join(root, name) for name in ("app1", "app2", "short1", "lost"))
            self.assertEqual([source["path"] for source in noise.controls([f"{app1}:head", f"{app2}:head"])[1]], ["app", "app"])
            for refused in ([f"{app1}:head", f"{short1}:head"], [f"{lost}:head"], [f"{app1}:head+{short1}:head"]):
                with self.assertRaises(SystemExit):
                    noise.controls(refused)
            out = os.path.join(root, "noise.json")
            self.assertEqual(noise.main(["--out", out, f"{app1}:head", f"{app2}:head"]), 0)
            self.assertEqual((summary.scroll_rules_path(out), bool(summary.scroll_rules(out))), ("app", True))
            self.assertIsNone(summary.scroll_rules_path(os.path.join(root, "none.json")))

    def test_a_head_inside_the_control_noise_is_not_worse(self):
        gate = summary.scroll_gate(summary.summarize(scroll_runs([10.0], [12.5]))["metrics"], self.RULES)
        self.assertTrue(gate["ran"])
        self.assertEqual(gate["worse"], [])
        self.assertEqual(gate["judged"], 3)

    def test_a_head_past_the_control_noise_is_worse_and_fails_the_verify(self):
        made = summary.summarize(scroll_runs([10.0], [14.0]))
        made["launch"] = {"launch_ok": True, "crash_reports": []}
        check = summary.verify(made, None, None, "1", scroll=self.RULES)
        self.assertEqual([w["metric"] for w in check["scroll_frames"]["worse"]],
                         ["large.scroll_frames.idle_wheel_fling.dropped_pct", "large.scroll_frames.stress_wheel_fling.dropped_pct"])
        self.assertEqual(check["verdict"], "fail")
        self.assertTrue(any("scroll-frame" in reason for reason in check["reasons"]))

    def test_whole_list_work_per_frame_is_worse_whatever_the_frames_say(self):
        gate = summary.scroll_gate(summary.summarize(scroll_runs([10.0], [10.0], rows=1500.0))["metrics"], self.RULES)
        self.assertEqual([w["metric"] for w in gate["worse"]], ["large.scroll_frames.stress_wheel_fling.rows_walked_per_frame"])

    def test_a_scenario_base_measured_and_head_did_not_never_passes(self):
        made = summary.summarize(scroll_runs([10.0], [10.0], scenarios=("idle_wheel_fling",)))
        made["launch"] = {"launch_ok": True, "crash_reports": []}
        check = summary.verify(made, None, None, "1", scroll=self.RULES)
        self.assertEqual(check["scroll_frames"]["not_measured"], ["large.scroll_frames.stress_wheel_fling.dropped_pct"])
        self.assertEqual(check["verdict"], "fail")

    def test_a_hover_card_is_read_from_the_cards_and_from_its_window_s_passes(self):
        import importlib
        lane = importlib.import_module("large_session_lane_scroll_frames")
        self.assertEqual(lane.card_state({"card_showing": "true", "shown_target": "workspace(1)", "pending_target": "-", "phase": "shown"}),
                         {"showing": True, "shown_target": "workspace(1)", "pending_target": None, "phase": "shown"})
        self.assertIn("error", lane.card_state({"error": "unknown method"}))
        self.assertIn("error", lane.card_state({}))  # an app that says nothing of a card: unknown, never "no card"
        self.assertIsNone(lane.card_passes({"intervals_ms": [16.7]}))
        self.assertEqual(lane.card_passes({"window_passes": {"ShellWindow 3": {"passes": 9, "frames": 9}}}), {"passes": 0, "frames": 0})
        self.assertEqual(lane.card_passes({"window_passes": {"HoverCardPanel 7": {"passes": 363, "frames": 300}, "HoverCardPanel 8": {"passes": 2, "frames": 2}}}),
                         {"passes": 365, "frames": 302})
        none, shown, unknown = {"showing": False}, {"showing": True}, {"error": "x"}
        self.assertIs(lane.card_told(none, none, {"passes": 0, "frames": 0})["carried"], False)
        self.assertIs(lane.card_told(none, none, {"passes": 3, "frames": 3})["carried"], True)   # opened and closed inside the window
        self.assertIs(lane.card_told(none, shown, None)["carried"], True)
        self.assertIs(lane.card_told(unknown, unknown, None)["carried"], None)                    # the app told nothing: unknown
        self.assertIs(lane.card_told(unknown, unknown, {"passes": 0, "frames": 0})["carried"], False)
        rows = {"a": {"frames": 10, "dropped_pct": 1.0, "hover_card": {"carried": True}}, "b": {"frames": 10, "dropped_pct": 1.0, "hover_card": {"carried": None}}}
        self.assertEqual((lane.summary(rows)["a"]["hover_card"], "hover_card" in lane.summary(rows)["b"]), (1, False))

    def test_a_gated_scenario_that_carried_a_hover_card_is_not_judged_and_never_passes(self):
        runs = scroll_runs([10.0], [14.0])
        for run in runs:
            lane = run["report"]["arms"]["large"]["competitors"]["scroll_frames"]
            for name in lane["summary"]:
                lane["summary"][name]["hover_card"] = 1 if (run["side"], name) == ("head", "stress_wheel_fling") else 0
        made = summary.summarize(runs)
        made["launch"] = {"launch_ok": True, "crash_reports": []}
        check = summary.verify(made, None, None, "1", scroll=self.RULES)
        frames = check["scroll_frames"]
        self.assertEqual(frames["carried_card_gated"], ["large.scroll_frames.stress_wheel_fling (head)"])
        self.assertEqual([w["metric"] for w in frames["worse"]], ["large.scroll_frames.idle_wheel_fling.dropped_pct"])  # the clean one is still judged
        self.assertEqual(check["verdict"], "fail")
        self.assertTrue(any("hover card" in reason for reason in check["reasons"]))
        # hover_card is a flag: the noise tool makes no threshold of it, and the gate judges no such row.
        self.assertEqual(summary.scroll_noise([{"large.scroll_frames.stress_flick.hover_card": [0, 0, 1]}]), {})
        clean = summary.scroll_gate(summary.summarize(scroll_runs([10.0], [12.5]))["metrics"], self.RULES)
        self.assertEqual((clean["carried_card"], clean["carried_card_gated"]), ([], []))

    def test_a_side_whose_main_thread_sample_did_not_add_up_fails(self):
        runs = scroll_runs([10.0], [10.2])
        for run in runs:
            lane = run["report"]["arms"]["large"]["competitors"]["scroll_frames"]
            lane["summary"]["stress_still_late"] = {"frames": 10, "dropped_pct": 1.0, "sample_failed": 1 if run["side"] == "head" else 0}
        made = summary.summarize(runs)
        made["launch"] = {"launch_ok": True, "crash_reports": []}
        check = summary.verify(made, None, None, "1", scroll=self.RULES)
        self.assertEqual(check["scroll_frames"]["sample_failed"], ["large.scroll_frames.stress_still_late (head)"])
        self.assertEqual(check["scroll_frames"]["worse"], [])  # nothing else is wrong with it: the sample alone fails the side
        self.assertEqual(check["verdict"], "fail")
        self.assertTrue(any("did not add up to its window" in reason for reason in check["reasons"]))
        # A flag, never a threshold; a run whose samples all added up names no side.
        self.assertEqual(summary.scroll_noise([{"large.scroll_frames.stress_still_late.sample_failed": [0, 0, 1]}]), {})
        self.assertEqual(summary.scroll_gate(summary.summarize(scroll_runs([10.0], [10.2]))["metrics"], self.RULES)["sample_failed"], [])

    def paths(self, base_flags, head_flags, base=(10.0,), head=(10.2,)):
        """Runs whose every scenario carries the lane's path flags: one dict per side, or one per run of the side."""
        made = scroll_runs(list(base), list(head))
        for run in made:
            flags = base_flags if run["side"] == "base" else head_flags
            flags = flags[run["n"] - 1] if isinstance(flags, list) else flags
            for row in run["report"]["arms"]["large"]["competitors"]["scroll_frames"]["summary"].values():
                row.update(flags)
        return made

    def checked(self, runs, thresholds_from=None):
        made = summary.summarize(runs)
        made["launch"] = {"launch_ok": True, "crash_reports": []}
        return made, summary.verify(made, None, None, "1", scroll=self.RULES, scroll_path=thresholds_from)

    def test_sides_on_one_proved_path_are_compared(self):
        for flags, word in (({"input_app": 0}, "short"), ({"input_app": 1}, "app")):
            _, check = self.checked(self.paths(flags, flags), word)
            frames = check["scroll_frames"]
            self.assertEqual((frames["paths"], frames["paths_differ"], frames["judged"]), ({"base": [word], "head": [word]}, [], 3))
            self.assertEqual((frames["thresholds_path"], frames["thresholds_off_path"]), (word, []))
            self.assertEqual(check["verdict"], "pass")
            _, worse = self.checked(self.paths(flags, flags, head=(30.0,)), word)
            self.assertEqual(len(worse["scroll_frames"]["worse"]), 2)  # a head past the noise is still called worse on either path

    def test_thresholds_from_one_path_do_not_judge_a_run_on_the_other(self):
        # Control runs on the short path say how far a short-path scroll's frames move by themselves, and nothing of the app path's.
        for thresholds_from, word in (("short", "short path"), (None, "no path they name")):
            _, check = self.checked(self.paths({"input_app": 1}, {"input_app": 1}, head=(30.0,)), thresholds_from)
            frames = check["scroll_frames"]
            self.assertEqual(frames["thresholds_off_path"], ["large.scroll_frames.idle_wheel_fling", "large.scroll_frames.stress_wheel_fling"])
            self.assertEqual((frames["paths_differ"], frames["judged"], frames["worse"]), ([], 0, []))
            self.assertEqual(check["verdict"], "fail")
            self.assertEqual([reason for reason in check["reasons"] if "scroll" in reason],
                             [reason for reason in check["reasons"] if f"the thresholds are from control runs on {word} and this run's scroll took app path" in reason])
        made, check = self.checked(self.paths({"input_app": 1}, {"input_app": 1}), "short")
        self.assertIn("app path; app path; the thresholds' control runs: short path<br><b class='fail'>not judged by thresholds from another path: "
                      "large.scroll_frames.idle_wheel_fling, large.scroll_frames.stress_wheel_fling</b>", summary.page(dict(made, verify=check)))
        # Thresholds that name a path do not judge a run from a lane that read none.
        old = self.checked(scroll_runs([10.0], [10.2]), "app")[1]
        self.assertEqual((old["scroll_frames"]["judged"], old["verdict"]), (0, "fail"))
        self.assertTrue(any("this run's scroll took no path it read" in reason for reason in old["reasons"]))
        # A lane from before the path was read says nothing of it, on both sides: compared as it always was.
        frames = self.checked(scroll_runs([10.0], [10.2]))[1]["scroll_frames"]
        self.assertEqual((frames["paths"], frames["paths_differ"], frames["judged"]), ({"base": ["None"], "head": ["None"]}, [], 3))

    def test_sides_on_different_paths_are_not_compared_and_never_pass(self):
        made, check = self.checked(self.paths({"input_app": 0}, {"input_app": 1}, head=(30.0,)), "app")
        frames = check["scroll_frames"]
        self.assertEqual(frames["paths"], {"base": ["short"], "head": ["app"]})
        self.assertEqual(frames["paths_differ"], ["large.scroll_frames.idle_wheel_fling (base short path, head app path)",
                                                  "large.scroll_frames.stress_wheel_fling (base short path, head app path)"])
        self.assertEqual(frames["paths_differ_gated"], frames["paths_differ"])
        self.assertEqual((frames["judged"], frames["worse"]), (0, []))  # three times the dropped frames on head, and nothing is called worse
        self.assertEqual(check["verdict"], "fail")
        self.assertEqual([reason for reason in check["reasons"] if "scroll" in reason],
                         [reason for reason in check["reasons"] if "did not scroll by one proved path" in reason])  # one reason, and it is this one
        text = summary.page(dict(made, verify=check))
        self.assertIn("<td>the path each side's scroll took into the app (base; head)</td><td>short path; app path; the thresholds' control runs: app path<br>", text)
        self.assertIn("not compared: large.scroll_frames.idle_wheel_fling (base short path, head app path)", text)
        self.assertIn("large.scroll_frames.stress_wheel_fling.dropped_pct (base, head; NOT a comparison: the sides scrolled by different paths)", text)
        self.assertIn("The scroll_frames rows of 2 scenarios are not a comparison:", text)  # beside the table that lists them as changed
        self.assertEqual(frames["headline"]["large.scroll_frames.stress_wheel_fling.dropped_pct"], {"base": 10.0, "head": 30.0, "gated": False, "not_compared": True})
        # A path the lane could not prove is no path: a head as good as base does not pass on it.
        for head, word in (({"input_unknown": 1}, "path not proved"), ({}, "path not read")):
            check = self.checked(self.paths({"input_app": 1}, head), "app")[1]
            self.assertEqual(check["verdict"], "fail", word)
            self.assertIn(f"(base app path, head {word})", check["scroll_frames"]["paths_differ"][0])
        # Runs of one side on different paths: "mixed", not compared either.
        mixed = self.checked(self.paths({"input_app": 1}, [{"input_app": 1}, {"input_unknown": 1}, {"input_app": 1}], base=(10.0, 10.1, 10.2),
                                        head=(10.0, 10.1, 10.2)), "app")[1]
        self.assertEqual((mixed["scroll_frames"]["paths"]["head"], mixed["verdict"]), (["mixed"], "fail"))

    def test_the_path_flags_and_the_spare_pool_s_numbers_are_told_and_get_no_threshold(self):
        self.assertEqual(summary.scroll_noise([{"large.scroll_frames.stress_flick.input_app": [1, 1, 1], "large.scroll_frames.stress_flick.input_unknown": [1, 1, 1],
                                                "large.scroll_frames.stress_flick.spare_during_scroll_ms": [10.0, 300.0, 50.0],
                                                "large.scroll_frames.stress_flick.spare_stalls": [1, 9, 4]}]), {})
        runs = self.paths({"input_app": 1, "spare_during_scroll_ms": 0.0, "spare_during_scroll_stalls": 0},
                          {"input_app": 1, "spare_during_scroll_ms": 900.0, "spare_during_scroll_stalls": 9})
        rules = dict(self.RULES, **{"large.scroll_frames.stress_wheel_fling.spare_during_scroll_ms": {"pct": 10.0, "abs": 1.0}})
        gate = summary.scroll_gate(summary.summarize(runs)["metrics"], rules, "app")
        self.assertEqual((gate["worse"], gate["judged"]), ([], 3))  # told beside the gated numbers: even a threshold written for it judges nothing
        self.assertEqual(gate["headline"]["large.scroll_frames.stress_wheel_fling.spare_during_scroll_ms"], {"base": 0.0, "head": 900.0, "gated": False})
        self.assertEqual(gate["headline"]["large.scroll_frames.stress_wheel_fling.spare_during_scroll_stalls"]["head"], 9)

    def test_a_check_without_the_lane_judges_no_scroll_frames(self):
        made = summary.summarize([{"side": "base", "n": 1, "report": report()}, {"side": "head", "n": 1, "report": report()}])
        gate = summary.scroll_gate(made["metrics"], self.RULES)
        self.assertEqual((gate["ran"], gate["judged"], gate["worse"], gate["not_measured"]), (False, 0, [], []))

    def test_with_three_runs_a_side_overlapping_ranges_are_not_worse(self):
        gate = summary.scroll_gate(summary.summarize(scroll_runs([10.0, 11.0, 16.0], [15.0, 15.5, 16.5]))["metrics"], self.RULES)
        self.assertEqual(gate["worse"], [])


class ScrollLane(unittest.TestCase):
    def setUp(self):
        import importlib
        self.lane = importlib.import_module("large_session_lane_scroll_frames")

    def test_dropped_refreshes_and_long_frames_are_counted_from_the_intervals(self):
        row = self.lane.frame_metrics({"refresh_ms": 16.667, "running": True,
                                       "intervals_ms": [16.67] * 6 + [33.33, 50.0, 16.67, 100.0],
                                       "main_ms": [2.0] * 6 + [20.0, 40.0, 2.0, 90.0]})
        self.assertEqual((row["frames"], row["dropped_slots"], row["expected_frames"]), (10, 8, 18))
        self.assertEqual((row["long_frames"], row["very_long_frames"]), (3, 2))
        self.assertEqual(row["worst_ms"], 100.0)
        self.assertEqual(row["main_over_refresh"], 3)
        self.assertAlmostEqual(row["dropped_pct"], 44.44, places=2)

    def test_the_fling_plan_is_fixed_and_reverses_at_full_speed(self):
        plan = self.lane.fling_plan()
        self.assertEqual((len(plan), sum(len(g) for g in plan)), (24, 1184))
        self.assertEqual(plan, self.lane.fling_plan())
        self.assertEqual((plan[2][-1], plan[3][-1]), (-400.0, 400.0))  # cut at full speed, then the other way
        self.assertLess(abs(plan[0][-1]), 4.5)  # a whole fling coasts to rest

    def test_a_scenario_with_an_error_gives_no_gated_number(self):
        self.assertEqual(self.lane.summary({"stress_wheel_fling": {"frames": 900, "dropped_pct": 3.0, "error": "did not scroll"}}),
                         {"stress_wheel_fling": {}})

    def test_the_pointer_fling_sends_the_pointer_before_every_wheel_event_and_takes_it_away(self):
        class Arm:
            def __init__(self, hover):
                self.calls, self.hover = [], hover

            def call(self, method, params=None, timeout=120):
                self.calls.append((method, dict(params or {})))
                return self.hover if (params or {}).get("action") == "hover" else {"delivered_to": "WorkspaceRowView"}

        lane, real_sleep = self.lane, self.lane.time.sleep
        lane.time.sleep = lambda seconds: None
        try:
            arm, times, delivered = Arm({"delivered": 2}), [], set()
            lane.wheel_fling_pointer(times, delivered, arm)
            actions = [params["action"] for _, params in arm.calls]
            events = sum(len(deltas) for deltas in lane.fling_plan())
            self.assertEqual(actions, ["hover", "scroll"] * events + ["leave"])
            self.assertEqual(len(times), events)  # one timed tick per wheel event: the pointer's event is inside it
            self.assertTrue(all("phase" not in params for _, params in arm.calls))  # wheel events: no phase
            self.assertEqual({(params["x"], params["y"]) for _, params in arm.calls if "x" in params}, {lane.POINT})
            self.assertEqual(lane.POINTS_SENT["wheel_fling_pointer"], lane.POINTS_SENT["wheel_fling"])
            # A pointer event no tracking area took is an error (no number), and the pointer still leaves.
            deaf = Arm({"delivered": 0})
            with self.assertRaises(RuntimeError):
                lane.wheel_fling_pointer([], set(), deaf)
            self.assertEqual([params["action"] for _, params in deaf.calls], ["hover", "leave"])
        finally:
            lane.time.sleep = real_sleep

    def test_the_memory_taker_never_goes_past_warn_and_ends_under_the_disk_floor(self):
        import large_session_host_load as load
        step = lambda level, swap=0.0, disk=60.0, held=10: load.next_step(level, swap, disk, held, 40, 3.0)
        self.assertEqual(step(1), "take")                 # normal pressure, room left: one more GiB
        self.assertEqual(step(2), "hold")                 # warn: no more is taken
        self.assertEqual(step(4), "give4")                # past warn: memory goes back at once
        self.assertEqual(step(1, swap=3.0), "hold")       # the swap cap stops the taking
        self.assertEqual(step(2, swap=5.5), "give2")      # swap 2 GiB over its cap: memory goes back
        self.assertEqual(step(1, held=40), "hold")        # the cap is held
        self.assertEqual(step(0), "hold")                 # a level that cannot be read takes nothing
        self.assertEqual(step(1, disk=34.9), "quit")      # under the disk floor: everything back, whatever the level
        self.assertEqual(step(4, disk=34.9), "quit")
        self.assertGreaterEqual(load.DISK_FLOOR_GIB, 35)

    def test_the_filmed_scenario_is_told_and_never_gated(self):
        lane = self.lane
        flat = lane.summary({"stress_wheel_fling": {"frames": 900, "dropped_pct": 3.0}, lane.FILMED: {"frames": 800, "dropped_pct": 9.0}})
        self.assertEqual(sorted(flat), ["stress_wheel_fling"])

    def test_a_recorder_that_fails_does_not_lose_the_scenario(self):
        class Arm:
            out = tempfile.gettempdir()

            def call(self, method, params=None, timeout=120):
                raise RuntimeError("unknown method")

        ran = []
        movie = self.lane.filmed(Arm(), "x", lambda: ran.append(1))
        self.assertEqual(ran, [1])
        self.assertIn("unknown method", movie["start_error"])
        self.assertIn("unknown method", movie["stop_error"])

    def test_a_window_with_no_frame_is_unmeasured_not_zero(self):
        row = self.lane.frame_metrics({"error": "unknown method"})
        self.assertIsNone(row["frames"])
        self.assertNotIn("dropped_pct", row)
        self.assertEqual(self.lane.summary({"idle_wheel_fling": row}), {"idle_wheel_fling": {}})

    def test_the_gate_judges_the_gated_scenarios_and_tells_the_rest(self):
        # The still moved by 17 points between two runs of one build: it is told and judges nothing, even with a threshold.
        rules = dict(ScrollFrames.RULES, **{"large.scroll_frames.stress_still.dropped_pct": {"pct": 10.0, "abs": 1.0}})
        runs = ([{"side": "base", "n": 1, "report": scroll_report(10.0, scenarios=("stress_wheel_fling", "stress_flick", "stress_still"))}]
                + [{"side": "head", "n": 1, "report": scroll_report(10.0, scenarios=("stress_wheel_fling", "stress_flick", "stress_still"))}])
        runs[1]["report"]["arms"]["large"]["competitors"]["scroll_frames"]["summary"]["stress_still"]["dropped_pct"] = 45.0
        gate = summary.scroll_gate(summary.summarize(runs)["metrics"], rules)
        self.assertEqual(gate["worse"], [])
        self.assertEqual(gate["headline"]["large.scroll_frames.stress_still.dropped_pct"], {"base": 10.0, "head": 45.0, "gated": False})
        self.assertTrue(gate["headline"]["large.scroll_frames.stress_wheel_fling.dropped_pct"]["gated"])
        self.assertEqual(summary.SCROLL_REQUIRED, ("idle_wheel_fling", "stress_wheel_fling", "stress_flick"))
        # A head that did not measure the flick base measured never passes.
        runs[1]["report"]["arms"]["large"]["competitors"]["scroll_frames"]["summary"].pop("stress_flick")
        self.assertEqual(summary.scroll_gate(summary.summarize(runs)["metrics"], rules)["not_measured"],
                         ["large.scroll_frames.stress_flick.dropped_pct"])

    def test_the_app_s_function_of_a_frame(self):
        name = self.lane.app_function
        self.assertEqual(name("CEFTab.setContentVisible(_:) (in CmuxNextApp) (CEFTab.swift:887)"), "CEFTab.setContentVisible")
        self.assertEqual(name("partial apply for closure #1 in closure #1 in CEFRuntime.initialize(_:prep:environment:) (in CmuxNextApp) (/<compiler-generated>:0)"),
                         "CEFRuntime.initialize")
        self.assertEqual(name("render #1 (_:) in AgentPaneNewTabPrefetch.start(view:parking:covers:) (in CmuxNextApp) (AgentPaneNewTabPrefetch.swift:90)"),
                         "AgentPaneNewTabPrefetch.start")
        self.assertEqual(name("closure #1 in static DaemonNotificationFollowers.follow(_:arrived:) (in CmuxNextApp) (DaemonNotificationFollowers.swift:38)"),
                         "DaemonNotificationFollowers.follow")
        self.assertEqual(name("specialized static MainActor.assumeIsolated<A>(_:file:line:) (in CmuxNextApp) (/<compiler-generated>:0)"), "MainActor.assumeIsolated")
        self.assertEqual(name("PageWebView.layout() (in CmuxNextApp) (PageWebView.swift:678)"), "PageWebView.layout")
        # An @objc entry names nothing (atos named one after its neighbour: `@objc BrowserChromeView.goBack() + 116` under a layout pass).
        self.assertIsNone(name("@objc BrowserChromeView.goBack() (in CmuxNextApp) + 116"))
        # The runtime's own code in the app's image is nobody's function: the owner is the function around it.
        for helper in ("destroy for SidebarWorkspace.Fields (in CmuxNextApp) (/<compiler-generated>:0)",
                       "specialized Set._Variant.insert<A>(_:) (in CmuxNextApp) (/<compiler-generated>:0)",
                       "specialized __RawDictionaryStorage.find<A>(_:) (in CmuxNextApp) (/<compiler-generated>:0)",
                       "initializeWithCopy for SidebarRow (in CmuxNextApp) (/<compiler-generated>:0)",
                       "_RNvCsfLfy6EI15iL_7___rustc14___rust_realloc (in libcmux_app_ffi.dylib) (alloc.rs:1)",
                       "_$LT$alloc..collections..btree..map..IntoIter$LT$K$C$V$C$A$GT$$u20$as$u20$core..ops..drop..Drop$GT$::drop (in libcmux_app_ffi.dylib) (map.rs:1)"):
            self.assertIsNone(name(helper), helper)
        self.assertEqual(name("CmuxNextApp +0x90c3d0"), "CmuxNextApp +0x90c3d0")  # no dSYM named it: still the app's
        self.assertIsNone(name("partial apply for thunk for @escaping @callee_guaranteed () -> () (in CmuxNextApp) (/<compiler-generated>:0)"))
        self.assertIsNone(name("AppKit -[NSView layoutSubtreeIfNeeded] + 96"))
        self.assertIsNone(name("Chromium Embedded Framework +0x1a2b3c"))
        self.assertIsNone(name("main (in cmux) + 40"))

    STALLS = [
        {"ms": 297.1, "cpu_ms": 13.6, "owner": "none", "frames": [
            "libsystem_kernel.dylib mach_msg2_trap + 8", "Chromium Embedded Framework +0x52a1b0",
            "partial apply for closure #1 in closure #1 in CEFRuntime.initialize(_:prep:environment:) (in CmuxNextApp) (/<compiler-generated>:0)",
            "CEFStartSteps.pump(windowPending:_:) (in CmuxNextApp) (CEFStartSteps.swift:90)",
            "CEFMessagePump.fire() (in CmuxNextApp) (CEFMessagePump.swift:186)",
            "partial apply for closure #1 in CEFRunLoopPumpTimer.init() (in CmuxNextApp) (/<compiler-generated>:0)",
            "CoreFoundation __CFRunLoopDoTimer + 1084", "AppKit -[NSApplication run] + 396", "main (in cmux) + 40"]},
        {"ms": 132.2, "cpu_ms": 105.4, "owner": "NewTabSparePool.fit", "frames": [
            "libswiftCore.dylib Swift.String.write(Swift.String) -> () + 0", "CEFTab.setContentVisible(_:) (in CmuxNextApp) (CEFTab.swift:887)",
            "PageWebView.layout() (in CmuxNextApp) (PageWebView.swift:678)", "AppKit -[NSView layoutSubtreeIfNeeded] + 96",
            "NewTabSparePool.fitParked() (in CmuxNextApp) (NewTabSparePool+TargetGeometry.swift:24)",
            "partial apply for closure #3 in NewTabSparePool.paneLayoutDidChange(in:) (in CmuxNextApp) (/<compiler-generated>:0)",
            "partial apply for thunk for @escaping @callee_guaranteed () -> () (in CmuxNextApp) (/<compiler-generated>:0)",
            "partial apply for closure #1 in LayoutRootView.runStillWork() (in CmuxNextApp) (/<compiler-generated>:0)",
            "MainFrameBudget.run<A>(_:owner:_:) (in CmuxNextApp) (MainFrameBudget.swift:296)", "FrameClient.fire(_:) (in CmuxNextApp) (FrameClient.swift:117)",
            "FrameScheduler.frameDidFire(timestamp:refreshInterval:) (in CmuxNextApp) (FrameScheduler.swift:366)"]},
        {"ms": 107.8, "cpu_ms": 73.2, "owner": "none", "frames": [
            "AppKit -[NSView _setHidden:setNeedsDisplay:] + 436", "CEFTab.setContentVisible(_:) (in CmuxNextApp) (CEFTab.swift:904)",
            "PageWebView.layout() (in CmuxNextApp) (PageWebView.swift:678)",
            "render #1 (_:) in AgentPaneNewTabPrefetch.start(view:parking:) (in CmuxNextApp) (AgentPaneNewTabPrefetch.swift:90)"]},
        {"ms": 60.0, "cpu_ms": 55.0, "owner": "none", "frames": ["AppKit -[NSView _layoutSubtreeWithOldSize:] + 100", "AppKit +0x104abec"]},
    ]

    def test_stall_owners_are_the_app_s_function_the_thread_was_in_with_what_started_it(self):
        rows = self.lane.stall_owners(self.STALLS)
        self.assertEqual([(r["owner"], r["stalls"], r["ms"]) for r in rows],
                         [("CEFRuntime.initialize", 1, 297.1), ("CEFTab.setContentVisible", 2, 240.0),
                          ("no app frame: AppKit -[NSView _layoutSubtreeWithOldSize:]", 1, 60.0)])
        # Two lines of one function are one owner; the frame scheduler and thunks start nothing; `main` is no owner.
        self.assertEqual(rows[1]["started_by"], {"NewTabSparePool.paneLayoutDidChange": 132.2, "AgentPaneNewTabPrefetch.start": 107.8})
        self.assertEqual(rows[0]["started_by"], {"CEFRunLoopPumpTimer.init": 297.1})
        self.assertEqual(rows[0]["cpu_ms"], 13.6)  # a wait: 13.6 ms of CPU in 297 ms
        self.assertEqual(rows[1]["journal_owners"], {"NewTabSparePool.fit": 132.2, "none": 107.8})
        self.assertEqual(self.lane.stall_owners([]), [])

    def test_a_long_window_is_told_per_slice(self):
        # 2 s at 60 Hz in 1 s slices: the first second clean, the second with every other refresh dropped.
        frames = [[16.667, 2.0]] * 60 + [[33.333, 20.0]] * 30
        stalls = [{"start_uptime_ns": 1_000_000_000 + 1_400_000_000, "ms": 80.0}, {"start_uptime_ns": 1_000_000_000 + 100_000_000, "ms": 55.0}]
        rows = self.lane.slice_rows(frames, 16.667, stalls, 1_000_000_000, slice_s=1.0)
        self.assertEqual([(r["slice"], r["frames"], r["dropped_slots"], r["dropped_pct"]) for r in rows], [(1, 60, 0, 0.0), (2, 30, 30, 50.0)])
        self.assertEqual([(r["stalls"], r["stall_ms"]) for r in rows], [(1, 55.0), (1, 80.0)])
        self.assertEqual(rows[1]["main_ms_per_frame"], 20.0)
        # With no start on the journal's clock the stalls are not placed (None, never 0).
        self.assertEqual([r["stalls"] for r in self.lane.slice_rows(frames, 16.667, stalls, None, slice_s=1.0)], [None, None])
        self.assertEqual(self.lane.slice_rows([], 16.667, stalls, 5, slice_s=1.0), [])
        # A window that ends a little after its last whole slice has no slice of a few frames: the tail joins the last.
        tail = self.lane.slice_rows(frames + [[16.667, 2.0]] * 6, 16.667, [], 1_000_000_000, slice_s=1.0)
        self.assertEqual([(r["slice"], r["frames"]) for r in tail], [(1, 60), (2, 36)])
        # A tail of a quarter of a slice or more is a slice of its own.
        self.assertEqual(len(self.lane.slice_rows(frames + [[16.667, 2.0]] * 20, 16.667, [], 1_000_000_000, slice_s=1.0)), 3)

    SAMPLE = """Analysis of sampling cmux (pid 1) every 1 millisecond
Call graph:
    1000 Thread_1   DispatchQueue_1: com.apple.main-thread  (serial)
    + 1000 start  (in dyld) + 6652  [0x196240d7c]
    +   1000 main  (in cmux) + 40  [0x1001f4740]
    +     1000 -[NSApplication run]  (in AppKit) + 480  [0x19e91d0e0]
    +       600 _DPSNextEvent  (in AppKit) + 684  [0x19e929a44]
    +       ! 600 __CFRunLoopRun  (in CoreFoundation) + 1208  [0x1963a1f3c]
    +       !   600 __CFRunLoopServiceMachPort  (in CoreFoundation) + 160  [0x1963a3704]
    +       !     600 mach_msg2_trap  (in libsystem_kernel.dylib) + 8  [0x1962cac34]
    +       400 __CFRunLoopRun  (in CoreFoundation) + 1852  [0x1963a21c0]
    +         250 __CFRunLoopDoTimers  (in CoreFoundation) + 280  [0x1963b6adc]
    +         ! 250 ???  (in CmuxNextApp)  load address 0x104f2c000 + 0x90c3d0  [0x1058383d0]
    +         !   200 ???  (in CmuxNextApp)  load address 0x104f2c000 + 0x90d000  [0x105839000]
    +         !   : 150 ???  (in Chromium Embedded Framework)  load address 0x110000000 + 0x52a1b0  [0x11052a1b0]
    +         !   : | 150 mach_msg2_trap  (in libsystem_kernel.dylib) + 8  [0x1962cac34]
    +         !   : 50 objc_msgSend  (in libobjc.A.dylib) + 32  [0x19618c020]
    +         100 __CFRunLoopDoObservers  (in CoreFoundation) + 536  [0x1963a0b18]
    +         ! 100 CA::Transaction::commit()  (in QuartzCore) + 1234  [0x19f000000]
    +         50 __CFRunLoopDoSource0  (in CoreFoundation) + 172  [0x1963a0e2c]
    +           50 FrameScheduler.frameDidFire(timestamp:refreshInterval:)  (in CmuxNextApp) + 88  [0x105000000]
    +             50 SidebarView.observe()  (in CmuxNextApp) + 400  [0x105000400]
    1000 Thread_2
    + 1000 start_wqthread  (in libsystem_pthread.dylib) + 8  [0x19ac4b0f0]

Total number in stack (recursive counted multiple, when >=5):

Binary Images:
       0x104f2c000 -        0x106a3bfff +CmuxNextApp (0) <AAAA> /x/CmuxNextApp
"""

    def test_the_main_thread_s_sample_is_read_by_the_app_s_function(self):
        read = self.lane.sample_stacks(self.SAMPLE)
        self.assertEqual(read["samples"], 1000)
        self.assertEqual(sum(count for count, _ in read["stacks"]), 1000)  # every sample ends in exactly one frame
        self.assertIn([150, ["dyld start", "main (in cmux)", "AppKit -[NSApplication run]", "CoreFoundation __CFRunLoopRun",
                             "CoreFoundation __CFRunLoopDoTimers", "CmuxNextApp +0x90c3d0", "CmuxNextApp +0x90d000",
                             "Chromium Embedded Framework +0x52a1b0", "libsystem_kernel.dylib mach_msg2_trap"]], read["stacks"])
        # Named as the run's dSYMs would: 2 s of sampling for 1,000 samples is 2 ms a sample.
        names = {"CmuxNextApp +0x90c3d0": "partial apply for closure #1 in CEFRunLoopPumpTimer.init() (in CmuxNextApp) (/<compiler-generated>:0)",
                 "CmuxNextApp +0x90d000": "CEFMessagePump.fire() (in CmuxNextApp) (CEFMessagePump.swift:186)"}
        stacks = [[count, [names.get(f, f) for f in frames]] for count, frames in read["stacks"]]
        table = self.lane.sample_table(stacks, read["samples"], 2.0)
        self.assertEqual((table["ms_per_sample"], table["idle_ms"], table["busy_ms"], table["app_ms"]), (2.0, 1200.0, 800.0, 600.0))
        self.assertEqual([(r["frame"], r["ms"], r["waiting_ms"]) for r in table["by_first_app_frame"]],
                         [("CEFRunLoopPumpTimer.init", 500.0, 300.0), ("SidebarView.observe", 100.0, 0.0)])  # past the frame scheduler
        self.assertEqual([(r["frame"], r["ms"]) for r in table["by_deepest_app_frame"]],
                         [("CEFMessagePump.fire", 400.0), ("CEFRunLoopPumpTimer.init", 100.0), ("SidebarView.observe", 100.0)])
        self.assertEqual(table["no_app_frame"], [{"frame": "CoreFoundation __CFRunLoopDoObservers > QuartzCore CA::Transaction::commit()", "ms": 200.0}])
        self.assertEqual(self.lane.sample_stacks("nothing here")["samples"], 0)
        self.assertIn("com.apple.main-thread", read["thread"])
        self.assertEqual((read["chosen_by"], read["thread_index"], read["threads"], read["thread_samples"], read["process_samples"], read["accounted"]),
                         ("stack", 0, 2, 1000, 1000, 1000))
        # idle + busy is counted from the stacks read, not the window less the idle: it is what the guard checks.
        self.assertEqual(table["idle_ms"] + table["busy_ms"], 2000.0)

    THREADS = """Call graph:
    700 Thread_25095342: com.apple.NSEventThread
    + 700 mach_msg2_trap  (in libsystem_kernel.dylib) + 8  [0x1962cac34]
    700 Thread_25095376: cmux-next main-thread watchdog
    + 700 MainThreadWatchdog.start()  (in CmuxNextApp) + 96  [0x105000900]
    +   700 __semwait_signal  (in libsystem_kernel.dylib) + 8  [0x1962ce000]
    700 Thread_25095306: CrBrowserMain
    + 700 start  (in dyld) + 6652  [0x196240d7c]
    +   700 -[NSApplication run]  (in AppKit) + 480  [0x19e91d0e0]
    +     500 mach_msg2_trap  (in libsystem_kernel.dylib) + 8  [0x1962cac34]
    +     200 SidebarView.observe()  (in CmuxNextApp) + 400  [0x105000400]
    350 Thread_25099999   DispatchQueue_1: com.apple.main-thread  (serial)
    + 350 __semwait_signal  (in libsystem_kernel.dylib) + 8  [0x1962ce000]

Total number in stack (recursive counted multiple, when >=5):
"""

    def test_the_main_thread_is_the_one_whose_stack_runs_the_app_whatever_the_threads_are_named(self):
        # As the bench app's report has it (run 20261208T061934Z-64565): the main thread is named "CrBrowserMain" by
        # Chromium, and the app's watchdog thread has "main-thread" in its name; here the main thread is not even the
        # first, and a later thread carries the main queue's name. Only the stack decides.
        read = self.lane.sample_stacks(self.THREADS)
        self.assertEqual((read["samples"], read["thread"], read["chosen_by"], read["thread_index"]), (700, "Thread_25095306: CrBrowserMain", "stack", 2))
        self.assertEqual(sorted(count for count, _ in read["stacks"]), [200, 500])
        self.assertFalse(any("MainThreadWatchdog" in frame for _, frames in read["stacks"] for frame in frames))
        self.assertEqual((read["threads"], read["threads_running_the_app"], read["process_samples"], read["accounted"]), (4, 1, 700, 700))
        named = self.lane.sample_stacks(self.THREADS.replace("-[NSApplication run]", "NSApplicationMain"))
        self.assertEqual((named["thread"], named["chosen_by"]), ("Thread_25095306: CrBrowserMain", "stack"))
        # A report in which no stack runs the app: the first thread of the process, said so, and warned of in the table.
        none = self.lane.sample_stacks(self.THREADS.replace("-[NSApplication run]", "somethingElse"))
        self.assertEqual((none["thread"], none["chosen_by"], none["thread_index"]), ("Thread_25095342: com.apple.NSEventThread", "first thread", 0))
        self.assertIn("first thread of the process", self.lane.sample_read(none, 7.0, None)["thread_warning"])
        self.assertNotIn("thread_warning", self.lane.sample_read(read, 7.0, None))

    def test_a_thread_that_does_not_add_up_to_the_sample_s_window_fails_and_its_tables_are_withheld(self):
        lane = self.lane
        read = lane.sample_stacks(self.THREADS)
        # 700 samples in 7 s, the tool timed at 7.07 s: 1% over what was asked, the tables stand.
        good = lane.sample_read(read, 7.0, 7.07)
        self.assertEqual((good["sum"]["ok"], good["sum"]["off_pct"], good["sum"]["window"], good["idle_ms"], good["busy_ms"]),
                         (True, 1.0, "timed from the tool's own lines", 5050.0, 2020.0))
        self.assertNotIn("failed", good)
        self.assertEqual(good["by_first_app_frame"][0]["frame"], "SidebarView.observe")
        self.assertEqual(lane.sample_read(read, 7.0, None)["sum"]["window"], "as asked, not timed")
        # What the sampler cost its slice, as an estimate from counts: the bench app's 7,000 samples in 13 s (1.857 ms
        # a sample) against the tool's 1.59 to 1.73 ms on a small process.
        cost = lane.sampler_cost({"ms_per_sample": 1.857, "samples": 7000})
        self.assertEqual((cost["app_stopped_ms_per_sample"], cost["app_stopped_ms"], cost["app_stopped_pct_of_sampled_time"], cost["at_most_pct"]),
                         ([0.13, 0.27], [889, 1869], [6.8, 14.4], 46.1))
        self.assertIn("estimate from sample counts, not measured", cost["what"])
        self.assertIsNone(lane.sampler_cost({"error": "the sampler was not started"}))
        self.assertEqual(lane.sampler_cost({"ms_per_sample": 1.2, "samples": 100})["app_stopped_ms"], [0, 0])  # never under nothing
        # It goes beside the sampled slice and no other; with no sample read the slice still says it was sampled.
        row = {"sampled_slice": 4, "slices": [{"slice": n} for n in (1, 2, 3, 4)], "main_thread_sample": {"ms_per_sample": 1.857, "samples": 7000}}
        lane.mark_sampled(row)
        self.assertEqual([bool(part.get("sampled")) for part in row["slices"]], [False, False, False, True])
        self.assertEqual((row["slices"][3]["sampler_cost"], row["sampler_cost"]), (cost, cost))
        bare = {"sampled_slice": 4, "slices": [{"slice": n} for n in (1, 2, 3, 4)], "main_thread_sample": {"error": "the sampler was not started"}}
        lane.mark_sampled(bare)
        self.assertEqual((bare["sampler_cost"], bare["slices"][3]["sampled"]), (None, True))
        self.assertIn("not comparable", bare["slices"][3]["sampler_cost"]["note"])
        # The tool sampled for half the time asked (it was cut, or the app left): the side fails.
        cut = lane.sample_read(read, 7.0, 3.5)
        self.assertEqual((cut["failed"], cut["sum"]["ok"], cut["sum"]["off_pct"]), (True, False, -50.0))
        self.assertIn("does not add up to the sample's window", cut["error"])
        for key in ("by_first_app_frame", "by_deepest_app_frame", "no_app_frame"):
            self.assertNotIn(key, cut)  # nothing to quote from a read that failed
        # A thread with half the samples of the process did not live through the window: never the main thread.
        short = dict(read, process_samples=1400)
        self.assertEqual((lane.sample_read(short, 7.0, 7.0)["failed"], lane.sample_read(short, 7.0, 7.0)["sum"]["off_pct"]), (True, -50.0))
        # Stacks that lost samples (a report cut short while it was written) do not add up either.
        lost = dict(read, stacks=[stack for stack in read["stacks"] if stack[0] != 200])
        self.assertTrue(lane.sample_read(lost, 7.0, 7.0)["failed"])
        # What the sum cannot see, said plainly: the watchdog thread adds up too. The stack rule is its guard.
        watchdog = lane.sample_stacks("""Call graph:
    700 Thread_25095376: cmux-next main-thread watchdog
    + 700 MainThreadWatchdog.start()  (in CmuxNextApp) + 96  [0x105000900]
    +   700 __semwait_signal  (in libsystem_kernel.dylib) + 8  [0x1962ce000]

Total number in stack (recursive counted multiple, when >=5):
""")
        self.assertEqual((watchdog["thread"], watchdog["chosen_by"]), ("Thread_25095376: cmux-next main-thread watchdog", "first thread"))
        self.assertTrue(lane.sample_read(watchdog, 7.0, 7.0)["sum"]["ok"])
        self.assertIn("thread_warning", lane.sample_read(watchdog, 7.0, 7.0))
        # The lane's own summary carries the flag the gate reads.
        rows = {"late": {"frames": 10, "dropped_pct": 1.0, "main_thread_sample": cut}, "fine": {"frames": 10, "dropped_pct": 1.0, "main_thread_sample": good},
                "none": {"frames": 10, "dropped_pct": 1.0, "main_thread_sample": {"error": "the sampler was not started"}}}
        told = lane.summary(rows)
        self.assertEqual((told["late"]["sample_failed"], told["fine"]["sample_failed"], "sample_failed" in told["none"]), (1, 0, False))
        # And the page says which thread was read, how it was chosen and what it added up to; a failed one says so.
        for sample, words in ((cut, ("FAILED its side", "does not add up")), (good, ("Thread_25095306: CrBrowserMain", "its stack holding AppKit", "1% off"))):
            body = report()
            body["arms"]["large"]["competitors"] = {"scroll_frames": {"scenarios": {"stress_still_late": {
                "frames": 10, "dropped_pct": 1.0, "main_thread_sample": sample, "sampled_slice": 1, "sampler_cost": cost,
                "slices": [{"slice": 1, "from_s": 0.0, "frames": 10, "dropped_pct": 1.0, "sampled": True, "sampler_cost": cost}]}},
                                                                      "summary": {"stress_still_late": {"frames": 10, "dropped_pct": 1.0}}}}
            text = summary.page(dict(summary.summarize([{"side": "head", "n": 1, "report": body}]), launch={}))
            for word in words + ("1 (sampled)", "Estimated from sample counts, not measured: 0.13 to 0.27 ms of every 1.86 ms, 889 to 1,869 ms in all",
                                 "6.8 to 14.4% of the sampled time; at most 46.1%"):
                self.assertIn(word, text)

    def test_a_stop_by_the_sampling_tool_is_set_apart_from_the_app_s_stalls(self):
        """`/usr/bin/sample` holds the app stopped while it reads a binary it has not read before; the app's watchdog
        then names whatever the main thread stood in (2026-12-08, cut 1's twin: AgentLaneStore.syncCells, 2,306.7 ms
        with 16.1 ms of them on the CPU). That is not the app's stall and must not be read as one."""
        lane = self.lane
        frames = ["libswiftCore.dylib Swift.Hasher.combine + 512", "AgentLaneStore.syncCells() (in CmuxNextApp) (AgentLaneStore.swift:283)",
                  "static SidebarScaleFixture.handle(_:localHost:workspaces:lanes:turns:) (in CmuxNextApp) (SidebarScaleFixture.swift:40)"]
        work = ["DesignCore.Cache.value<A, B>(_:_:as:else:) (in CmuxNextApp) (DesignCore.swift:115)",
                "SidebarView.observe() (in CmuxNextApp) (SidebarView.swift:90)"]
        stalls = [{"sequence": 765, "ms": 2306.7, "cpu_ms": 16.1, "owner": "debug.scale_fixture", "frames": frames},
                  {"sequence": 770, "ms": 65.1, "cpu_ms": 44.1, "owner": "none", "frames": work},
                  {"sequence": 769, "ms": 55.2, "cpu_ms": 28.8, "owner": "none", "frames": work},
                  {"sequence": 771, "ms": 1500.0, "cpu_ms": 900.0, "owner": "none", "frames": work},   # long and working: the app's
                  {"sequence": 772, "ms": 1200.0, "owner": "none", "frames": work},                    # no CPU figure: never the tool's
                  {"sequence": 773, "ms": 999.0, "cpu_ms": 1.0, "owner": "none", "frames": work}]      # a wait under a second: the app's
        self.assertEqual(lane.sampler_stops(stalls), [{"sequence": 765, "ms": 2306.7, "cpu_ms": 16.1, "journal_owner": "debug.scale_fixture"}])
        self.assertEqual(lane.sampler_stops(None), [])
        row = {"sampled_slice": 4, "stall_stacks": [dict(stall) for stall in stalls], "main_thread_sample": {"ms_per_sample": 1.933, "samples": 6733},
               "slices": [{"slice": 1, "worst_ms": 59.0}, {"slice": 2, "worst_ms": 58.5}, {"slice": 3, "worst_ms": 70.7}, {"slice": 4, "worst_ms": 2309.7}]}
        lane.mark_sampled(row)
        self.assertEqual([stop["sequence"] for stop in row["sampler_stops"]], [765])
        self.assertEqual([stall["sequence"] for stall in row["stall_stacks"] if stall.get("sampler_stop")], [765])
        self.assertEqual(row["without_sampler_stops"], {"stalls": 5, "stall_ms": 3819.3, "stall_max_ms": 1500.0})
        self.assertEqual(row["unsampled_worst_ms"], 70.7)  # the still's own worst: the slices the tool was not in
        # The owners' table names the app's stalls only: the fixture's turn does not own 2.3 s it never ran.
        class Arm:
            out = "/nonexistent"
        result = {"scenarios": {"stress_still_late": row}}
        lane.own_stalls(Arm(), result)
        owners = {owner["owner"]: owner["ms"] for owner in row["stall_owners"]}
        self.assertNotIn("AgentLaneStore.syncCells", owners)
        self.assertEqual(round(sum(owners.values()), 1), 3819.3)
        # A window that was not sampled has no tool to blame: the same stall stays the app's.
        plain = {"stall_stacks": [dict(stalls[0])], "slices": []}
        lane.mark_sampled(plain)
        self.assertEqual((plain["sampler_stops"], "without_sampler_stops" in plain, "unsampled_worst_ms" in plain), ([], False, False))
        # The tool's stop is not always in the journal: a sampled still with a 2.3 s frame and no such stall still says
        # what its unsampled slices' worst frame was.
        unseen = {"sampled_slice": 4, "stall_stacks": [dict(stalls[1])], "main_thread_sample": {"ms_per_sample": 2.018, "samples": 6471},
                  "slices": [{"slice": 1, "worst_ms": 123.1}, {"slice": 2, "worst_ms": 79.1}, {"slice": 3, "worst_ms": 83.3}, {"slice": 4, "worst_ms": 2348.1}]}
        lane.mark_sampled(unseen)
        self.assertEqual((unseen["sampler_stops"], unseen["unsampled_worst_ms"]), ([], 123.1))

    def test_the_sampler_s_window_is_timed_from_its_own_lines(self):
        lane = self.lane
        said = [(10.0, "Sampling process 1 for 13 seconds with 1 millisecond of run time between samples"), (23.05, "Sampling completed, processing symbols..."),
                (25.0, "Sample analysis of process 1 written to file /x")]
        self.assertEqual(lane.sample_window(said), 13.05)
        self.assertIsNone(lane.sample_window(said[:1]))
        self.assertIsNone(lane.sample_window([]))
        # The whole path with a stand-in for the tool: its lines are heard as it says them, the report is read, and a
        # window far from the asked one fails the read (0.3 s of sampling against the 13 s asked).
        script = ("import shutil, sys, time\n"
                  "print('Sampling process 1 for 13 seconds with 1 millisecond of run time between samples', flush=True)\n"
                  "time.sleep(0.3)\nprint('Sampling completed, processing symbols...', flush=True)\n"
                  "shutil.copy(sys.argv[1], sys.argv[2])\nprint('Sample analysis of process 1 written to file', flush=True)\n")
        real = lane.subprocess.Popen
        with tempfile.TemporaryDirectory() as folder:
            with open(os.path.join(folder, "report.txt"), "w") as handle:
                handle.write(self.THREADS)
            arm = type("Arm", (), {"out": folder, "bench": type("Bench", (), {"process": type("P", (), {"pid": 1})()})()})()
            lane.subprocess.Popen = lambda command, **more: real([sys.executable, "-c", script, os.path.join(folder, "report.txt"), command[-1]], **more)
            try:
                out = lane.sample_finish(arm, lane.sample_start(arm, 13))
            finally:
                lane.subprocess.Popen = real
        json.dumps(out)  # what the lane writes: nothing of the tool or its listener is left in it
        self.assertEqual((out["thread"], out["chosen_by"], out["sum"]["window"]), ("Thread_25095306: CrBrowserMain", "stack", "timed from the tool's own lines"))
        self.assertTrue(250 <= out["sum"]["window_ms"] <= 6000, out["sum"])
        self.assertTrue(out["failed"])
        self.assertNotIn("by_first_app_frame", out)

    def dry(self, path="short"):
        """The whole lane against an app that only answers (no Mac, no app): (out, arm, the lane's own file). `path`:
        "short" answers as an app from before its debug scroll took the app's own event path (no `debug.input_dispatch`),
        "app" as one after it (every scroll event counted by the input dispatch, the interactivity policy holding)."""
        lane = self.lane

        class Driver:
            def poll(self):
                return None

        class Arm:
            """Answers as an app whose list scrolls: one clip move per wheel event, a frame per 16.7 ms, one stall."""
            def __init__(self, folder):
                self.out, self.calls, self.acts, self.said, self.loads, self.named = folder, [], [], [], [], 0
                self.opts = type("Opts", (), {"scroll_host_load": "", "scroll_only": True, "tick_lanes": 4})()
                self.report = {"agents": {"chats": 3}}
                self.created, self.bench_ws, self.far_ws = ["bench", "far", "a", "b"], "bench", "far"
                self.bench = type("Bench", (), {"process": type("P", (), {"pid": 1})()})()
                self.moves = self.collapsed = self.dispatched = 0
                self.card = False  # a hover card shows: opened by the pointer over a row, as the app's stays without a real wheel
                self.lose = None   # a scenario's events the input dispatch does not count: (index of the frame window, how many)
                self.windows = 0

            def say(self, text):
                self.said.append(text)

            def ensure_targets(self, why=""):
                pass

            def name_frames(self, value):
                self.named += 1
                return {"named": 0}

            def hang_window(self):
                return {"after": 0}

            def hang_close(self, window):
                return {"stalls": 1, "stall_ms": 80.0, "max_ms": 80.0, "over_100ms": 0, "owners_ms": {"none": 80.0}}

            def start_turns(self, seconds, name, rate=None):
                self.loads.append(seconds)
                return Driver(), None

            def end_turns(self, driver, log, wait=60):
                return {"turns": 5, "failed": 0}

            def act(self, action, target=None, focus=True, **args):
                self.acts.append(action)
                if action == "workspaceGroup.collapseAll":
                    self.collapsed = 1
                if action == "workspaceGroup.expandAll":
                    self.collapsed = 0
                return {}

            def call(self, method, params=None, timeout=120):
                params = params or {}
                self.calls.append((method, params.get("action")))
                if method == "debug.mouse":
                    if params.get("action") == "hover":
                        over_pane = params.get("pane") == "focused"
                        left = ["exited:SidebarListView"] if over_pane and self.card else []
                        self.card = not over_pane
                        return {"delivered": 1, "crossings": left}
                    if params.get("action") == "leave":
                        return {}
                    self.moves += 0 if self.collapsed else 1
                    self.dispatched += 1
                    return {"delivered_to": "WorkspaceRowView", "delivered": 1}
                if method == "debug.sidebar_wheel":
                    self.dispatched += int(params.get("count") or 1)
                    return {}
                if method == "debug.input_dispatch":
                    if path == "short":
                        return {"error": {"code": "method_not_found", "message": "Unknown method debug.input_dispatch", "data": {"method": method}}}
                    return {"in_dispatch": False, "scroll_under_way": False, "input_under_way": False, "interacting": True, "person_intents": 0,
                            "dispatched": {"scrolls": self.dispatched, "scrolls_layout_took": 0, "key_downs": 0, "clicks": 0, "others": 3}}
                if method == "debug.hover_cards":
                    if params.get("dismiss"):
                        self.card = False
                    return {"card_showing": "true" if self.card else "false", "shown_target": "workspace(1)" if self.card else "-",
                            "pending_target": "-", "phase": "shown" if self.card else "idle"}
                if method == "debug.sidebar_perf":
                    if params.get("reset"):
                        self.moves = 0
                    return {"scroll_realizes": self.moves, "row_configures": self.moves}
                if method == "debug.frames" and params.get("action") == "start":
                    self.windows += 1
                    if self.lose and self.lose[0] == self.windows:
                        self.dispatched -= self.lose[1]  # as if that many of this window's events never reached the dispatch
                if method == "debug.frames":
                    passes = {"ShellWindow 3": {"passes": 60, "frames": 60}, "HoverCardPanel 9": {"passes": 40 if self.card else 0, "frames": 40 if self.card else 0}}
                    return ({"refresh_ms": 16.667, "intervals_ms": [16.667] * 50 + [33.333] * 10, "main_ms": [2.0] * 60, "window_passes": passes}
                            if params.get("action") == "stop" else {})
                if method == "debug.hangs":
                    return {"records": [{"sequence": 1, "duration_ms": 80.0, "cpu_ms": 70.0, "start_uptime_ns": 5, "task_owner": "NewTabSparePool.fit",
                                         "frames": ["CEFTab.setContentVisible(_:) (in CmuxNextApp) (CEFTab.swift:887)"] + ["AppKit x + 1"] * 70}]}
                if method == "debug.sidebar_rows":
                    rows = 2 if self.collapsed else 40
                    return {"windows": [{"rows": [{"key": f"workspace({i})", "frame": {"y": i * 30}, "window_frame": {"y": 200 + i * 30},
                                                   "view_frame": {"y": 0}} for i in range(rows)], "sections": []}]}
                if method == "debug.motion":
                    return {"capturing": True, "written": True, "frames": 10}
                return {}

        real = (lane.time.sleep, lane.sample_start, lane.host_state)
        lane.time.sleep = lambda seconds: None
        lane.sample_start = lambda arm, seconds: {"path": os.path.join(arm.out, "none.txt"), "error": "no sampler in a test"}
        lane.host_state = lambda: {"load1": 1.0}
        try:
            with tempfile.TemporaryDirectory() as folder:
                arm = Arm(folder)
                arm.lose = getattr(self, "lose", None)
                out = lane.run(arm)
                with open(os.path.join(folder, "scroll-frames.json")) as handle:
                    written = json.load(handle)
        finally:
            lane.time.sleep, lane.sample_start, lane.host_state = real
        return out, arm, written

    def test_the_whole_lane_runs_its_block_in_order_and_appends_after_what_is_compared(self):
        lane, test = self.lane, self
        out, arm, written = self.dry("short")
        names = list(out["scenarios"])
        # What is compared between builds, in the order every run so far had it; the appended ones after it.
        test.assertEqual(names[:9], ["idle_wheel_fling", "idle_flick", "idle_slow", "stress_wheel_fling", "stress_wheel_fling_pointer",
                                     "stress_flick", "stress_slow", "stress_burst", "stress_still"])
        test.assertEqual(names[9:], ["stress_wheel_fling_late", "stress_still_late", lane.FILMED, "collapsed_flick", "pinned_flick",
                                     "after_load_flick", "between_ramps_still", "ramp2_still", "ramp2_wheel_fling"])
        test.assertEqual(len(arm.loads), 2)  # the first window and the second ramp
        test.assertEqual(out["between_ramps"], [14.29] * 4)  # never under 5% dropped: four stills, each told, then the ramp
        for name in names:
            row = out["scenarios"][name]
            test.assertNotIn("error", row, name)
            test.assertEqual(row["stall_owners"][0]["owner"], "CEFTab.setContentVisible", name)
            test.assertLessEqual(len(row["stall_stacks"][0]["frames"]), lane.STACK_FRAMES)
        late = out["scenarios"]["stress_still_late"]
        test.assertEqual(late["main_thread_sample"]["error"], "no sampler in a test")  # no sample never loses the still
        test.assertNotIn("sample_failed", out)  # a sampler that gave nothing is "not read", not a failed side
        test.assertNotIn("sample_failed", out["summary"]["stress_still_late"])
        test.assertIsNone(late["sampler_cost"])  # no sample read: no estimate of its cost
        test.assertEqual(late["sampled_slice"], 4)
        test.assertNotIn("appended_error", out)
        test.assertNotIn("ramp2_error", out)
        test.assertEqual(arm.loads, [640, 150])
        test.assertTrue(late["slices"])
        test.assertIn("not applicable at this seed", out["scenarios"]["collapsed_flick"]["not_applicable"])
        test.assertEqual(out["summary"]["collapsed_flick"], {})
        test.assertNotIn(lane.FILMED, out["summary"])
        test.assertEqual(out["summary"]["stress_still_late"]["dropped_pct"], 14.29)
        test.assertEqual(written["scenarios"]["ramp2_wheel_fling"]["stall_owners"][0]["stalls"], 1)
        test.assertGreaterEqual(arm.named, 1)
        test.assertEqual(out["at_top_before_the_precheck"]["tries"], 1)
        # The pointer scenario's card: that row says it carried one; the pointer then goes over the pane (the list gets
        # its exit), and no later row carries a card or a pass of its window.
        pointer = out["scenarios"]["stress_wheel_fling_pointer"]
        test.assertTrue(pointer["hover_card"]["carried"])
        test.assertEqual(pointer["hover_card"]["window_passes"], {"passes": 40, "frames": 40})
        test.assertIn("a person does not pay", pointer["card_warning"])
        test.assertTrue(out["pointer_off"]["list_got_its_exit"])
        test.assertFalse(out["pointer_off"]["card_after"]["showing"])
        for name in names:
            if name != "stress_wheel_fling_pointer":
                test.assertIs(out["scenarios"][name]["hover_card"]["carried"], False, name)
                test.assertNotIn("card_warning", out["scenarios"][name], name)
        test.assertEqual((out["summary"]["stress_wheel_fling_pointer"]["hover_card"], out["summary"]["stress_flick"]["hover_card"]), (1, 0))
        # The cards are read outside the measured window: after the pointer scenario's frame probe has stopped.
        left = arm.calls.index(("debug.mouse", "leave"))
        test.assertLess(arm.calls.index(("debug.frames", "stop"), left), arm.calls.index(("debug.hover_cards", None), left))
        # The page shows the whole block, the owners and the slices of that run.
        body = report()
        body["arms"]["large"]["competitors"] = {"scroll_frames": out}
        made = summary.summarize([{"side": "head", "n": 1, "report": body}])
        text = summary.page(dict(made, launch={}))
        for word in ("Sidebar scroll frames", "stress_wheel_fling_late", "ramp2_still", "CEFTab.setContentVisible", "not applicable at this seed",
                     "per slice", "no sampler in a test", "carried a hover card", "The sampled slice is not comparable"):
            test.assertIn(word, text)
        # This app has no `debug.input_dispatch`: the short path, said by the lane, in every summary row and in every cell.
        test.assertEqual((out["input"]["path"], out["input"]["verb"]), ("short", False))
        test.assertIn("the precheck's thirty events", out["input"]["proved_by"])
        test.assertTrue(any(line.startswith("scroll_frames INPUT PATH short") for line in arm.said))
        for name in names:
            test.assertNotIn("input", out["scenarios"][name], name)  # nothing counts a short-path scroll's events
            if out["summary"].get(name):  # (the filmed scenario has no summary row, one that does not apply an empty one)
                test.assertEqual((out["summary"][name]["input_app"], "input_unknown" in out["summary"][name]), (0, False), name)
        test.assertEqual(made["runs"][0]["scroll_input"]["large"]["path"], "short")
        test.assertEqual({row.get("path") for row in made["runs"][0]["scroll"]["large"].values()}, {"short"})
        for word in ("short path", "How each run's path was proved", "this app has no debug.input_dispatch"):
            test.assertIn(word, text)
        test.assertNotIn("app path</small>", text)

    def test_on_the_app_s_own_event_path_every_scenario_s_events_are_counted_outside_its_window(self):
        lane, test = self.lane, self
        out, arm, written = self.dry("app")
        test.assertEqual((out["input"]["path"], out["input"]["events"], out["input"]["scrolls_dispatched"], out["input"]["interacting_after"]),
                         ("app", 30, 30, True))
        test.assertTrue(any(line.startswith("scroll_frames INPUT PATH app") for line in arm.said))
        test.assertNotIn("input_warnings", out)
        for name, row in out["scenarios"].items():
            test.assertNotIn("error", row, name)
            test.assertIs(row["input"]["all_dispatched"], True, name)
            test.assertNotIn("input_warning", row, name)
            if out["summary"].get(name):
                test.assertEqual((out["summary"][name]["input_app"], "input_unknown" in out["summary"][name]), (1, False), name)
        fling, burst, still = (out["scenarios"][name]["input"] for name in ("stress_wheel_fling", "stress_burst", "stress_still"))
        test.assertEqual(fling["events"], sum(len(gesture) for gesture in lane.fling_plan()))
        test.assertGreater(burst["events"], out["scenarios"]["stress_burst"]["events"])  # a burst call asks for many events: each is counted
        test.assertEqual(still, {"events": 0, "scrolls_dispatched": 0, "all_dispatched": True})
        # The count is read outside every frame window: no read between a probe's start and its stop.
        inside = False
        for method, action in arm.calls:
            inside = True if (method, action) == ("debug.frames", "start") else False if (method, action) == ("debug.frames", "stop") else inside
            test.assertFalse(inside and method == "debug.input_dispatch")
        test.assertGreater(arm.calls.count(("debug.input_dispatch", None)), 2 * len(out["scenarios"]))
        # A card carried on this path came back in spite of the wheel's dismissal: the row says so, in other words than the short path's.
        pointer = out["scenarios"]["stress_wheel_fling_pointer"]
        test.assertIn("this app sends the lane's wheel events by its own event path", pointer["card_warning"])
        test.assertNotIn("a person does not pay", pointer["card_warning"])
        # The spare pool's stalls sit in every row, placed against its scroll; the events' times do not stay in the report.
        pool = out["scenarios"]["stress_wheel_fling"]["spare_pool"]
        test.assertEqual((pool["stalls"], pool["ms"], pool["by_tag"]), (1, 80.0, {"NewTabSparePool.fit": {"stalls": 1, "ms": 80.0}}))
        test.assertEqual(pool["before_the_scroll"], {"stalls": 1, "ms": 80.0, "ms_into_the_scroll": 0.0})  # the stand-in's stall began at the clock's start
        test.assertIsNone(out["scenarios"]["stress_still"]["spare_pool"]["scroll_s"])  # no event: no scroll to place against
        test.assertEqual(out["summary"]["stress_wheel_fling"]["spare_during_scroll_stalls"], 0)
        test.assertNotIn("spare_during_scroll_stalls", out["summary"]["stress_still"])
        test.assertEqual(out["summary"]["stress_still"]["spare_stalls"], 1)
        for row in out["scenarios"].values():
            test.assertNotIn("event_sent_ns", row)
        test.assertEqual(len(written["load"]["tab_ns"]), out["load"]["tabs_opened"] + out["load"]["tabs_closed"])
        test.assertNotIn("tab_ns", out["load"])
        test.assertTrue(any(" spare pool: 1 stalls 80.0 ms" in line for line in arm.said))
        body = report()
        body["arms"]["large"]["competitors"] = {"scroll_frames": out}
        made = summary.summarize([{"side": "head", "n": 1, "report": body}])
        text = summary.page(dict(made, launch={}))
        for word in ("app path</small>", "30 of 30", "The New Tab spare pool's stalls placed against", "NewTabSparePool.fit 1 (80 ms)",
                     "</table><p>The app answers every call of the lane before the next is sent, so a scenario's first scroll event cannot land in a block"):
            test.assertIn(word, text)
        test.assertNotIn("short path</small>", text)

    def test_a_scenario_whose_events_did_not_all_reach_the_dispatch_is_not_on_a_proved_path(self):
        self.lose = (4, 5)  # the fourth frame window is the stressed fling's: five of its events are not counted
        try:
            out, arm, _ = self.dry("app")
        finally:
            del self.lose
        row = out["scenarios"]["stress_wheel_fling"]
        events = sum(len(gesture) for gesture in self.lane.fling_plan())
        self.assertEqual(row["input"], {"events": events, "scrolls_dispatched": events - 5, "all_dispatched": False})
        self.assertIn(f"{events} scroll events were asked for and {events - 5} reached", row["input_warning"])
        self.assertEqual(out["input_warnings"], ["stress_wheel_fling"])
        self.assertTrue(any("INPUT MISMATCH in 1 scenarios (stress_wheel_fling)" in line for line in arm.said))
        self.assertEqual((out["summary"]["stress_wheel_fling"].get("input_app"), out["summary"]["stress_wheel_fling"]["input_unknown"]), (None, 1))
        self.assertEqual(out["summary"]["idle_wheel_fling"]["input_app"], 1)  # the others stay proved
        body = report()
        body["arms"]["large"]["competitors"] = {"scroll_frames": out}
        made = summary.summarize([{"side": "head", "n": 1, "report": body}])
        self.assertEqual(made["runs"][0]["scroll"]["large"]["stress_wheel_fling"]["path"], "unknown")
        self.assertIn("path not proved", summary.page(dict(made, launch={})))

    def test_the_path_is_proved_by_the_dispatch_s_count_and_the_monitors_hold(self):
        lane = self.lane
        gone = lane.dispatch_state({"error": {"code": "method_not_found", "message": "Unknown method debug.input_dispatch", "data": {"method": "debug.input_dispatch"}}})
        self.assertEqual((gone["verb"], gone["error"]), (False, "Unknown method debug.input_dispatch"))
        self.assertIsNone(lane.dispatch_state({"error": "debug.input_dispatch: timed out"})["verb"])  # a read that failed is not an app without the verb
        self.assertIsNone(lane.dispatch_state({"result": None})["verb"])
        self.assertIsNone(lane.dispatch_state(None)["verb"])

        def told(scrolls, interacting=False):
            return lane.dispatch_state({"in_dispatch": False, "scroll_under_way": False, "input_under_way": False, "interacting": interacting, "person_intents": 0,
                                        "dispatched": {"scrolls": scrolls, "scrolls_layout_took": 2, "key_downs": 0, "clicks": 0, "others": 4}})

        self.assertEqual(told(7, True), {"verb": True, "scrolls": 7, "scrolls_layout_took": 2, "interacting": True})
        self.assertEqual((lane.input_proof(gone, gone, 30)["path"], lane.input_proof(told(1), gone, 30)["path"]), ("short", "short"))
        proof = lane.input_proof(told(10), told(40, True), 30)
        self.assertEqual((proof["path"], proof["scrolls_dispatched"], proof["events"], proof["interacting_after"]), ("app", 30, 30, True))
        # Counted by the context and not seen by a local monitor: what the old verb would give an app that has the count. Not proved.
        held_back = lane.input_proof(told(10), told(40, False), 30)
        self.assertEqual(held_back["path"], "unknown")
        self.assertIn("did not say a person was scrolling", held_back["why"])
        fewer = lane.input_proof(told(10), told(38, True), 30)
        self.assertEqual(fewer["path"], "unknown")
        self.assertIn("30 scroll events were sent and 28 reached", fewer["why"])
        self.assertEqual(lane.input_proof(told(10), lane.dispatch_state({"error": "timed out"}), 30)["path"], "unknown")
        # One scenario's own events.
        self.assertIsNone(lane.input_count(gone, gone, 100))
        self.assertEqual(lane.input_count(told(0), told(100), 100), {"events": 100, "scrolls_dispatched": 100, "all_dispatched": True})
        self.assertIs(lane.input_count(told(0), told(99), 100)["all_dispatched"], False)
        self.assertIsNone(lane.input_count(told(0), lane.dispatch_state({}), 100)["all_dispatched"])

    def test_every_scenario_says_which_path_its_scroll_took(self):
        lane = self.lane
        counted = lambda ok: {"frames": 10, "dropped_pct": 1.0, "input": {"events": 5, "scrolls_dispatched": 5 if ok else 4, "all_dispatched": ok}}  # noqa: E731
        rows = {"a": counted(True), "b": counted(False), "c": {"frames": None, "error": "not measured"}}
        flags = lambda path: {name: {key: value for key, value in row.items() if key.startswith("input_")} for name, row in lane.summary(rows, path).items()}  # noqa: E731
        self.assertEqual(flags("app"), {"a": {"input_app": 1}, "b": {"input_unknown": 1}, "c": {}})
        self.assertEqual(flags("short"), {"a": {"input_app": 0}, "b": {"input_app": 0}, "c": {}})
        self.assertEqual(flags("unknown"), {"a": {"input_unknown": 1}, "b": {"input_unknown": 1}, "c": {}})
        self.assertEqual(flags(None), {"a": {}, "b": {}, "c": {}})  # a caller that did not prove a path says nothing of one

    def test_a_scenario_s_calls_keep_when_each_came_back_and_how_many_events_they_asked_for(self):
        sent = self.lane.Sent()
        sent.append(2.0)
        sent.append(4.0)
        sent.more(11)  # a burst call that asked for twelve
        self.assertEqual((list(sent), len(sent), sent.events, len(sent.back_ns)), ([2.0, 4.0], 2, 13, 2))
        self.assertEqual([back - at for back, at in zip(sent.back_ns, sent.sent_ns())], [2_000_000, 4_000_000])

    def test_the_spare_pool_s_stalls_are_placed_against_the_scroll(self):
        lane, ms = self.lane, 1_000_000
        app = lambda name: f"{name} (in CmuxNextApp) (File.swift:1)"  # noqa: E731
        loop = "AppKit -[NSApplication run] + 1"
        sent = [(1000 + 16 * index) * ms for index in range(60)]  # the first event at 1,000 ms, the last at 1,944; its call back at 1,950
        stalls = [
            {"ms": 100.0, "owner": "NewTabSparePool.fit", "start_uptime_ns": 970 * ms, "frames": [app("PageOffscreenParking.fit()"), app("LinkTarget.tick()"), loop]},
            {"ms": 60.0, "owner": "none", "start_uptime_ns": 1503 * ms, "in_scroll": True,
             "frames": [app("CEFTab.setContentVisible(_:)"), app("NewTabSparePool.paneLayoutDidChange()"), loop]},
            {"ms": 409.0, "owner": "NewTabSparePool.warm", "start_uptime_ns": 1960 * ms, "frames": [app("NewTabSparePool.warmNow()"), loop]},
            {"ms": 75.0, "owner": "none", "start_uptime_ns": 1200 * ms, "frames": [app("SidebarListView.layout()"), loop]},  # nobody of the pool: not its stall
            {"ms": 55.0, "owner": "NewTabSparePool.fit", "start_uptime_ns": None, "frames": [app("PageOffscreenParking.fit()"), loop]},
        ]
        tabs = [["tab opened", 1400 * ms], ["tab closed", 900 * ms]]
        pool = lane.spare_pool(stalls, sent, 1950 * ms, tabs)
        self.assertEqual((pool["stalls"], pool["ms"], pool["scroll_s"], pool["not_placed"]), (4, 624.0, 0.95, 1))
        self.assertEqual(pool["before_the_scroll"], {"stalls": 1, "ms": 100.0, "ms_into_the_scroll": 70.0})  # 30 ms before the first event: 70 of its 100 ms left
        self.assertEqual(pool["during_the_scroll"], {"stalls": 1, "ms": 60.0, "soonest_after_an_event_ms": 7.0, "with_the_scroll_on_the_stack": 1})
        self.assertEqual(pool["after_the_scroll"], {"stalls": 1, "ms": 409.0})
        self.assertEqual(pool["by_tag"], {"NewTabSparePool.fit": {"stalls": 2, "ms": 155.0}, "none": {"stalls": 1, "ms": 60.0},
                                          "NewTabSparePool.warm": {"stalls": 1, "ms": 409.0}})
        self.assertEqual(list(pool["started_by"])[0], "NewTabSparePool.warmNow")
        each = {one["began"]: one for one in pool["each"]}
        self.assertEqual(set(each), {"before the scroll", "during the scroll", "after the scroll", "not placed: the journal gave this stall no start"})
        self.assertEqual((each["before the scroll"]["at_s"], each["before the scroll"]["after_the_loads_tab"]), (-0.03, {"what": "tab closed", "ms": 70.0}))
        self.assertEqual((each["during the scroll"]["ms_after_an_event"], each["during the scroll"]["after_the_loads_tab"], each["during the scroll"]["where"]),
                         (7.0, {"what": "tab opened", "ms": 103.0}, "CEFTab.setContentVisible"))
        # A window with no event (a still): the pool's stalls, and no scroll to place them against.
        still = lane.spare_pool(stalls)
        self.assertEqual((still["stalls"], still["scroll_s"], still["before_the_scroll"]["stalls"], still["during_the_scroll"]["stalls"],
                          still["after_the_scroll"]["stalls"], still["not_placed"]), (4, None, 0, 0, 0, 0))
        self.assertTrue(all("began" not in one for one in still["each"]))
        self.assertEqual(lane.spare_pool([])["stalls"], 0)
        flat = lane.summary({"stress_wheel_fling": {"frames": 10, "dropped_pct": 1.0, "spare_pool": pool}, "stress_still": {"frames": 10, "dropped_pct": 1.0, "spare_pool": still}})
        self.assertEqual({key: value for key, value in flat["stress_wheel_fling"].items() if key.startswith("spare_")},
                         {"spare_stalls": 4, "spare_ms": 624.0, "spare_during_scroll_stalls": 1, "spare_during_scroll_ms": 60.0, "spare_before_scroll_ms_into_it": 70.0})
        self.assertEqual({key: value for key, value in flat["stress_still"].items() if key.startswith("spare_")}, {"spare_stalls": 4, "spare_ms": 624.0})

    def test_the_relaunched_app_s_path_is_proved_by_the_events_that_take_the_list_back(self):
        lane = self.lane

        class Arm:
            def __init__(self, verb):
                self.verb, self.dispatched, self.calls = verb, 0, []

            def call(self, method, params=None, timeout=120):
                self.calls.append(method)
                if method == "debug.mouse":
                    self.dispatched += 1
                    return {"delivered_to": "WorkspaceRowView"}
                if method == "debug.input_dispatch":
                    return ({"dispatched": {"scrolls": self.dispatched}, "interacting": True} if self.verb
                            else {"error": {"code": "method_not_found", "message": "Unknown method debug.input_dispatch"}})
                return {}

        real = lane.time.sleep
        lane.time.sleep = lambda seconds: None
        try:
            app, old, plain = Arm(True), Arm(False), Arm(True)
            proof = lane.to_top(app, prove=True)
            self.assertEqual((proof["path"], proof["events"], proof["scrolls_dispatched"]), ("app", 3, 3))
            self.assertEqual(lane.to_top(old, prove=True)["path"], "short")
            self.assertIsNone(lane.to_top(plain))  # every other return to the top reads nothing
            self.assertEqual(plain.calls, ["debug.mouse"] * 3)
        finally:
            lane.time.sleep = real


if __name__ == "__main__":
    unittest.main()
