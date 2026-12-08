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


if __name__ == "__main__":
    unittest.main()
