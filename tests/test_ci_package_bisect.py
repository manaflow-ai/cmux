"""Package bisect: log parsing, per-test verdicts, midpoints, and the CI overlay."""

import importlib.util
import pathlib
import subprocess
import sys
import unittest
from unittest import mock

ROOT = pathlib.Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/package_bisect.py"
SPEC = importlib.util.spec_from_file_location("package_bisect", SCRIPT)
MODULE = importlib.util.module_from_spec(SPEC)
assert SPEC.loader is not None
sys.modules[SPEC.name] = MODULE  # dataclasses resolve annotations through it
SPEC.loader.exec_module(MODULE)

FAILING_LOG = """\
2026-09-25T08:44:02.1Z ✘ Test secondaryAggregationExcludesX() recorded an issue at A.swift:1:1: Expectation failed
2026-09-25T08:44:02.2Z ✘ Test secondaryAggregationExcludesX() failed after 0.001 seconds with 1 issue.
2026-09-25T08:44:02.3Z ✘ Test nextScope(signOutHook:) with 2 test cases failed after 6.808 seconds with 4 issues.
2026-09-25T08:44:02.4Z ✘ Test "chip keeps its anchor" failed after 4.377 seconds with 1 issue.
2026-09-25T08:44:02.5Z Test Case '-[CmuxMobileShellTests.LegacyTests testOld]' failed (0.1 seconds).
2026-09-25T08:44:02.55Z ✔ Test healthyTest() passed after 0.002 seconds.
2026-09-25T08:44:02.56Z ✔ Test nextScope(signOutHook:) passed after 0.1 seconds.
2026-09-25T08:44:02.6Z ✘ Suite MobileShellTests failed after 0.012 seconds with 2 issues.
2026-09-25T08:46:15.9Z ✘ Test run with 1317 tests in 115 suites failed after 133.660 seconds with 35 issues.
"""


def state(results, history=None, universe=frozenset({"t"})):
    """results: list of failing-test sets (None = still pending), oldest first.

    Every other test in `universe` passed at that probe.
    """
    history = history or [f"{n:040x}" for n in range(1, 21)]
    shas = history[:: max(1, len(history) // len(results))][: len(results)]
    probes = {}
    for sha, failures in zip(shas, results):
        probe = MODULE.Probe(sha=sha, branch=f"b/{sha[:4]}")
        if failures is not None:
            probe.status = "done"
            probe.failures = sorted(failures)
            probe.passes = sorted(universe - failures)
            probe.complete = True
        probes[sha] = probe
    return MODULE.State("Pkg", "Pkg", "", history[-1], history, list(history), probes), shas


class TestResultsTests(unittest.TestCase):
    def test_collects_swift_testing_and_xctest_results_without_summaries(self):
        results = MODULE.test_results(FAILING_LOG)
        self.assertEqual(
            results.failed,
            {"secondaryAggregationExcludesX", "nextScope", '"chip keeps its anchor"', "testOld"},
        )
        # A parameterized test with one failing case is failing, not passing.
        self.assertEqual(results.passed, {"healthyTest"})
        self.assertTrue(results.complete)

    def test_passing_run_is_complete_with_no_failures(self):
        log = "2026-09-25T08:46:15Z ✔ Test run with 1317 tests in 115 suites passed after 90 seconds.\n"
        results = MODULE.test_results(log)
        self.assertEqual(results.failed, set())
        self.assertTrue(results.complete)

    def test_hung_run_is_incomplete(self):
        log = "2026-09-25T08:44:02Z ✔ Test healthyTest() passed after 0.002 seconds.\n"
        self.assertFalse(MODULE.test_results(log).complete)

    def test_log_where_no_test_ran_is_an_error(self):
        self.assertIsNone(MODULE.test_results("error: compile failed\n"))


class VerdictTests(unittest.TestCase):
    def test_contiguous_failures_name_break_and_fix_windows(self):
        s, shas = state([set(), {"t"}, {"t"}, set()])
        verdict = MODULE.verdicts(s)["t"]
        self.assertFalse(verdict.flaky)
        self.assertEqual(verdict.broke, (shas[0], shas[1]))
        self.assertEqual(verdict.fixed, (shas[2], shas[3]))

    def test_failure_at_oldest_probe_has_no_break_window(self):
        s, _ = state([{"t"}, {"t"}])
        verdict = MODULE.verdicts(s)["t"]
        self.assertIsNone(verdict.broke)
        self.assertIsNone(verdict.fixed)

    def test_pass_between_failures_is_flaky(self):
        s, _ = state([{"t"}, set(), {"t"}])
        self.assertTrue(MODULE.verdicts(s)["t"].flaky)

    def test_probe_that_never_ran_the_test_does_not_count_as_a_pass(self):
        # The middle probe hung before reaching "t": its silence is not a pass.
        s, shas = state([{"t"}, set(), {"t"}])
        s.probes[shas[1]].passes = []
        verdict = MODULE.verdicts(s)["t"]
        self.assertFalse(verdict.flaky)
        self.assertIsNone(verdict.broke)

    def test_pending_probes_do_not_count(self):
        s, shas = state([set(), None, {"t"}])
        self.assertEqual(MODULE.verdicts(s)["t"].broke, (shas[0], shas[2]))


class NextPointsTests(unittest.TestCase):
    def test_midpoint_splits_break_window_and_skips_probed(self):
        s, shas = state([set(), {"t"}])
        inside = MODULE.between(s, shas[0], shas[1])
        self.assertEqual(MODULE.next_points(s), [inside[len(inside) // 2]])

    def test_only_watched_commits_are_candidates(self):
        s, shas = state([set(), {"t"}])
        s.candidates = [shas[0], shas[1]]
        self.assertEqual(MODULE.next_points(s), [])

    def test_fix_windows_are_opt_in(self):
        s, _ = state([{"t"}, set()])
        self.assertEqual(MODULE.next_points(s), [])
        self.assertEqual(len(MODULE.next_points(s, include_fixed=True)), 1)


class NextPointsSkipTests(unittest.TestCase):
    def test_steps_past_a_probe_that_answered_nothing(self):
        s, shas = state([set(), {"t"}])
        inside = MODULE.between(s, shas[0], shas[1])
        stuck = inside[len(inside) // 2]
        s.probes[stuck] = MODULE.Probe(sha=stuck, branch="", status="error")
        picks = MODULE.next_points(s)
        self.assertEqual(len(picks), 1)
        self.assertNotEqual(picks[0], stuck)
        self.assertIn(picks[0], inside)


class WaysTests(unittest.TestCase):
    def test_ways_spreads_distinct_probes_across_the_window(self):
        s, shas = state([set(), {"t"}])
        inside = MODULE.between(s, shas[0], shas[1])
        picks = MODULE.next_points(s, ways=3)
        self.assertEqual(len(picks), 3)
        self.assertTrue(set(picks) <= set(inside))


class PendingWindowTests(unittest.TestCase):
    def test_window_with_a_pending_probe_waits(self):
        s, shas = state([set(), {"t"}])
        inside = MODULE.between(s, shas[0], shas[1])
        middle = inside[len(inside) // 2]
        s.probes[middle] = MODULE.Probe(sha=middle, branch="b/m")
        self.assertEqual(MODULE.next_points(s), [])


class SaveTests(unittest.TestCase):
    def test_save_keeps_probes_another_invocation_added(self):
        import tempfile
        with tempfile.TemporaryDirectory() as scratch:
            path = pathlib.Path(scratch) / "Pkg.json"
            original = MODULE.State.path
            MODULE.State.path = classmethod(lambda cls, name: path)
            try:
                first, shas = state([set()])
                first.save()
                second = MODULE.State.load("Pkg")
                second.probes[shas[0][::-1]] = MODULE.Probe(sha=shas[0][::-1], branch="b/other")
                second.save()
                first.save()  # a long-running `status --wait` saving stale state
                self.assertIn(shas[0][::-1], MODULE.State.load("Pkg").probes)
            finally:
                MODULE.State.path = original

    def test_save_keep_lets_an_adopted_older_run_replace_a_newer_one(self):
        import tempfile
        with tempfile.TemporaryDirectory() as scratch:
            path = pathlib.Path(scratch) / "Pkg.json"
            original = MODULE.State.path
            MODULE.State.path = classmethod(lambda cls, name: path)
            try:
                first, shas = state([set()])
                first.probes[shas[0]].run_id = 200
                first.save()
                first.probes[shas[0]] = MODULE.Probe(sha=shas[0], branch="", run_id=100)
                first.save()
                self.assertEqual(MODULE.State.load("Pkg").probes[shas[0]].run_id, 200)
                first.probes[shas[0]] = MODULE.Probe(sha=shas[0], branch="", run_id=100)
                first.save(keep=frozenset({shas[0]}))
                self.assertEqual(MODULE.State.load("Pkg").probes[shas[0]].run_id, 100)
            finally:
                MODULE.State.path = original


class JobLogTests(unittest.TestCase):
    """Job logs use the flag-capable API route; Python consumers strip ANSI."""

    def answers(self, *results):
        calls = []

        def fake(argv, **_):
            calls.append(argv)
            return subprocess.CompletedProcess(argv, *results[len(calls) - 1])
        return calls, mock.patch.object(MODULE.subprocess, "run", side_effect=fake)

    def test_job_log_uses_the_flag_with_old_gh_fallback(self):
        calls, patch = self.answers((1, "", "unknown flag: --allow-escape-sequences\n\nUsage:  gh api"),
                                    (0, "the log", ""))
        with patch:
            self.assertEqual(MODULE.job_log(5), "the log")
        route = f"repos/{MODULE.REPO}/actions/jobs/5/logs"
        self.assertEqual(calls, [["gh", "api", "--allow-escape-sequences", route], ["gh", "api", route]])

    def test_any_other_failure_exits_with_no_retry(self):
        calls, patch = self.answers((1, "", "gh: Not Found (HTTP 404)"))
        with patch, self.assertRaises(SystemExit):
            MODULE.job_log(5)
        self.assertEqual(len(calls), 1)

    def test_refresh_fetches_pending_probes_in_parallel(self):
        import threading

        barrier = threading.Barrier(3, timeout=5.0)
        s, shas = state([None, None, None])
        for idx, sha in enumerate(shas, start=101):
            s.probes[sha].run_id = idx

        def fake_log(run_id: int):
            barrier.wait()
            return "completed", "2026-09-25T08:46:15Z ✔ Test run with 1 tests passed after 1s.\n"

        with mock.patch.object(MODULE, "package_job_log", side_effect=fake_log), \
                mock.patch.object(MODULE.State, "save"):
            MODULE.refresh(s)
        for sha in shas:
            self.assertEqual(s.probes[sha].status, "done")
            self.assertTrue(s.probes[sha].complete)


class OverlayTests(unittest.TestCase):
    def test_linux_package_job_has_no_lint_gate_so_the_workflow_is_unchanged(self):
        workflow = (ROOT / MODULE.WORKFLOW_PATH).read_text()
        self.assertIn(f"\n  {MODULE.PACKAGE_JOB}:", workflow)
        self.assertEqual(MODULE.drop_lint_gate(workflow), workflow)

    def test_drops_only_the_package_job_lint_gate(self):
        gate = MODULE.LINT_GATE
        workflow = (
            f"jobs:\n  {MODULE.PACKAGE_JOB}:\n    if: a {gate} == x)\n"
            f"  ios-simulator-build:\n    if: b {gate} == y)\n"
        )
        patched = MODULE.drop_lint_gate(workflow)
        package, _, rest = patched.partition("\n  ios-simulator-build:")
        self.assertNotIn(gate, package)
        self.assertIn(gate, rest)
        self.assertEqual(len(workflow) - len(patched), len(gate) - len("&& (true"))

    def test_missing_package_job_is_a_clear_error(self):
        with self.assertRaises(SystemExit):
            MODULE.drop_lint_gate("jobs:\n  other:\n    runs-on: x\n")

    def test_overlay_paths_exist(self):
        for path in MODULE.OVERLAY_PATHS:
            self.assertTrue((ROOT / path).exists(), path)


if __name__ == "__main__":
    unittest.main()
