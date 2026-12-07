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


if __name__ == "__main__":
    unittest.main()
