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
        self.assertEqual(out["repro"], {"runs": 3, "reproduced": 3, "not_measured": 0, "left_out_contaminated": 0})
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


def record(contaminated=False, builds=0, loads=0, before=3.1, after=3.4, voided=0, **more):
    """What the runner writes about the Mac around one side (`run_here` in its report, and side.json)."""
    why = None
    if contaminated:
        why = f"somebody's build ran while it was timed ({builds} lines in 40 looks: xcodebuild)" if builds else "launchd_sim was busy in 9 looks in a row"
    return dict({"side": "head", "host": "mini", "contaminated": contaminated, "contaminated_why": why, "build_lines_during": builds,
                 "load_lines_during": loads, "looks": 40, "load_before": [before, 3.0, 2.9], "load_after": [after, 3.2, 3.0], "try": voided + 1,
                 "voided_tries": [{"try": n + 1, "builds_during": ["xcodebuild"]} for n in range(voided)], "builds_during": ["xcodebuild"] if builds else [],
                 "uptime_before": f"10:00  up 3 days, 2 users, load averages: {before} 3.00 2.90"}, **more)


def beside(run_here, **more):
    """A report of a side with the runner's record of the Mac in it."""
    return dict(report(**more), run_here=run_here)


class Contaminated(unittest.TestCase):
    """A side timed beside somebody else's work: its times are out, its counts of work stay, and the page says so."""

    TIME, STALLS, ROWS, RUNS = ("large.new_chat_tab.call_ms_p95", "large.burst_keys.over_100ms", "large.new_chat_tab.counts.rows_made",
                                "large.new_chat_tab.main_task_runs")

    def runs(self, dirty=(("head", 3),), head_call=(200.0, 204.0, 900.0), asked=3):
        out = []
        for n in range(1, asked + 1):
            out.append({"side": "base", "n": n, "report": beside(record(("base", n) in dirty, builds=25 if ("base", n) in dirty else 0), call=200.0 + n)})
            out.append({"side": "head", "n": n, "report": beside(record(("head", n) in dirty, builds=177 if ("head", n) in dirty else 0, voided=2 if ("head", n) in dirty else 0),
                                                              rows_made=3.0, call=head_call[n - 1], verdict="pass", reproduced=False)})
        return out

    def test_which_metrics_hold_beside_somebody_elses_work(self):
        for metric in (self.ROWS, self.RUNS, "large.split.refusals", "small.sidebar.diff_total", "large.sidebar_relaunch.diff_total",
                       "large.chat_tab_load.watched.AgentPaneLinkPlaces"):
            self.assertTrue(summary.holds_under_load(metric), metric)
        # A stall and a missed frame are counts of what the clock did.
        for metric in (self.TIME, self.STALLS, "large.churn.stalls", "large.scroll.frames_missed", "large.relaunch.first_window_frame_ms",
                       "large.chat_tab_load.stalled_ms_per_tab.median"):
            self.assertFalse(summary.holds_under_load(metric), metric)

    def test_a_contaminated_side_gives_its_counts_and_none_of_its_times(self):
        out = summary.summarize(self.runs())
        time, rows = out["metrics"][self.TIME], out["metrics"][self.ROWS]
        self.assertEqual((time["head"]["n"], time["head"]["max"], time["head"]["left_out_contaminated"]), (2, 204.0, 1))  # the 900 is not in the range
        self.assertEqual((time["base"]["n"], "left_out_contaminated" in time["base"]), (3, False))
        self.assertEqual((rows["head"]["n"], "left_out_contaminated" in rows["head"]), (3, False))                      # the count of all three
        self.assertEqual(out["metrics"][self.STALLS]["head"]["n"], 2)
        self.assertEqual(out["metrics"][self.RUNS]["head"]["n"], 3)
        self.assertNotIn(self.TIME, out["changed"])       # two quiet 200s against base's 201 to 203: no change
        self.assertNotIn(self.TIME, out["noise"]["unstable"])
        dirty = summary.summarize(self.runs(dirty=()))
        self.assertEqual(dirty["metrics"][self.TIME]["head"]["max"], 900.0)  # the same run, believed: the time looks unstable
        self.assertIn(self.TIME, dirty["noise"]["unstable"])

    def test_the_sides_say_how_many_were_quiet_of_how_many_asked(self):
        out = summary.summarize(self.runs(dirty=(("head", 3), ("base", 1), ("base", 2))))
        self.assertEqual(out["sides"]["head"], {"asked": 3, "quiet": 2, "contaminated": [3], "no_report": [], "not_recorded": []})
        self.assertEqual((out["sides"]["base"]["quiet"], out["sides"]["base"]["contaminated"]), (1, [1, 2]))
        words = summary.quiet_words(out["sides"])
        self.assertIn("head: 2 quiet of 3 asked (contaminated: run 3)", words)
        self.assertIn("left out of every median, range, noise judgment and verdict", words)
        self.assertNotIn("contaminated", summary.quiet_words(summary.summarize(self.runs(dirty=()))["sides"]))
        row = next(r for r in out["runs"] if (r["side"], r["n"]) == ("head", 3))
        self.assertEqual((row["contaminated"], row["contamination"]["build_lines"], row["contamination"]["voided_tries"], row["contamination"]["load_before"][0]),
                         (True, 177, 2, 3.1))

    def test_the_repro_does_not_count_a_stall_seen_beside_a_build(self):
        out = summary.summarize(self.runs(dirty=(("base", 2),)))
        self.assertEqual(out["repro"], {"runs": 2, "reproduced": 2, "not_measured": 0, "left_out_contaminated": 1})

    def test_a_line_read_off_a_clock_is_void_on_a_contaminated_side(self):
        runs = self.runs()
        for run in runs:
            run["report"]["perfect"].append({"name": "zero stalls over 100 ms during bursts", "pass": False, "detail": "8"})
        out = summary.summarize(runs)
        lines = lambda side, n: {p["name"]: p.get("void") for p in next(r for r in out["runs"] if (r["side"], r["n"]) == (side, n))["perfect"]}  # noqa: E731
        self.assertEqual(lines("head", 3), {"no agent died": False, "state correct after bursts": False, "zero stalls over 100 ms during bursts": True})
        self.assertEqual(lines("head", 1)["zero stalls over 100 ms during bursts"], None)

    def test_a_verdict_with_fewer_quiet_sides_than_asked_is_neither_pass_nor_fail(self):
        def check(runs, target="large.new_chat_tab.counts.rows_made", crash=()):
            out = summary.summarize(runs)
            out["launch"] = {"launch_ok": not crash, "crash_reports": list(crash)}
            return summary.verify(out, None, target, "1")
        quiet = check(self.runs(dirty=()))
        self.assertEqual((quiet["verdict"], quiet["quiet_sides"]["head"], "verdict_without_the_rule" in quiet), ("pass", {"quiet": 3, "asked": 3}, False))
        short = check(self.runs())
        self.assertEqual((short["verdict"], short["verdict_without_the_rule"], short["quiet_sides"]["head"]),
                         (summary.NOT_ENOUGH, "pass", {"quiet": 2, "asked": 3}))
        self.assertIn("head: 2 quiet of 3 asked, run 3 timed beside somebody else's work", short["reasons"][0])
        failing = check(self.runs(), target="large.new_chat_tab.call_ms_p95")  # a target that did not move: still no fail
        self.assertEqual((failing["verdict"], failing["verdict_without_the_rule"]), (summary.NOT_ENOUGH, "fail"))
        self.assertIn("seen on what was measured, no verdict: the target row", " ".join(failing["reasons"]))
        crashed = check(self.runs(), crash=("cmux-2026-12-07-150200.ips",))             # a crash report is nobody else's doing
        self.assertEqual(crashed["verdict"], "fail")
        self.assertIn("not enough quiet sides for the times (head: 2 quiet of 3 asked", " ".join(crashed["reasons"]))
        one = check(self.runs(dirty=(("head", 1),), asked=1, head_call=(200.0,)))        # --verify's one run a side
        self.assertEqual((one["verdict"], one["quiet_sides"]["head"]), (summary.NOT_ENOUGH, {"quiet": 0, "asked": 1}))

    def test_a_side_with_no_report_is_not_a_quiet_side(self):
        runs = self.runs(dirty=())
        runs[-1]["report"] = {}
        out = summary.summarize(runs)
        self.assertEqual(out["sides"]["head"], {"asked": 3, "quiet": 2, "contaminated": [], "no_report": [3], "not_recorded": []})
        out["launch"] = {"launch_ok": True, "crash_reports": []}
        check = summary.verify(out, None, None, "1")
        self.assertEqual(check["verdict"], summary.NOT_ENOUGH)
        self.assertIn("run 3 left no report", check["reasons"][0])

    def test_a_record_from_the_older_runner_is_contaminated_by_two_build_lines(self):
        old = {"host": "mini", "uptime_before": "10:00  up 3 days, 2 users, load averages: 75.20 60.10 40.00",
               "uptime_after": "10:20  up 3 days, 2 users, load averages: 9,50 20,10 30,00", "builds_during": ["rustc", "swift-frontend"], "build_samples_during": 278}
        state = summary.contamination(old)
        self.assertEqual((state["contaminated"], state["build_lines"], state["load_before"], state["load_after"]), (True, 278, [75.2, 60.1, 40.0], [9.5, 20.1, 30.0]))
        self.assertIn("278 build lines while it was timed (rustc, swift-frontend)", state["why"])
        self.assertIs(summary.contamination(dict(old, build_samples_during=0, builds_during=[]))["contaminated"], False)
        self.assertIs(summary.contamination(dict(old, build_samples_during=1, builds_during=["ld"]))["contaminated"], False)  # one tool, one look
        none = summary.contamination(None)
        self.assertEqual((none["contaminated"], none["voided_tries"]), (None, 0))
        self.assertIsNone(summary.load_average("no such line"))
        out = summary.summarize([{"side": "head", "n": 1, "report": report()}])   # no record at all: counted, and named
        self.assertEqual(out["sides"]["head"], {"asked": 1, "quiet": 1, "contaminated": [], "no_report": [], "not_recorded": [1]})

    def test_the_page_and_the_printed_lines_name_the_contaminated_side(self):
        import contextlib, io
        with tempfile.TemporaryDirectory() as folder:
            for run in self.runs():
                os.makedirs(os.path.join(folder, f"{run['side']}-{run['n']}"))
                with open(os.path.join(folder, f"{run['side']}-{run['n']}", "report.json"), "w") as handle:
                    json.dump(run["report"], handle)
            # A side whose suite left no report still has the runner's record beside it.
            os.makedirs(os.path.join(folder, "head-4"))
            with open(os.path.join(folder, "head-4", "side.json"), "w") as handle:
                json.dump(record(True, loads=31), handle)
            os.makedirs(os.path.join(folder, "void", "head-3.try1"))  # a stopped try is no run
            said = io.StringIO()
            with contextlib.redirect_stdout(said):
                self.assertEqual(summary.main(["--run", folder, "--base", "a" * 40, "--head", "b" * 40, "--host", "mini", "--verify", "7"]), 0)
            with open(os.path.join(folder, "summary.html")) as handle:
                text = handle.read()
            with open(os.path.join(folder, "summary.json")) as handle:
                data = json.load(handle)
        self.assertIn("head: 2 quiet of 4 asked (contaminated: run 3, 4)", said.getvalue())
        self.assertIn("head 3: CONTAMINATED (build lines 177, other load lines 0, load average 3.1 then 3.4", said.getvalue())
        self.assertIn("base 1: quiet (build lines 0", said.getvalue())
        self.assertIn("<b>Quiet sides.</b>", text)
        self.assertIn("CONTAMINATED</b><br>build lines 177", text)
        self.assertIn("try 3: 2 earlier tries were stopped", text)
        self.assertIn("NOT ENOUGH QUIET SIDES", text)
        self.assertEqual(len(data["runs"]), 7)
        self.assertEqual((data["verify"]["verdict"], data["sides"]["head"]["contaminated"]), (summary.NOT_ENOUGH, [3, 4]))
        self.assertEqual(next(r for r in data["runs"] if (r["side"], r["n"]) == ("head", 4))["contamination"]["load_lines"], 31)


def seeded(workspaces, failed=0, **kwargs):
    """A report whose large arm was timed on `workspaces` workspaces, `failed` seed steps having failed."""
    out = report(**kwargs)
    out["arms"]["large"]["workspaces_wanted"] = 1500
    out["arms"]["large"]["seed"] = {"workspaces": workspaces, "mock": {"ok": True, "chats": 200, "failed": failed,
                                                                         "firstFailure": "workspace group Stress Hotel add: selector.ambiguous" if failed else None}}
    return out


class SameState(unittest.TestCase):
    """Sides that were not timed on the same session are never compared (cmux15 run 28210: 1,501 to 1,509 workspaces)."""

    def pair(self, base=(1501,), head=(1501,), **head_kwargs):
        runs = [{"side": "base", "n": n, "report": seeded(count, failed=count - 1501)} for n, count in enumerate(base, 1)]
        runs += [{"side": "head", "n": n, "report": seeded(count, failed=count - 1501, rows_made=3.0, verdict="pass", reproduced=False, **head_kwargs)}
                 for n, count in enumerate(head, 1)]
        out = summary.summarize(runs)
        out["launch"] = {"launch_ok": True, "crash_reports": []}
        return out

    def test_a_side_says_what_it_was_timed_on(self):
        state = summary.seed_state(seeded(1516, failed=15))
        self.assertEqual((state["large"]["workspaces"], state["large"]["wanted"], state["large"]["seed_failed"]), (1516, 1500, 15))
        self.assertIn("selector.ambiguous", state["large"]["first_failure"])
        self.assertEqual(summary.state_words(state), "large 1516 of 1500 workspaces (15 seed steps failed)")
        self.assertEqual(summary.seed_state(report()), {})  # a report from before the seed was recorded
        self.assertEqual(summary.state_words({}), "not recorded")

    def test_sides_of_one_size_are_compared_as_before(self):
        out = self.pair()
        self.assertIs(out["state"]["same"], True)
        self.assertIn("large.new_chat_tab.counts.rows_made", out["changed"])
        check = summary.verify(out, None, "large.new_chat_tab.counts.rows_made", "7")
        self.assertEqual((check["verdict"], check["same_state"]), ("pass", True))

    def test_sides_of_different_sizes_are_void_and_nothing_is_called_changed(self):
        out = self.pair(base=(1508,), head=(1501,))
        self.assertIs(out["state"]["same"], False)
        self.assertEqual(out["state"]["why"], "large: base 1 1508, head 1 1501 workspaces")
        self.assertEqual(out["state"]["arms"]["large"]["seed_failed"], {"base 1": 7})
        self.assertEqual(out["changed"], [])
        self.assertIn("large.new_chat_tab.counts.rows_made", out["changed_were_the_sides_the_same"])
        check = summary.verify(out, None, "large.new_chat_tab.counts.rows_made", "7")
        self.assertEqual((check["verdict"], check["verdict_without_the_rule"]), (summary.NOT_SAME_STATE, "pass"))
        self.assertEqual(check["reasons"][0], "large: base 1 1508, head 1 1501 workspaces")

    def test_one_odd_run_among_three_voids_the_run(self):
        out = self.pair(base=(1501, 1501, 1509), head=(1501, 1501, 1501))
        self.assertIs(out["state"]["same"], False)
        self.assertIn("base 3 1509", out["state"]["why"])

    def test_a_crash_report_still_fails(self):
        out = self.pair(base=(1508,), head=(1501,))
        out["launch"] = {"launch_ok": False, "crash_reports": ["cmux-2026.ips"]}
        check = summary.verify(out, None, None, "7")
        self.assertEqual(check["verdict"], "fail")
        self.assertTrue(any(summary.NOT_SAME_STATE in reason for reason in check["reasons"]))

    def test_reports_with_no_seed_recorded_say_nothing(self):
        out = summary.summarize([{"side": "base", "n": 1, "report": report()}, {"side": "head", "n": 1, "report": report(rows_made=3.0)}])
        self.assertIsNone(out["state"]["same"])
        self.assertIn("large.new_chat_tab.counts.rows_made", out["changed"])

    def test_the_page_and_the_printed_lines_say_it(self):
        import contextlib, io
        with tempfile.TemporaryDirectory() as folder:
            for side, count in (("base", 1508), ("head", 1501)):
                os.makedirs(os.path.join(folder, f"{side}-1"))
                with open(os.path.join(folder, f"{side}-1", "report.json"), "w") as handle:
                    json.dump(seeded(count, failed=count - 1501), handle)
            said = io.StringIO()
            with contextlib.redirect_stdout(said):
                self.assertEqual(summary.main(["--run", folder, "--verify", "7"]), 0)
            with open(os.path.join(folder, "summary.html")) as handle:
                text = handle.read()
        self.assertIn("VOID: the sides were not timed on the same session (large: base 1 1508, head 1 1501 workspaces): nothing is compared", said.getvalue())
        self.assertIn("base 1: session: large 1508 of 1500 workspaces (7 seed steps failed)", said.getvalue())
        self.assertIn("large-session-verify: VOID: THE SIDES ARE NOT THE SAME SESSION", said.getvalue())
        self.assertIn("VOID: the sides were not timed on the same session.", text)
        self.assertIn("large 1501 of 1500 workspaces", text)


def switched(env, in_app=True, pair="switch", app="/apps/cmux DEV t.app", launches=("fresh", "relaunch"), **kwargs):
    """One side of a switch pair as the runner and the suite leave it: the record's `env` and `pair`, and what the
    running app's environment said at each launch (in_app: True as asked, False another value, None not read)."""
    out = seeded(1501, **kwargs)
    seen = {"asked": dict(env), "in_process": None if in_app is None else {k: (v if in_app else "0" if v != "0" else "1") for k, v in env.items()},
            "ok": in_app, "wrong": [] if in_app is not False else [f"{k}: asked {v!r}, the app was started with another value" for k, v in env.items()]}
    out["app_env"] = dict(env)
    if env and launches:
        out["arms"]["large"]["app_env"] = {name: seen for name in launches}
    out["run_here"] = record(env=dict(env), pair=pair, app=app)
    return out


class SwitchPair(unittest.TestCase):
    """One app, two sides that differ only in the environment the app is started with: the cleanest pair there is."""

    OFF, ON = {"CMUX_NEXT_SIDEBAR_ROW_CHIP_MEMO": "0"}, {"CMUX_NEXT_SIDEBAR_ROW_CHIP_MEMO": "1"}

    def pair(self, base, head, runs=1):
        rows = [{"side": "base", "n": n, "report": base} for n in range(1, runs + 1)]
        rows += [{"side": "head", "n": n, "report": head} for n in range(1, runs + 1)]
        out = summary.summarize(rows)
        out["launch"] = {"launch_ok": True, "crash_reports": []}
        return out

    def test_a_switch_pair_is_named_by_its_switches(self):
        out = self.pair(switched(self.OFF), switched(self.ON, rows_made=3.0, verdict="pass", reproduced=False))
        pair = out["pair"]
        self.assertEqual((pair["kind"], pair["as_labelled"], pair["one_sided"]), ("switch", True, []))
        self.assertEqual(pair["differs"], {"CMUX_NEXT_SIDEBAR_ROW_CHIP_MEMO": {"base": "0", "head": "1"}})
        self.assertEqual(summary.pair_words(pair), "one app, base CMUX_NEXT_SIDEBAR_ROW_CHIP_MEMO=0 | head CMUX_NEXT_SIDEBAR_ROW_CHIP_MEMO=1; "
                         "the sides differ in CMUX_NEXT_SIDEBAR_ROW_CHIP_MEMO; read back from the running app on every launch")
        self.assertIn("large.new_chat_tab.counts.rows_made", out["changed"])  # compared like any pair
        page = summary.page(out)
        self.assertIn("<b>Switch pair.</b> The same app on both sides", page)
        self.assertIn("<td>CMUX_NEXT_SIDEBAR_ROW_CHIP_MEMO</td><td>0</td><td>1</td>", page)

    def test_a_side_whose_app_had_another_value_voids_the_pair(self):
        out = self.pair(switched(self.OFF), switched(self.ON, in_app=False, rows_made=3.0, verdict="pass", reproduced=False))
        self.assertIs(out["pair"]["as_labelled"], False)
        self.assertIn("head 1: CMUX_NEXT_SIDEBAR_ROW_CHIP_MEMO: asked '1', the app was started with another value", out["pair"]["why"])
        self.assertEqual(out["changed"], [])
        self.assertIn("large.new_chat_tab.counts.rows_made", out["changed_were_the_sides_as_labelled"])
        check = summary.verify(out, None, "large.new_chat_tab.counts.rows_made", None)
        self.assertEqual(check["verdict"], summary.NOT_AS_LABELLED)
        self.assertIn("VOID: a side did not run with the switches it is labelled with", summary.page(out))

    def test_a_suite_that_never_set_the_switches_voids_the_pair(self):
        # A suite from before --app-env takes the argument and does nothing: no launch is written down.
        out = self.pair(switched(self.OFF, launches=()), switched(self.ON, launches=()))
        self.assertIs(out["pair"]["as_labelled"], False)
        self.assertIn("the suite wrote down no launch with these switches", out["pair"]["why"])

    def test_an_environment_the_system_did_not_give_is_said_and_voids_nothing(self):
        out = self.pair(switched(self.OFF, in_app=None), switched(self.ON, in_app=None, rows_made=3.0, verdict="pass", reproduced=False))
        self.assertIsNone(out["pair"]["as_labelled"])
        self.assertIn("not read back from the running app", summary.pair_words(out["pair"]))
        self.assertTrue(out["changed"])

    def test_a_name_one_side_leaves_out_is_the_builds_default_and_is_said(self):
        out = self.pair(switched({}), switched(self.ON))
        pair = out["pair"]
        self.assertEqual((pair["kind"], pair["one_sided"]), ("switch", ["CMUX_NEXT_SIDEBAR_ROW_CHIP_MEMO"]))
        self.assertEqual(pair["differs"], {"CMUX_NEXT_SIDEBAR_ROW_CHIP_MEMO": {"base": None, "head": "1"}})
        self.assertIn("set on one side only (the other ran with the build's default): CMUX_NEXT_SIDEBAR_ROW_CHIP_MEMO", summary.pair_words(pair))
        self.assertIn("<td>CMUX_NEXT_SIDEBAR_ROW_CHIP_MEMO</td><td>not set (the build&#x27;s default)</td><td>1</td>", summary.page(out))

    def test_runs_of_one_side_with_different_switches_are_no_side(self):
        rows = [{"side": "base", "n": 1, "report": switched(self.OFF)}, {"side": "base", "n": 2, "report": switched(self.ON)},
                {"side": "head", "n": 1, "report": switched(self.ON)}, {"side": "head", "n": 2, "report": switched(self.ON)}]
        out = summary.summarize(rows)
        self.assertIs(out["pair"]["as_labelled"], False)
        self.assertIn("the base runs were not all started with the same switches", out["pair"]["why"])

    def test_two_commits_with_switches_are_not_a_switch_pair(self):
        out = self.pair(switched(self.OFF, pair="commits"), switched(self.ON, pair="commits"))
        self.assertEqual(out["pair"]["kind"], "commits")
        self.assertIn("not a switch pair: the sides are two commits or two apps", summary.page(out))

    def test_a_pair_with_no_switch_and_one_side_alone_say_so(self):
        plain = self.pair(seeded(1501), seeded(1501))
        self.assertEqual((plain["pair"]["kind"], plain["pair"]["differs"], plain["pair"]["as_labelled"]), ("commits", {}, None))
        self.assertNotIn("Switch pair", summary.page(plain))
        alone = summary.summarize([{"side": "head", "n": 1, "report": seeded(1501)}])
        self.assertEqual(alone["pair"]["kind"], "alone")


if __name__ == "__main__":
    unittest.main()
