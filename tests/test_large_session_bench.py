#!/usr/bin/env python3
"""large-session-bench.py: the verdict and the pure reductions (no app, no fleet).

The check compares a small and a large session of one build. These are its rules: a count that grows with the session
fails, a count that stays passes, a run whose load was not there (dead mock agents, a missed probe, too few workspaces)
is blind and never a pass, and nothing but --gate makes the exit code non-zero.
"""

from __future__ import annotations

import importlib.util, json, os, sys, tempfile, unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "scripts", "cmux-next"))
spec = importlib.util.spec_from_file_location("large_session_bench", os.path.join(ROOT, "scripts/cmux-next/large-session-bench.py"))
bench = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bench)


def arm(rows_made=1.0, tasks=3.0, workspaces=30, wanted=30, seen_ms=400, died=(), seen_max=8, chats=4):
    return {"probe": {"seen_ms": seen_ms}, "workspaces_wanted": wanted, "seed": {"workspaces": workspaces},
            "agents": {"wanted": 4, "chats": chats, "seen_max": seen_max, "died": list(died)},
            "actions": {"new_tab": {"counts": {"rows_made": rows_made}, "main_task_runs": tasks, "call_ms_p95": 20.0}}}


class Verdict(unittest.TestCase):
    def test_a_count_that_grows_with_the_session_fails(self):
        report = {"arms": {"small": arm(), "large": arm(rows_made=1400, workspaces=1500, wanted=1500)}}
        name, code, reasons = bench.verdict(report)
        self.assertEqual((name, code), ("fail", 1))
        self.assertIn("new_tab: rows_made 1400", reasons[0])

    def test_a_count_that_stays_passes(self):
        report = {"arms": {"small": arm(), "large": arm(rows_made=2, tasks=5, workspaces=1500, wanted=1500)}}
        self.assertEqual(bench.verdict(report)[:2], ("pass", 0))
        self.assertTrue(all(row["ok"] for row in report["count_rows"]))

    def test_the_bound_is_twice_the_small_arm_plus_sixteen(self):
        rows = bench.count_rows({"new_tab": {"counts": {"rows_made": 10}}}, {"new_tab": {"counts": {"rows_made": 36}}})
        self.assertEqual((rows[0]["allowed"], rows[0]["ok"]), (36.0, True))
        rows = bench.count_rows({"new_tab": {"counts": {"rows_made": 10}}}, {"new_tab": {"counts": {"rows_made": 37}}})
        self.assertFalse(rows[0]["ok"])

    def test_no_finished_turn_is_blind_never_a_pass(self):
        large = arm(workspaces=1500, wanted=1500, died=range(60), seen_max=100)
        large["churn"] = {"turns": {"turns": 0, "failed": 12}}
        name, code, reasons = bench.verdict({"arms": {"small": arm(), "large": large}})
        self.assertEqual((name, code), ("blind", 2))
        self.assertIn("no mock chat finished a turn", reasons[0])
        large["churn"] = {"turns": {"turns": 40, "failed": 0}}
        self.assertNotEqual(bench.verdict({"arms": {"small": arm(), "large": large}})[0], "blind")

    def test_no_mock_chats_is_blind(self):
        name, _, reasons = bench.verdict({"arms": {"small": arm(), "large": arm(chats=0)}})
        self.assertEqual(name, "blind")
        self.assertIn("only 0 of 4 mock Codex chats were made", reasons[0])

    def test_a_missed_probe_or_a_short_seed_is_blind(self):
        self.assertEqual(bench.verdict({"arms": {"small": arm(seen_ms=10), "large": arm()}})[0], "blind")
        self.assertEqual(bench.verdict({"arms": {"small": arm(), "large": arm(workspaces=200, wanted=1500)}})[0], "blind")
        self.assertEqual(bench.verdict({"arms": {"small": arm()}})[0], "blind")

    def test_an_action_that_errored_in_one_arm_is_not_compared(self):
        small, large = arm(), arm(rows_made=1400, workspaces=1500, wanted=1500)
        large["actions"]["new_tab"]["error"] = "refused"
        self.assertEqual(bench.verdict({"arms": {"small": small, "large": large}})[0], "blind")

    def test_skipped_and_crashed(self):
        self.assertEqual(bench.verdict({"skipped": "no GUI session"})[:2], ("skipped", 0))
        self.assertEqual(bench.verdict({"crashed": "app crashed at launch"})[:2], ("crashed", 1))


class Reductions(unittest.TestCase):
    def test_per_action_divides_by_the_rounds_and_keeps_counts_only(self):
        counts = bench.per_action({"rows_made": 10, "main_ns": 5_000_000, "rows_made@a.swift:3": 10, "ffi_calls": True}, 5)
        self.assertEqual(counts, {"rows_made": 2.0})

    def test_main_task_runs_by_owner(self):
        record = {"spans": [{"name": "stall.main_task", "detail": "owner=A.swift:130", "count": 7},
                            {"name": "stall.main_task", "detail": "owner=B.swift:30", "count": 2},
                            {"name": "action.commit", "count": 99}]}
        self.assertEqual(bench.main_task_runs(record), {"total": 9, "owners": {"A.swift:130": 7, "B.swift:30": 2}})

    def test_died_names_the_pids_that_are_gone(self):
        self.assertEqual(bench.died({1: {}, 2: {}, 3: {}}, {2: {}, 9: {}}), [1, 3])

    def test_ratios_are_large_over_small(self):
        small = {"relaunch": {"first_window_frame_ms": 2400}, "actions": {"new_tab": {"call_ms_p95": 20}}}
        large = {"relaunch": {"first_window_frame_ms": 4400}, "actions": {"new_tab": {"call_ms_p95": 50}}}
        out = bench.ratios(small, large)
        self.assertEqual(out["launch_first_window_frame_ms"]["ratio"], 1.83)
        self.assertEqual(out["new_tab.call_ms_p95"]["ratio"], 2.5)
        self.assertIsNone(out["idle_app_cpu_pct"]["ratio"])


class ExitCode(unittest.TestCase):
    def run_main(self, report, *flags):
        with tempfile.TemporaryDirectory() as out:
            original = bench.run
            bench.run = lambda opts: report
            try:
                code = bench.main(["--app", "x", "--out", out, "--json", os.path.join(out, "r.json"), *flags])
            finally:
                bench.run = original
            with open(os.path.join(out, "r.json")) as handle:
                return code, json.load(handle)

    def test_a_fail_exits_zero_unless_gated(self):
        failing = lambda: {"arms": {"small": arm(), "large": arm(rows_made=1400, workspaces=1500, wanted=1500)}}  # noqa: E731
        code, written = self.run_main(failing())
        self.assertEqual((code, written["verdict"]), (0, "fail"))
        self.assertEqual(self.run_main(failing(), "--gate")[0], 1)

    def test_dead_agents_are_a_warning_in_the_report(self):
        large = arm(workspaces=1500, wanted=1500, died=[11, 12], seen_max=100)
        code, written = self.run_main({"arms": {"small": arm(), "large": large}})
        self.assertEqual(written["warnings"], ["large: 2 mock agent processes died mid-run"])


if __name__ == "__main__":
    unittest.main()
