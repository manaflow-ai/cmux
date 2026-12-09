"""scripts/ci/test_reds.py: a red test job is the base's only when every failing test fails on the base too, and a
crash or a cut-short run is never the base's."""
import importlib.util
import json
import os
import random
import subprocess
import sys
import tempfile
from collections import Counter
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("test_reds", ROOT / "scripts/ci/test_reds.py")
reds = importlib.util.module_from_spec(spec)
spec.loader.exec_module(reds)

FIXTURES = ROOT / "tests/fixtures/test_reds"
# cmux#26346's head 1caa870b, run 40620080851 (attempt 3, job 122609320390), and the feat-cmux-next run its swift
# test red was compared with (40626248565, job 122611913105, at 94455680). Excerpts of the real job logs: the test
# results, the crash and the job's error lines.
HEAD_26346 = FIXTURES / "26346-head-run-40620080851.log"
BASE_26346 = FIXTURES / "26346-base-run-40626248565.log"
# `bun test` reds, trimmed to the bun run: fast checks run 41057297193 (job 124067944438, feat-cmux-next ad6de25e,
# chat-unavailable.test.ts run from the repo root, 3 fails) and run 41056184399 (job 124064196820, a pasteWall
# toBeLessThan fail), as the job logs print them. Run 41060421706 printed bun's raw output for throwaway tests: a
# toBe, a toBeLessThan, a timeout, an error between tests, a file that cannot load, and a run killed mid-file.
BUN_CHAT_UNAVAILABLE = FIXTURES / "bun-chat-unavailable-run-41057297193.log"
BUN_PASTE_WALL = FIXTURES / "bun-paste-wall-run-41056184399.log"
BUN_RAW = FIXTURES / "bun-raw-run-41060421706.log"
BUN_RAW_KILLED = FIXTURES / "bun-raw-killed-run-41060421706.log"


def log(*lines):
    return "\n".join(f"2026-10-28T03:40:35.1790820Z {line}" for line in lines)


def failed(name):
    return f"✘ Test {name} recorded an issue at X.swift:1:2: Expectation failed"


def failed_suite(name):
    return f"✘ Suite {name} recorded an issue at {name}.swift:12:13: Issue recorded"


SUMMARY = "✔ Test run with 40 tests in 3 suites passed after 1.0 seconds."


def step(script):
    """The runner's echo of a `run:` step, as a job log shows it before the step's output."""
    return [f"##[group]Run {script}", script, "shell: /usr/bin/bash -e {0}", "env:", "  GITHUB_REPO_NAME: o/r",
            "##[endgroup]"]
ABORT = ("error: Process '/x/swiftpm-testing-helper --test-bundle-path /x/CmuxNextPackageTests.xctest' exited with "
         "unexpected signal code 6")


class Replay26346(unittest.TestCase):
    def test_the_26346_head_is_its_own_red_for_its_crash(self):
        verdict = reds.classify(HEAD_26346.read_text(), BASE_26346.read_text(), "cmux-next swift test",
                                "feat-cmux-next run 40626248565")
        self.assertTrue(verdict.own)
        self.assertEqual(verdict.reasons[0],
                         "HomeTypeToFocusTests.aPaneFocusShortcutFromAnotherPaneThenTypingFillsTheBox crashed (signal 6)")
        # The base crashed the same way (the intro was on the base by then): still the head's.
        self.assertTrue(reds.read(BASE_26346.read_text()).crashes)
        self.assertIn("3 failing test(s) pass or do not run on feat-cmux-next run 40626248565", verdict.reasons[-1])

    def test_the_command_line_exits_1_and_names_the_crash(self):
        done = subprocess.run([sys.executable, str(ROOT / "scripts/ci/test_reds.py"), "classify", "--head",
                               str(HEAD_26346), "--base", str(BASE_26346), "--json"], capture_output=True, text=True)
        self.assertEqual(done.returncode, 1, done.stderr)
        self.assertTrue(json.loads(done.stdout)["own"])
        self.assertIn("crashed (signal 6)", json.loads(done.stdout)["reasons"][0])


HEAD_45339 = FIXTURES / "hq-45339-go-head-job-142458896018.log"
BASE_45339 = FIXTURES / "hq-45339-go-base-job-142456919860.log"


class ReplayGo45339(unittest.TestCase):
    """cmuxterm-hq#45339 at e85830ae: its 'go vet + go test' job failed a test main passed, and the excuse read no Go
    names, compared the last words before exit 1 (`FAIL`, the same on every red Go run) and called it main's red.
    Fixtures are trimmed from both jobs' logs, the package path and test names made neutral."""

    def test_the_head_is_its_own_red_for_the_test_main_passed(self):
        verdict = reds.classify(HEAD_45339.read_text(), BASE_45339.read_text(), "go vet + go test",
                                "main run 46593036795")
        self.assertTrue(verdict.own)
        self.assertIn("TestAskLookLeadsWithABoundedHeadStart", verdict.reasons[-1])
        self.assertIn("1 failing test(s) pass or do not run on main run 46593036795", verdict.reasons[-1])

    def test_go_failures_are_named_tests_not_last_words(self):
        head, base = reds.read(HEAD_45339.read_text()), reds.read(BASE_45339.read_text())
        self.assertEqual(len(head.failed), 6)
        self.assertEqual(len(base.failed), 5)
        self.assertEqual(head.failed - base.failed, {"TestAskLookLeadsWithABoundedHeadStart"})
        self.assertEqual(head.unnamed, [])

    def test_the_base_against_itself_is_excused(self):
        verdict = reds.classify(BASE_45339.read_text(), BASE_45339.read_text(), "go vet + go test", "main")
        self.assertFalse(verdict.own)

    def test_a_subtest_is_named(self):
        found = reds.read(log("--- FAIL: TestParent (0.01s)", "    --- FAIL: TestParent/case_a (0.00s)",
                              "FAIL", "FAIL\texample.com/m/pkg\t0.02s"))
        self.assertEqual(found.failed, {"TestParent", "TestParent/case_a"})
        self.assertEqual(found.unnamed, [])

    def test_a_package_that_fails_with_no_test_named_is_unnamed(self):
        found = reds.read(log("FAIL\texample.com/m/pkg [build failed]"))
        self.assertEqual(found.failed, set())
        self.assertEqual(found.unnamed, ["FAIL\texample.com/m/pkg [build failed]"])


class GoPackageTimeoutOrPanic(unittest.TestCase):
    """A go test package that ran past `-timeout` prints `panic: test timed out after 12m0s`, then `FAIL\tPKG\tN.NNNs`,
    no `--- FAIL:` line. Read as unnamed, it could never be matched against the base's run. A package whose own output
    says it timed out or panicked outside a test is named by that, and compared with the base like a test."""

    TIMEOUT = ["ok  \texample.com/m/a\t1.2s", "some log line", "panic: test timed out after 12m0s",
               "\trunning tests:", "\t\tTestSlow (1s)", "", "goroutine 1 [running]:", "FAIL\texample.com/m/pkg\t720.698s",
               "ok  \texample.com/m/b\t0.3s"]
    PANIC = ["panic: runtime error: invalid memory address or nil pointer dereference",
             "goroutine 1 [running]:", "FAIL\texample.com/m/pkg\t0.050s"]

    def test_a_timed_out_package_is_named_and_not_unnamed(self):
        found = reds.read(log(*self.TIMEOUT))
        self.assertEqual(found.failed, {"example.com/m/pkg: test binary timed out"})
        self.assertEqual(found.unnamed, [])
        self.assertEqual(found.truncated, [])

    def test_the_same_timeout_on_the_base_is_the_bases_red(self):
        verdict = reds.classify(log(*self.TIMEOUT), log(*self.TIMEOUT), "go vet + go test", "main")
        self.assertFalse(verdict.own)
        self.assertEqual(verdict.shared, ["example.com/m/pkg: test binary timed out"])

    def test_a_timeout_the_base_does_not_have_is_the_heads(self):
        base = log("ok  \texample.com/m/a\t1.2s", "--- FAIL: TestOther (0.00s)", "FAIL", "FAIL\texample.com/m/pkg\t703.288s")
        verdict = reds.classify(log(*self.TIMEOUT), base, "go vet + go test", "main")
        self.assertTrue(verdict.own)
        self.assertIn("example.com/m/pkg: test binary timed out", verdict.reasons[-1])

    def test_a_panic_outside_a_test_is_named_and_compared(self):
        found = reds.read(log(*self.PANIC))
        self.assertEqual(found.failed, {"example.com/m/pkg: panicked outside a test"})
        self.assertEqual(found.unnamed, [])
        self.assertFalse(reds.classify(log(*self.PANIC), log(*self.PANIC), "go test", "main").own)
        self.assertTrue(reds.classify(log(*self.PANIC), log(*self.TIMEOUT), "go test", "main").own)

    def test_a_named_test_keeps_its_package_unnamed_by_why(self):
        found = reds.read(log("--- FAIL: TestX (0.00s)", "panic: boom [recovered]", "FAIL", "FAIL\texample.com/m/pkg\t0.1s"))
        self.assertEqual(found.failed, {"TestX"})

    def test_the_why_does_not_leak_into_the_next_package(self):
        found = reds.read(log("panic: test timed out after 1m0s", "FAIL\texample.com/m/a\t60.0s",
                              "FAIL\texample.com/m/b\t0.1s"))
        self.assertEqual(found.failed, {"example.com/m/a: test binary timed out"})
        self.assertEqual(found.unnamed, ["FAIL\texample.com/m/b\t0.1s"])


def objc_line(path="Sources/A.swift", line=12, member="viewDidMove", cls="NSView", sel="viewDidMove"):
    return (f"objc-selectors: {path}:{line}: super.{member} ({cls} call:{sel}/0): probe needed; "
            "run scripts/cmux-next/check-objc-selectors.py --probe --write on a Mac and commit table.json")


class CrashClassRuleLines(unittest.TestCase):
    # cmux#33113 added an unprobed `super` call; the rule printed this line and the job had no test name to match.
    def test_the_line_is_a_named_failure_keyed_by_rule_site_and_selector(self):
        found = reds.read(log(objc_line()))
        self.assertEqual(found.failed, {"objc-selectors Sources/A.swift:12 super.viewDidMove (NSView call:viewDidMove/0)"})
        self.assertTrue(reds.is_test_red(found))

    def test_the_same_diagnostic_on_head_and_base_is_a_base_red(self):
        verdict = reds.classify(log(objc_line()), log(objc_line()))
        self.assertFalse(verdict.own, verdict.reasons)
        self.assertEqual(len(verdict.shared), 1)

    def test_error_annotation_prefix_and_timestamp_still_match(self):
        verdict = reds.classify(log("##[error]" + objc_line()), log(objc_line()))
        self.assertFalse(verdict.own, verdict.reasons)

    def test_a_different_file_line_or_selector_is_the_heads_own(self):
        for other in (objc_line(path="Sources/B.swift"), objc_line(line=13),
                      objc_line(member="mouseDown", sel="mouseDown")):
            with self.subTest(other=other):
                verdict = reds.classify(log(other), log(objc_line()))
                self.assertTrue(verdict.own)
                self.assertIn("pass or do not run", " ".join(verdict.reasons))

    def test_no_base_log_excuses_nothing(self):
        self.assertTrue(reds.classify(log(objc_line()), None).own)

    def test_the_cef_contract_rule_is_keyed_by_its_detail(self):
        line = "cef-objc-contract: NSApp foo:: verdict 'x' (review it: a, b)"
        self.assertFalse(reds.classify(log(line), log(line)).own)
        self.assertTrue(reds.classify(log(line), log(line.replace("foo", "bar"))).own)


class KnownIssueSuiteCompletion(unittest.TestCase):
    # Reduced from the #27127 comparison: a completed ClassicUpgradeSimulationTests suite
    # was treated as unfinished even though its known-issue test and run summary were read.
    def setUp(self):
        self.whole = (FIXTURES / "known-issue-suite.log").read_text()

    def test_a_completed_known_issue_suite_does_not_hide_a_shared_red(self):
        self.assertEqual(reds.read(self.whole).truncated, [])
        both = log(failed("unrelated()"), SUMMARY) + "\n" + self.whole
        verdict = reds.classify(both, both)
        self.assertFalse(verdict.own, verdict.reasons)
        self.assertEqual(verdict.shared, ["unrelated()"])

    def test_a_known_issue_marker_does_not_excuse_missing_completion(self):
        for end in ("━ Test aRunCutOffMidwayFinishesWithoutDuplicates() passed",
                    "━ Suite ClassicUpgradeSimulationTests passed", "━ Test run with"):
            with self.subTest(end=end):
                cut = "\n".join(line for line in self.whole.splitlines() if not line.startswith(end))
                verdict = reds.classify(cut, cut)
                self.assertTrue(verdict.own)
                self.assertIn("per-test results are not whole", verdict.reasons[0])
                if end.startswith("━ Suite"):
                    self.assertIn("suite(s) started and never finished: ClassicUpgradeSimulationTests",
                                  verdict.reasons[0])

    def test_a_crash_after_a_completed_known_issue_suite_is_still_its_own(self):
        crashed = self.whole + "\n" + ABORT
        verdict = reds.classify(crashed, crashed)
        self.assertTrue(verdict.own)
        self.assertIn("crashed (signal 6)", verdict.reasons[0])


class EchoedStepScripts(unittest.TestCase):
    """The runner echoes each step's script (`##[group]Run ...`, the script, `shell:`/`env:`, `##[endgroup]`)
    before running it, so a script that prints, greps or filters test names puts those names in every run's log,
    green or red. Only what the step printed is a result. 2026-10-30: cmux#28145's kit job at c39d28ef failed
    HomeRetryTests.failedHomeLoadRetriesTheFeedOnTheExistingLink and MacHomeFeedTests.aFailedOpenIsTriedAgain on the
    iOS simulator; base run 41138142557 (feat-cmux-next f4cebb13) failed only TerminalSurfaceFramePacingTests.
    busyOutputDrawsAtMostOneFramePerDisplayRefresh, yet the red was excused as the base's."""

    HEAD = FIXTURES / "ios-kit-head-run-41079430021.log"  # trimmed; gh printed it without colours
    BASE = FIXTURES / "ios-kit-base-run-41138142557.log"  # trimmed; the job-log endpoint's raw text, colours kept

    def test_the_kit_reds_on_28145_are_its_own_against_base_run_41138142557(self):
        verdict = reds.classify(self.HEAD.read_text(), self.BASE.read_text(),
                                "CmuxMobileKit tests (macOS swift test, iOS simulator)",
                                "feat-cmux-next run 41138142557")
        self.assertIsNotNone(verdict, "the xcresult FAILED: lines name the failing tests")
        self.assertTrue(verdict.own, verdict.reasons)
        self.assertEqual(verdict.shared, [])
        self.assertIn("2 failing test(s) pass or do not run on feat-cmux-next run 41138142557: "
                      "HomeRetryTests.failedHomeLoadRetriesTheFeedOnTheExistingLink(); "
                      "MacHomeFeedTests.aFailedOpenIsTriedAgain()", verdict.reasons[-1])

    def test_xcresult_and_xcodebuild_failure_lines_name_the_failing_tests(self):
        self.assertEqual(reds.read(self.BASE.read_text()).failed,
                         {"TerminalSurfaceFramePacingTests.busyOutputDrawsAtMostOneFramePerDisplayRefresh()"})
        self.assertEqual(reds.read(self.HEAD.read_text()).failed,
                         {"HomeRetryTests.failedHomeLoadRetriesTheFeedOnTheExistingLink()",
                          "MacHomeFeedTests.aFailedOpenIsTriedAgain()"})

    def test_a_test_named_only_in_the_bases_step_script_is_not_a_base_red(self):
        # The base's script names X in every failure format this classifier reads (a grep, a filter, an echo),
        # but the base's real failure is Y. The head fails X: its own red.
        script = ["##[group]Run set -euo pipefail",
                  "\x1b[36;1mset -euo pipefail\x1b[0m",
                  "\x1b[36;1mswift test --filter 'x()' 2>&1 | tee out.txt\x1b[0m",
                  "\x1b[36;1mgrep -E '✘ Test x\\(\\) recorded an issue' out.txt && echo 'known: x()'\x1b[0m",
                  "FAILED: Pkg / Mod / XTests / x()",
                  "Test Case '-[XTests x]' failed",
                  "test x ... FAILED",
                  "FAIL: x (xtests.XTests)",
                  "FAILED xtests.py::x",
                  "Failing tests:",
                  "\tXTests.x()",
                  "shell: /bin/bash -e {0}",
                  "env:",
                  "  FILTER: ✘ Test x() recorded an issue",
                  "##[endgroup]"]
        base = log(*script, "◇ Test run started.", failed("y()"),
                   "✘ Test run with 2 tests in 1 suite failed after 0.1 seconds with 1 issue.")
        head = log(*script, "◇ Test run started.", failed("x()"),
                   "✘ Test run with 2 tests in 1 suite failed after 0.1 seconds with 1 issue.")
        self.assertEqual(reds.read(base).failed, {"y()"})
        verdict = reds.classify(head, base, "cmux-next swift test")
        self.assertTrue(verdict.own, verdict.reasons)
        self.assertIn("1 failing test(s) pass or do not run on the base: x()", verdict.reasons[-1])
        # The same script with X really failing on both sides is still a base red.
        verdict = reds.classify(head, head, "cmux-next swift test")
        self.assertFalse(verdict.own, verdict.reasons)
        self.assertEqual(verdict.shared, ["x()"])

    def test_a_steps_own_run_group_is_still_read(self):
        # A step's own `::group::Run ...` holds what it printed, not an echo (no shell/with/env lines): read.
        own = log("##[group]Run the suite", failed("x()"), "##[endgroup]",
                  "✘ Test run with 1 test in 1 suite failed after 0.1 seconds with 1 issue.")
        self.assertEqual(reds.read(own).failed, {"x()"})
        # A crash a step prints inside its own group is a crash.
        self.assertTrue(reds.read(log("##[group]Run the suite", ABORT, "##[endgroup]")).crashes)
        # A step's own group whose output quotes `env:` or `shell:` before a failure is output, not an echo.
        for quoted in ("env:", "shell: /bin/bash -e {0}", "with:"):
            with self.subTest(quoted=quoted):
                group = log("##[group]Run the suite", quoted, "  HOME: /x", failed("x()"), "##[endgroup]")
                self.assertEqual(reds.read(group).failed, {"x()"})
        # An echo the log cut before its `##[endgroup]` is no echo: everything after it is read.
        self.assertEqual(reds.read(log("##[group]Run x", "shell: /bin/bash -e {0}", failed("x()"))).failed,
                         {"x()"})


class PerTest(unittest.TestCase):
    def test_suite_teardown_issue_is_a_failing_suite(self):
        found = reds.read(log(failed_suite("SidebarGroupHoverCardTests"),
                              "✘ Suite SidebarGroupHoverCardTests failed after 0.2 seconds with 1 issue."))
        self.assertEqual(found.failed, {"SidebarGroupHoverCardTests"})

    def test_quoted_suite_teardown_issue_is_a_failing_suite(self):
        found = reds.read(log(
            '✘ Suite "Cloud sidebar Ports status controls" recorded an issue at Cloud.swift:1:2: Issue recorded',
            '✘ Suite "Cloud sidebar Ports status controls" failed after 0.2 seconds with 1 issue.',
        ))
        self.assertEqual(found.failed, {"Cloud sidebar Ports status controls"})

    def test_swift_test_summary_fixture_signal_text_is_not_a_crash(self):
        fixture = log(
            "scripts/cmux-next/tests/swift-test-summary.test.sh:148: "
            '"exception":{"type":"EXC_BREAKPOINT","signal":"SIGTRAP"}',
            "scripts/cmux-next/tests/swift-test-summary.test.sh:157: "
            "error: Process '/x/swiftpm-testing-helper' exited with unexpected signal code 5",
        )
        shared = fixture + "\n" + log(failed("a()"), SUMMARY)
        self.assertEqual(reds.read(shared).crashes, [])
        verdict = reds.classify(shared, log(failed("a()"), SUMMARY), "cmux-next checks")
        self.assertFalse(verdict.own, verdict.reasons)

    def test_signal_exit_after_a_complete_summary_is_never_a_base_red(self):
        whole = log("◇ Test run started.", failed("a()"),
                    "✘ Test a() failed after 0.1 seconds with 1 issue.",
                    "✘ Test run with 1 test in 1 suite failed after 0.1 seconds with 1 issue.")
        for code in (129, 130, 134, 137, 139, 141, 143, 192):
            for prefix in ("##[error]", "::error::"):
                with self.subTest(code=code, prefix=prefix):
                    killed = whole + "\n" + log(f"{prefix}Process completed with exit code {code}.")
                    # Even identical base output cannot excuse a signal-style termination.
                    verdict = reds.classify(killed, killed, "cmux-next swift test")
                    self.assertTrue(verdict.own, verdict.reasons)
                    self.assertIn(f"crashed (signal {code - 128})", verdict.reasons[0])
                    self.assertEqual(verdict.shared, ["a()"])

    def test_signal_exit_after_passing_tests_does_not_fall_back_to_job_comparison(self):
        killed = log(SUMMARY, "##[error]Process completed with exit code 143.")
        verdict = reds.classify(killed, killed, "cmux-next swift test")
        self.assertIsNotNone(verdict)
        self.assertTrue(verdict.own)
        self.assertIn("crashed (signal 15)", verdict.reasons[0])

    def test_ordinary_exit_status_and_quoted_signal_status_keep_shared_failures(self):
        for line in ("##[error]Process completed with exit code 1.",
                     "##[error]Process completed with exit code 75.",
                     "##[error]Process completed with exit code 128.",
                     "##[error]Process completed with exit code 193.",
                     "✔ Test diagnostic() passed: ##[error]Process completed with exit code 143.",
                     "✘ Test a() recorded an issue at X.swift:1:2: ##[error]Process completed with exit code 143."):
            with self.subTest(line=line):
                shared = log(failed("a()"), SUMMARY, line)
                verdict = reds.classify(shared, shared, "cmux-next swift test")
                self.assertFalse(verdict.own, verdict.reasons)
                self.assertEqual(reds.read(shared).crashes, [])


    def test_the_same_test_failing_on_both_sides_is_a_base_red(self):
        verdict = reds.classify(log(failed("a()"), SUMMARY), log(failed("a()"), failed("b()"), SUMMARY))
        self.assertFalse(verdict.own, verdict.reasons)
        self.assertEqual(verdict.shared, ["a()"])

    def test_a_new_failing_test_is_the_heads_own(self):
        verdict = reds.classify(log(failed("a()"), failed("c()"), SUMMARY), log(failed("a()"), SUMMARY))
        self.assertTrue(verdict.own)
        self.assertIn("pass or do not run on the base: c()", verdict.reasons[0])

    def test_display_named_swift_testing_reds_are_compared_by_name(self):
        # PR 35296's shard 2: `@Test("…")` names print quoted, with no `()`.
        shared = '✘ Test "A capped plan shows used/limit" recorded an issue at X.swift:25:9: Expectation failed'
        param = ('✘ Test "Hovering shows help" recorded an issue with 2 arguments activeCount → 1, help → "x" '
                 'at X.swift:1:2: Expectation failed')
        self.assertEqual(reds.read(log(shared, param, SUMMARY)).failed,
                         {'"A capped plan shows used/limit"', '"Hovering shows help"'})
        self.assertFalse(reds.classify(log(shared, SUMMARY), log(shared, SUMMARY)).own)
        new = log(shared, '✘ Test "Another" recorded an issue at X.swift:3:4: Expectation failed', SUMMARY)
        self.assertIn('"Another"', reds.classify(new, log(shared, SUMMARY)).reasons[0])

    def test_two_suites_same_display_name_are_not_one_test(self):
        # A `@Test("...")` name prints with no suite, and suites interleave (three were open at once in
        # tests/fixtures/test_reds/26346-head-run-40620080851.log), so the suite cannot be read from the
        # ✘ line. The issue's file can: a display name whose head and base failures record their issues in
        # files that do not overlap is two tests, not one red (cmux#35902).
        head = log('✘ Test "shows the plan" recorded an issue at CloudPlanTests.swift:25:9: Expectation failed',
                   '✘ Test "shows the plan" failed after 0.1 seconds with 1 issue.', SUMMARY)
        base = log('✘ Test "shows the plan" recorded an issue at HomePlanTests.swift:14:9: Expectation failed',
                   '✘ Test "shows the plan" failed after 0.1 seconds with 1 issue.', SUMMARY)
        verdict = reds.classify(head, base)
        self.assertTrue(verdict.own, verdict.reasons)
        self.assertIn("CloudPlanTests.swift", verdict.reasons[0])
        self.assertEqual(verdict.shared, [])

    def test_the_same_display_named_test_is_still_a_base_red(self):
        # The same test, failing at another line of its own file, or at a second expectation in it: the
        # files overlap, so it stays the base's red. The classifier is per test, not per assertion.
        head = log('✘ Test "shows the plan" recorded an issue at CloudPlanTests.swift:25:9: Expectation failed',
                   '✘ Test "shows the plan" recorded an issue at CloudPlanHelper.swift:3:1: Expectation failed',
                   SUMMARY)
        base = log('✘ Test "shows the plan" recorded an issue at CloudPlanTests.swift:31:9: Expectation failed',
                   SUMMARY)
        self.assertFalse(reds.classify(head, base).own, reds.classify(head, base).reasons)

    def test_a_module_relative_issue_location_records_its_file(self):
        # A location can be module-relative (`Package/CloudPlanTests.swift:25:9`). With no `/` in the file
        # class, neither side recorded a file, both fell back to name-only comparison, and two distinct
        # suites with one display name read as a single base red (cmux#35961 F1).
        head = log('✘ Test "shows the plan" recorded an issue at Pkg/Cloud/CloudPlanTests.swift:25:9: '
                   'Expectation failed', '✘ Test "shows the plan" failed after 0.1 seconds with 1 issue.',
                   SUMMARY)
        base = log('✘ Test "shows the plan" recorded an issue at Pkg/Home/HomePlanTests.swift:14:9: '
                   'Expectation failed', '✘ Test "shows the plan" failed after 0.1 seconds with 1 issue.',
                   SUMMARY)
        self.assertEqual(reds.read(head).sites, {'"shows the plan"': {"Pkg/Cloud/CloudPlanTests.swift"}})
        verdict = reds.classify(head, base)
        self.assertTrue(verdict.own, verdict.reasons)
        self.assertIn("Pkg/Cloud/CloudPlanTests.swift", verdict.reasons[0])
        self.assertEqual(verdict.shared, [])

    def test_a_location_quoted_after_the_real_one_is_not_the_issue_site(self):
        # The source location is not at end of line: the expectation text follows it and can quote another
        # ` at <file>.swift:<line>:<col>`. Reading the last one recorded the wrong file, so a test that fails
        # in the same file on both sides read as two tests and the shared base red became the head's own
        # (cmux#35961 F2). The first location after the arguments clause is the one Swift Testing printed.
        head = log('✘ Test "shows the plan" recorded an issue at CloudPlanTests.swift:25:9: Expectation '
                   'failed: (trace → "raised at HomePlanTests.swift:14:2")',
                   '✘ Test "shows the plan" failed after 0.1 seconds with 1 issue.', SUMMARY)
        base = log('✘ Test "shows the plan" recorded an issue at CloudPlanTests.swift:25:9: Expectation failed',
                   '✘ Test "shows the plan" failed after 0.1 seconds with 1 issue.', SUMMARY)
        self.assertEqual(reds.read(head).sites, {'"shows the plan"': {"CloudPlanTests.swift"}})
        verdict = reds.classify(head, base)
        self.assertFalse(verdict.own, verdict.reasons)
        self.assertEqual(verdict.shared, ['"shows the plan"'])

    def test_an_arguments_clause_still_yields_the_location_after_it(self):
        # A parameterized test prints `with N arguments ...` before the location, and an argument value may
        # itself hold a `.swift:` (cmux#35902); the clause is skipped, the location after it is recorded.
        head = log('✘ Test "shows the plan" recorded an issue with 1 argument p → "A.swift:1:1" at '
                   'Pkg/CloudPlanTests.swift:25:9: Expectation failed', SUMMARY)
        self.assertEqual(reds.read(head).sites, {'"shows the plan"': {"Pkg/CloudPlanTests.swift"}})

    def test_a_display_name_with_no_file_on_either_side_compares_by_name(self):
        # Only the `failed after` line, as a rerun summary prints: nothing says which suite, so the name
        # alone decides, exactly as before this comparison existed.
        both = log('✘ Test "shows the plan" failed after 0.1 seconds with 1 issue.', SUMMARY)
        self.assertFalse(reds.classify(both, both).own)

    def test_a_crash_on_both_sides_is_still_the_heads_own(self):
        both = log(failed("a()"), ABORT, "*** Terminating app due to uncaught exception 'NSInternalInconsistencyException'")
        verdict = reds.classify(both, both)
        self.assertTrue(verdict.own)
        self.assertEqual(verdict.reasons[0], "the test process crashed (signal 6)")

    def test_truncated_output_is_the_heads_own(self):
        cut = log(failed("a()"), '##[error]no "Test run with" summary line (crash, kill or truncation); swift test '
                  "exited 1, and SwiftPM prints no line when the test helper ends on SIGINT, SIGTERM or SIGKILL")
        verdict = reds.classify(cut, log(failed("a()"), SUMMARY))
        self.assertTrue(verdict.own)
        self.assertIn("per-test results are not whole", verdict.reasons[0])

    def test_no_base_log_excuses_nothing(self):
        self.assertTrue(reds.classify(log(failed("a()"), SUMMARY), None).own)

    def test_an_unreadable_head_log_is_the_heads_own(self):
        self.assertTrue(reds.classify(None, log(failed("a()"))).own)

    def test_a_job_that_runs_no_tests_is_not_judged_here(self):
        self.assertIsNone(reds.classify(log("error: cannot find 'x' in scope"), log("error: cannot find 'x' in scope")))

    def test_a_lint_red_beside_passing_unit_tests_is_not_judged_here(self):
        lint = log("Ran 26 tests in 0.003s", "OK", "##[error]Localizable.xcstrings:key: missing uk")
        self.assertIsNone(reds.classify(lint, lint))

    def test_crash_words_in_source_listings_and_passing_test_names_are_not_crashes(self):
        quiet = log("[12/40] Compiling CmuxNextHome CrashReporter.swift", " 3 | /// A caught signal returns to its "
                    "default action", "✔ Test aCrashEndsTheApp() passed after 0.1 seconds.", failed("a()"), SUMMARY)
        self.assertFalse(reds.read(quiet).crashes)
        self.assertFalse(reds.classify(quiet, log(failed("a()"), SUMMARY)).own)

    def test_a_run_cut_off_with_no_marker_is_the_heads_own(self):
        for cut in (log("◇ Test a() started.", failed("a()"), "✘ Test a() failed after 0.1 seconds with 1 issue.",
                        "◇ Test b() started."),
                    log("running 2 tests", "test a ... FAILED", "test b ...")):
            with self.subTest(cut):
                verdict = reds.classify(cut, log(failed("a()"), "test a ... FAILED", SUMMARY))
                self.assertTrue(verdict.own)
                self.assertIn("per-test results are not whole", verdict.reasons[0])

    def test_a_whole_parameterized_run_is_not_cut_off(self):
        whole = log('◇ Test f(_:) started.', '◇ Test case passing 1 argument x → 1 to f(_:) started.',
                    "✔ Test f(_:) with 2 test cases passed after 0.1 seconds.", failed("a()"),
                    "✘ Test a() failed after 0.1 seconds with 1 issue.", SUMMARY)
        self.assertEqual(reds.read(whole).truncated, [])

    def test_a_suite_end_after_a_zero_width_space_is_whole(self):
        # PR 35296's app-host shard 2: Swift Testing printed "\u200b✔ Suite ... passed" after interleaved app logs.
        whole = log('◇ Suite "Cloud sidebar recorded interaction" started.',
                    '\u200b✔ Suite "Cloud sidebar recorded interaction" passed after 0.001 seconds.', SUMMARY)
        self.assertEqual(reds.read(whole).truncated, [])
        cut = log('\u200b◇ Suite "s" started.', SUMMARY)
        self.assertIn('1 suite(s) started and never finished: "s"', reds.read(cut).truncated)

    def test_a_run_cut_off_between_tests_is_the_heads_own(self):
        cut = log("◇ Test run started.", "◇ Suite S started.", "◇ Test a() started.", failed("a()"),
                  "✘ Test a() failed after 0.1 seconds with 1 issue.")
        verdict = reds.classify(cut, log(failed("a()"), SUMMARY))
        self.assertTrue(verdict.own)
        self.assertIn("printed no `Test run with` summary", verdict.reasons[0])

    def test_a_summary_below_the_tests_that_ran_or_an_open_xctest_suite_is_cut_short(self):
        short = log("◇ Test run started.", "✔ Test b() passed after 0.1 seconds.", failed("a()"),
                    "✘ Test a() failed after 0.1 seconds with 1 issue.",
                    "✘ Test run with 1 test in 1 suite failed after 0.1 seconds with 1 issue.")
        self.assertIn("the summaries count 1 tests but 2 finished", reds.read(short).truncated)
        xc = log("Test Suite 'All tests' started at 2026-10-28 03:38:42.712.",
                 "Test Case '-[M.T testA]' started.", "Test Case '-[M.T testA]' failed (0.1 seconds).")
        self.assertTrue(reds.classify(xc, xc).own)

    def test_bare_signal_and_exception_lines_are_crashes_and_an_empty_log_is_unreadable(self):
        for line in ("error: Exited with unexpected signal code 6", "Process '/x' exited with signal 6", "terminated by signal 9", "EXC_BAD_ACCESS (code=1)"):
            with self.subTest(line):
                self.assertTrue(reds.classify(log(line), log(line), "cmux-next swift test").own)
        self.assertTrue(reds.classify("  \n", log(failed("a()")), "cmux-next swift test").own)

    def test_a_harness_heading_that_names_a_crash_is_not_one_but_the_crash_under_it_is(self):
        # cmuxterm-hq#7285, run 42053582212: fresh_home_launch_smoke.py's heading above a launch over its budget.
        heading = "--- the app's errors in the system log (an uncaught exception or assertion names itself here)"
        over = "relaunch restore took 3042 ms, over its 3000 ms budget"
        self.assertFalse(reds.read(log(over, heading, "--- app output (last 60 lines)")).crashes)
        crash = "*** Terminating app due to uncaught exception 'NSInternalInconsistencyException'"
        self.assertTrue(reds.read(log(over, heading, crash)).crashes)
        self.assertTrue(reds.read(log(over, f"--- {crash}")).crashes)

    def test_a_vitest_console_block_that_quotes_a_signal_is_not_a_crash_and_its_fail_heading_names_the_test(self):
        # cmux backend run 43060098319 (2026-11-11): a test's own JSON log line quoted "claude exited on signal 9"
        # and the job read as "the test process crashed", though vitest failed cleanly on one assertion.
        name = "test/team-overage-cap.test.ts > the team spending cap > refuses a new model call (v2)"
        quoted = '{"msg":"chief_cc.turn_ended_early","kind":"timeout","error":"claude exited on signal 9: "}'
        # workerd's own log of a request's uncaught rejection (2447 of them in that run): workerd keeps serving.
        uncaught = "uncaught exception; source = Uncaught (in promise); stack = Error: chief.provision.platform_unbound"
        head = log("stderr | test/chief-brain-cc.test.ts > Cloud Chief > posts what a long turn streamed", quoted, "",
                   uncaught,
                   f" FAIL  {name}", "AssertionError: expected { Object (ok, team_cap, ...) } to match object",
                   " Test Files  1 failed | 212 passed (213)", "##[error]Process completed with exit code 1.")
        found = reds.read(head)
        self.assertEqual(found.crashes, [])
        self.assertEqual(found.failed, {name})
        self.assertFalse(reds.classify(head, head, "test").own)
        # The same words outside a console block (after its closing blank line) are still a crash.
        loose = log("stderr | test/a.test.ts > a", "logged", "", "worker exited on signal 11")
        self.assertTrue(reds.read(loose).crashes)
        # A bun file result (`FAIL file`, no ` > `) is not read as a vitest name.
        self.assertEqual(reds.failed_names(["FAIL test/a.test.ts 1.2s"]), set())

    def test_a_whole_unittest_run_and_a_known_issue_run_end_are_whole(self):
        self.assertEqual(reds.read(log("test_a (mod.T.test_a) ... ok", "Ran 1 test in 0.001s", "OK")).truncated, [])
        self.assertEqual(reds.read(log("◇ Test run started.", "━ Test run with 1 test in 1 suite passed after 0.1 "
                                       "seconds with 1 known issue.")).truncated, [])

    def test_a_test_that_passed_with_a_known_issue_finished(self):
        # cmux-next daemon tests, run 40705037968: aRunCutOffMidwayFinishesWithoutDuplicates passed with a
        # known issue ("━ Test ... passed ... with 1 known issue") and was read as started and never finished.
        run = log("◇ Test run started.", "◇ Test a() started.",
                  "━ Test a() recorded a known issue at A.swift:1:1: Expectation failed",
                  "━ Test a() passed after 9.5 seconds with 1 known issue.",
                  "━ Test run with 1 test in 1 suite passed after 9.5 seconds with 1 known issue.")
        self.assertEqual(reds.read(run).truncated, [])

    def test_a_pass_line_another_stream_cut_into_finished(self):
        # cmux-next swift test, run 41665450504 shard 14: the runtime's stderr cut into a pass line and the helper was
        # killed before the rest was written. It passed; the run is still cut short (no summary), never a base red.
        run = log("◇ Test run started.", "◇ Test aFailureNothingRetriesShowsAtOnce() started.",
                  "✔ Test aFailureNothingRetriesShowsAtOnceswift runtime: backtrace-on-crash is not supported for "
                  "privileged executables.")
        self.assertFalse(any("never finished" in why for why in reds.read(run).truncated))
        # foo() is not closed by fooBar()'s pass.
        other = log("◇ Test run started.", "◇ Test foo() started.", "◇ Test fooBar() started.",
                    "✔ Test fooBar() passed after 0.1 seconds.")
        self.assertIn("1 test(s) started and never finished: foo", reds.read(other).truncated)
        # A cut-into pass closes the longest name it fits, once: fooBar(), never foo() as well.
        both = log("◇ Test run started.", "◇ Test foo() started.", "◇ Test fooBar() started.",
                   "✔ Test fooBarswift runtime: backtrace-on-crash is not supported for privileged executables.")
        self.assertIn("1 test(s) started and never finished: foo", reds.read(both).truncated)
        # A run's own summary does not close a test named run().
        named_run = log("◇ Test run started.", "◇ Test run() started.", "✔ Test run with 1 test in 1 suite passed after 0.1 seconds.")
        self.assertIn("1 test(s) started and never finished: run", reds.read(named_run).truncated)

    def test_the_bundle_runners_exited_line_is_a_crash_after_a_shared_failure(self):
        crash = log("◇ Test run started.", failed("a()"), "✘ Test a() failed after 0.1 seconds with 1 issue.",
                    "error: Exited with unexpected signal code 6")
        verdict = reds.classify(crash, log(failed("a()"), SUMMARY), "cmux-next swift test")
        self.assertTrue(verdict.own)
        self.assertIn("crashed (signal 6)", verdict.reasons[0])

    def test_the_hang_watchdog_and_timeout_annotations_are_cut_short(self):
        for line in ("::error title=Hung test::CmuxNextAppTests: a() made no progress for 600s",
                     "::error title=Cancelled test::a() was stopped by SIGTERM",
                     "::error::command timed out after 1800s: swift test"):
            with self.subTest(line):
                shared = log("◇ Test run started.", failed("a()"), "✘ Test a() failed after 0.1 seconds with 1 issue.",
                             "✘ Test run with 1 test in 1 suite failed after 0.1 seconds with 1 issue.", line)
                self.assertTrue(reds.classify(shared, log(failed("a()"), SUMMARY), "cmux-next swift test").own)

    def test_a_shell_reporting_a_killed_child_after_a_whole_run_is_a_crash(self):
        whole = ["◇ Test run started.", failed("a()"), "✘ Test a() failed after 0.1 seconds with 1 issue.",
                 "✘ Test run with 1 test in 1 suite failed after 0.1 seconds with 1 issue."]
        for line, signal in (("/tmp/run.sh: line 5: 1234 Killed                  ./helper", "9"),
                             ("/tmp/run.sh: line 5: 1234 Terminated: 15          ./helper", "15")):
            with self.subTest(line):
                verdict = reds.classify(log(*whole, line), log(*whole), "cmux-next swift test")
                self.assertTrue(verdict.own)
                self.assertIn(f"signal {signal}", verdict.reasons[0])

    def test_a_kill_inside_a_step_that_passed_is_not_a_crash(self):
        # cmuxterm-hq run 41195277420, Fleet tests (job 124520995516): scripts/test-reload-cloud-terminate-app.sh kills
        # the children it starts and passes; a later step's unittest fails the same way on the base. The step's
        # `Killed` lines read as "the test process crashed (signal 9)", so no red in the job was ever excused.
        killer = ["PASS: the quit is waited for, a second SIGTERM follows the timeout, and nothing is SIGKILLed",
                  "scripts/test-reload-cloud-terminate-app.sh: line 12: 34013 Killed                  perl -e 'sleep 300'",
                  "scripts/test-reload-cloud-terminate-app.sh: line 12: 34020 Killed                  \"$other_exe\" 300"]
        red = ["F.", "=" * 70, "FAIL: test_b (fleet_client_test.WaitTest.test_b)", "-" * 70, "Ran 2 tests in 0.1s", "",
               "FAILED (failures=1)", "##[error]Process completed with exit code 1."]
        job = log(*step("bash scripts/test-reload-cloud-terminate-app.sh"), *killer,
                  *step("python3 -m unittest discover -s build-fleet -p 'fleet_client_test.py'"), *red)
        self.assertEqual(reds.read(job).crashes, [])
        verdict = reds.classify(job, job, "Fleet tests")
        self.assertFalse(verdict.own, verdict.reasons)
        self.assertEqual(verdict.shared, ["test_b (fleet_client_test.WaitTest.test_b)"])
        # The same kill in the step that failed, or in the last step (it may be the one that died), is a crash.
        for job in (log(*step("python3 -m unittest"), *killer, *red),
                    log(*step("bash a.sh"), "ok", *step("python3 -m unittest"), *red[:-1], *killer),
                    log(*step("bash a.sh"), *killer, "::error::a.sh: the tagged app survived",
                        *step("python3 -m unittest"), *red)):
            with self.subTest(job=job[-200:]):
                verdict = reds.classify(job, job, "Fleet tests")
                self.assertTrue(verdict.own)
                self.assertIn("crashed (signal 9)", verdict.reasons[0])

    def test_a_kill_inside_a_unit_that_passed_is_not_a_crash(self):
        # cmuxterm-hq#28312, run 45790420707, Skills tests / Fleet tests: one step runs every unit side by side
        # (scripts/ci/run_parallel.py) and prints each unit's log under `ok   NAME (exit 0, N s)` or `FAIL NAME (exit N,
        # N s)`. The terminate-app unit passed and its cleanup's kills printed `Killed`; the step was red for another
        # unit (a tar race), and the job read as "the test process crashed (signal 9)".
        killer = ["##[group]ok   reload-cloud ends only the tagged app, by exact PID, never by pattern (exit 0, 8 s)",
                  "scripts/test-reload-cloud-terminate-app.sh: line 12: 271592 Killed                  perl -e 'sleep 300'"
                  " \"x/cmux DEV $tag.app/Contents/MacOS/cmux DEV\"",
                  "scripts/test-reload-cloud-terminate-app.sh: line 12: 271633 Killed                  \"$other_exe\" 300",
                  "scripts/test-reload-cloud-terminate-app.sh: line 12: 274088 Killed                  \"$stuck_exe\" -c"
                  " 'trap \"\" TERM; while :; do sleep 0.1; done'",
                  "##[endgroup]"]
        red = ["##[group]FAIL The installed hq-tools launchers, refs, prune and freshness (exit 1, 26 s)",
               "F.", "=" * 70, "FAIL: test_b (test_hq_installed_refs.RefsTest.test_b)", "-" * 70,
               "Ran 2 tests in 0.1s", "", "FAILED (failures=1)", "##[endgroup]",
               "##[error]The installed hq-tools launchers, refs, prune and freshness failed (exit 1); its log is in the"
               " group above",
               "run_parallel: 112 units, 1 failed, 178 s wall for 1305 s of units",
               "##[error]Process completed with exit code 1."]
        for job in (log(*step("python3 scripts/ci/run_parallel.py"), *killer, *red),
                    log(*step("python3 scripts/ci/run_parallel.py"), *red[:-3], *killer, *red[-3:])):
            with self.subTest(order=job[-120:]):
                self.assertEqual(reds.read(job).crashes, [])
                verdict = reds.classify(job, job, "Fleet tests")
                self.assertFalse(verdict.own, verdict.reasons)
                self.assertEqual(verdict.shared, ["test_b (test_hq_installed_refs.RefsTest.test_b)"])
        # The unit that itself ended on the signal (its header names a non-zero exit), a kill outside any unit, or
        # one after a passing unit's group closed, is a crash.
        died = ["##[group]FAIL reload-cloud ends only the tagged app (exit 137, 8 s)", *killer[1:]]
        for job in (log(*step("python3 scripts/ci/run_parallel.py"), *died, *red),
                    log(*step("python3 scripts/ci/run_parallel.py"), *killer[1:-1], *red),
                    log(*step("python3 scripts/ci/run_parallel.py"), *killer, killer[1], *red)):
            with self.subTest(job=job[-200:]):
                verdict = reds.classify(job, job, "Fleet tests")
                self.assertTrue(verdict.own)
                self.assertIn("crashed (signal 9)", verdict.reasons[0])

    def test_a_fault_inside_a_step_that_passed_is_still_a_crash(self):
        # Only a signal someone sent is the step's own business; a segfault or SwiftPM's signal line is a crash.
        red = ["FAIL: test_b (m.T.test_b)", "Ran 1 test in 0.1s", "FAILED (failures=1)",
               "##[error]Process completed with exit code 1."]
        for line in ("run.sh: line 3: 4242 Segmentation fault      ./helper",
                     "error: exited with unexpected signal code 6"):
            with self.subTest(line):
                job = log(*step("bash run.sh"), line, *step("python3 -m unittest"), *red)
                verdict = reds.classify(job, job, "Fleet tests")
                self.assertTrue(verdict.own)
                self.assertIn("crashed", verdict.reasons[0])

    def test_a_tools_error_line_is_not_a_unittest_run(self):
        pip = log("ERROR: Could not find a version that satisfies the requirement foo")
        self.assertFalse(reds.read(pip).ran)
        self.assertIsNone(reds.classify(pip, pip, "cmux-next fast tier"))

    def test_a_webviews_file_the_wrapper_timed_out_or_bun_crashed_is_the_heads_own(self):
        timeout = log("START src/a.test.ts (hard limit 300s)", "TIMEOUT src/a.test.ts (limit 300s)")
        verdict = reds.classify(timeout, timeout, "web / react-apps-check (1)")
        self.assertTrue(verdict.own)
        self.assertIn("src/a.test.ts timed out", verdict.reasons[0])
        panic = log("START src/b.test.ts (hard limit 300s)", "panic(main thread): Segmentation fault at address 0x0",
                    "FAIL src/b.test.ts (limit 300s)")
        self.assertTrue(reds.classify(panic, panic, "web / react-apps-check (2)").own)
        for name in ("src/foo_test.ts", "src/foo_spec.tsx", "src/foo.spec.mjs"):
            with self.subTest(name):
                cut = log(f"START {name} (hard limit 300s)", f"TIMEOUT {name} (limit 300s)")
                self.assertTrue(reds.classify(cut, cut, "web / react-apps-check (4)").own)
        passing = log("START src/c.test.ts (hard limit 300s)", "PASS src/c.test.ts (raw log retained)")
        self.assertIsNone(reds.classify(passing, passing, "web / react-apps-check (3)"))

    def test_a_compile_job_that_prints_fatal_error_is_left_to_the_caller(self):
        compile_log = log("Fatal error: module map file not found")
        self.assertIsNone(reds.classify(compile_log, compile_log, "cmux app scheme compile (Debug)"))
        self.assertTrue(reds.classify(compile_log, compile_log, "cmux-next swift test").own)

    def test_crash_words_inside_a_test_result_line_are_not_a_crash_but_a_killed_helper_is(self):
        quoting = log("◇ Test run started.", "◇ Test t() started.",
                      '✘ Test t() recorded an issue at A.swift:1:2: Expectation failed: (m → "Terminating app due to '
                      'uncaught exception; Fatal Python error; EXC_GUARD") == "x"',
                      "✘ Test t() failed after 0.1 seconds with 1 issue.",
                      "✘ Test run with 1 test in 1 suite failed after 0.1 seconds with 1 issue.")
        self.assertEqual(reds.read(quoting).crashes, [])
        self.assertTrue(reds.read(log("✔ Test a() perror: Process '/x/helper --a' exited with unexpected signal code 6"))
                        .crashes)

    def test_duplicate_names_odd_counts_and_other_frameworks_cut_short(self):
        dup = log("◇ Test run started.", "✔ Test foo() passed after 0.1 seconds.", "✔ Test foo() passed after 0.1 seconds.",
                  "✔ Test run with 1 test in 1 suite passed after 0.1 seconds.")
        self.assertTrue(reds.read(dup).truncated)
        reds.read(log("✔ Test run with " + "9" * 5000 + " tests in 1 suite passed after 0.1 seconds."))
        for cut in (log("============================= test session starts ==============================",
                        "FAILED test_mod.py::test_x"), log("FAIL: test_x (mod.T.test_x)"),
                    log("test_a (mod.T.test_a) ... ok", "test_b (mod.T.test_b) ..."),
                    log("FAIL: test_old (mod.T.test_old)", "Ran 1 test in 0.001s", "FAILED (failures=1)",
                        "test_new (mod.T.test_new) ...")):
            with self.subTest(cut):
                self.assertTrue(reds.classify(cut, cut).own)

    def test_assertion_text_that_quotes_a_crash_or_a_hang_is_not_one(self):
        quoting = log("◇ Test run started.", "◇ Test parsesCrash() started.",
                      '✘ Test parsesCrash() recorded an issue at A.swift:1:2: Expectation failed: (message → '
                      '"EXC_BAD_ACCESS Fatal error: x never finished") == "other"',
                      "✘ Test parsesCrash() failed after 0.1 seconds with 1 issue.",
                      "✘ Test run with 1 test in 1 suite failed after 0.1 seconds with 1 issue.")
        found = reds.read(quoting)
        self.assertEqual((found.crashes, found.truncated), ([], []))
        self.assertFalse(reds.classify(quoting, quoting).own)

    def test_a_hang_sampler_crash_with_no_report_and_a_shell_abort_count(self):
        for line in ("##[error]the test helper died on signal 6; crashed thread: no crash report from this run",
                     "/tmp/run.sh: line 5: 1234 Aborted (core dumped) cargo test",
                     "/tmp/run.sh: line 5: 1234 Abort trap: 6 ./helper", "/tmp/run.sh: line 5: 1234 Aborted ./helper",
                     "Fatal error: unexpected warning: bad input"):
            with self.subTest(line):
                self.assertTrue(reds.read(log(line)).crashes)

    def test_crash_words_in_a_test_argument_or_odd_symbols_do_not_crash_the_reader(self):
        start = '◇ Test case passing 1 argument text → "Fatal error: bad input" to parsesDiagnostic(text:) started.'
        self.assertFalse(reds.read(log(start, "✔ Test parsesDiagnostic(text:) passed after 0.1 seconds.")).crashes)
        self.assertIsNone(reds.demangle_test("$s5Tests0\u0130"))
        reds.read(log(ABORT, "  4 CmuxNextPackageTests 0x1 $s5Tests0\u0130 + 3"))

    def test_xctest_and_fatal_error_crashes_count(self):
        for line in ("Restarting after unexpected exit, crash, or test timeout in FooTests.testBar(); summary will "
                     "include totals from previous launches.",
                     "Fatal error: Unexpectedly found nil while unwrapping an Optional value",
                     "Thread 0 Crashed:: EXC_BAD_ACCESS (SIGSEGV)"):
            with self.subTest(line):
                self.assertTrue(reds.classify(log(line), log(line), "cmux-next swift test").own)


def health(fresh=(), known=(), slow=(), **extra):
    """A shard's health.json (scripts/gallery-matrix/health.ts): its broken states and its states over budget."""
    return json.dumps({"fresh": [{"state": s, "reason": r} for s, r in fresh],
                       "known": [{"state": s, "reason": r} for s, r in known], "fixed": [],
                       "slow": [{"state": s, "ms": ms, "budget": b} for s, ms, b in slow], "lower": [], **extra})


WAIT = "play: waitFor did not hold within 5000 ms"


class ReportedFailuresAreAllNamed(unittest.TestCase):
    """#41166's review F2: failed_tests recorded a runner's failure line as unnamed only when nothing at all was named,
    so one parsed name beside an unparsed failure read as fully identified. Each runner's summary is now set against the
    names that runner printed since its last summary (unnamed_failures)."""

    def unnamed(self, *lines):
        found: list = []
        reds.failed_tests(list(lines), found)
        return found

    def test_a_summary_counting_more_than_its_runner_named_is_unnamed(self):
        cases = {
            "cargo": ["test tests::a ... FAILED", "test src/lib.rs - f (line 3) ... FAILED",
                      "test result: FAILED. 0 passed; 2 failed; 0 ignored; 0 measured; 0 filtered out"],
            "unittest": ["FAIL: test_a (pkg.Case.test_a)", "FAIL: [interrupted]", "Ran 2 tests in 0.010s",
                         "FAILED (failures=2)"],
            "pytest": ["FAILED tests/test_m.py::test_a - assert 0", "FAILED tests/test_m.py - setup broke",
                       "===== 2 failed in 0.12s ====="],
            "swift": ["✘ Test a() recorded an issue at A.swift:1:1: x", "✘ Test b recorded an issue at A.swift:2:1: x",
                      "✘ Test run with 2 tests in 1 suite failed after 0.1 seconds with 2 issues."],
            "bun": ["bun test v1.3.0", "test/a.test.ts:", "(fail) a > one [1.00ms]", " 0 pass", " 2 fail"],
            # Another runner's name never stands for this one's failure.
            "cargo beside swift": ["✘ Test a() recorded an issue at A.swift:1:1: x",
                                   "✘ Test run with 1 test in 1 suite failed after 0.1 seconds with 1 issue.",
                                   "test result: FAILED. 0 passed; 1 failed; 0 ignored"],
            "xctest beside swift": ["✘ Test a() recorded an issue at A.swift:1:1: x",
                                    "Executed 1 test, with 1 failure (0 unexpected) in 0.1 (0.1) seconds"],
        }
        for runner, lines in cases.items():
            with self.subTest(runner=runner):
                self.assertTrue(self.unnamed(*lines), lines)

    def test_a_summary_whose_failures_are_all_named_is_not(self):
        cases = {
            "cargo": ["test tests::a ... FAILED", "test result: FAILED. 0 passed; 1 failed; 0 ignored"],
            "unittest": ["FAIL: test_a (pkg.Case.test_a)", "ERROR: test_b (pkg.Case.test_b)", "Ran 2 tests in 0.1s",
                         "FAILED (failures=1, errors=1)"],
            "pytest": ["FAILED tests/test_m.py::test_a - assert 0", "===== 1 failed, 1 rerun in 0.12s ====="],
            "swift": ["✘ Test a() recorded an issue at A.swift:1:1: x", "✘ Test a() recorded an issue at A.swift:2:1: y",
                      "✘ Test run with 3 tests in 1 suite failed after 0.1 seconds with 2 issues."],
            # The wrapper's retry is its own run: the first run's count is set against its own results.
            "bun retry": ["bun test v1.3.0", "test/a.test.ts:", "(fail) a > one [1.00ms]", "(fail) a > two [1.00ms]",
                          " 0 pass", " 2 fail", "--- retry, alone ---", "bun test v1.3.0", "test/a.test.ts:",
                          "(fail) a > one [1.00ms]", " 1 pass", " 1 fail"],
        }
        for runner, lines in cases.items():
            with self.subTest(runner=runner):
                self.assertEqual(self.unnamed(*lines), [])

    def test_cargos_closing_list_names_what_a_nested_cargo_test_took(self):
        # cmux#50445 at fb4bd6c4 (run 45036997271): a test re-ran itself under `cargo test`, and that child's summary,
        # printed inside the parent's output, took the parent's `... FAILED` lines; the parent's closing list names both.
        nested = ["running 3 tests", "test a::one ... FAILED", "test a::two ... FAILED",
                  "running 1 test", "test a::two ... FAILED", "", "failures:", "", "failures:", "    a::two", "",
                  "test result: FAILED. 0 passed; 1 failed; 0 ignored; 0 measured; 6 filtered out",
                  "", "failures:", "", "---- a::one stdout ----", "boom", "", "failures:", "    a::one", "    a::two", "",
                  "test result: FAILED. 1 passed; 2 failed; 0 ignored; 0 measured; 0 filtered out"]
        self.assertEqual(self.unnamed(*nested), [])
        # A list that names fewer than its summary counts is still unnamed.
        short = ["failures:", "    a::one", "", "test result: FAILED. 0 passed; 2 failed; 0 ignored"]
        self.assertTrue(self.unnamed(*short))
        # Names under a `failures:` heading that other output follows are no list.
        broken = ["failures:", "    a::one", "    a::two", "some output", "test result: FAILED. 0 passed; 2 failed"]
        self.assertTrue(self.unnamed(*broken))

    def test_nested_cargo_counts_stay_in_their_own_invocation(self):
        parent = "test result: FAILED. 0 passed; 2 failed; 0 ignored"
        child = "test result: FAILED. 0 passed; 1 failed; 0 ignored"
        lines = ["running 2 tests", "test outer::one ... FAILED", "test outer::two ... FAILED",
                 "running 1 test", "test child::one ... FAILED", child, parent]
        self.assertEqual(self.unnamed(*lines), [])
        # Neither invocation can borrow the other's unused names to cover a missing identity.
        child_short = lines.copy()
        child_short[-2] = child.replace("1 failed", "2 failed")
        self.assertEqual(self.unnamed(*child_short), [child_short[-2]])
        parent_short = lines.copy()
        parent_short[-1] = parent.replace("2 failed", "3 failed")
        self.assertEqual(self.unnamed(*parent_short), [parent_short[-1]])

    def test_the_recorded_fixtures_name_every_failure_they_report(self):
        for path in sorted(FIXTURES.glob("*.log")):
            with self.subTest(fixture=path.name):
                self.assertEqual(self.unnamed(*reds.lines_of(path.read_text())), [])


# One `test result:` summary, as cargo's libtest prints it per test binary.
def cargo_summary(passed: int, failed: int, filtered: int = 0) -> str:
    return (f"test result: {'FAILED' if failed else 'ok'}. {passed} passed; {failed} failed; 0 ignored; "
            f"0 measured; {filtered} filtered out; finished in 1.00s")


# The live shape of cmux#50814's step: a binary that names its one failure, then the lib target's 16 names, then a
# single-test rerun binary's summary, then the lib target's own `15 failed` summary, then the integration target's
# names and summary. 20 names against 1 + 1 + 15 + 3 = 20 reported.
LIVE_MULTI_TARGET = ["test session_hibernate::idle_sessions_hibernate_at_once ... FAILED",
                     cargo_summary(855, 1),
                     *[f"test gauges::tests::case_{n} ... FAILED" for n in range(16)],
                     cargo_summary(0, 1, 6945),
                     cargo_summary(6854, 15),
                     *[f"test hub::origin_tests::case_{n} ... FAILED" for n in range(3)],
                     cargo_summary(320, 3)]


class SeveralSummariesInOneStepAreOneTally(unittest.TestCase):
    """cmux#50814 (run 45075034049, job `acpmux tests (lib, hub_integration)`): one `cargo test -p acpmux --lib
    --test hub_integration` step prints a `test result:` summary per test binary, and cargo buffers each binary's
    block, so the names between two summaries are not the names of the summary that follows them. With a per-summary
    reset a small rerun summary (`0 passed; 1 failed; ...; 6945 filtered out`) swallowed the 16 names the lib target
    had printed and left its own `15 failed` summary with none, so the step read as a failure no parser names and no
    multi-target cargo job could ever be excused as a base red. Each runner's summaries are now one cumulative tally
    over the step: totals summed, names drawn from the pool no earlier summary accounted for. Detector:
    `tests/test_test_reds.py` `SeveralSummariesInOneStepAreOneTally`, with
    `ReportedFailuresAreAllNamed.test_a_summary_counting_more_than_its_runner_named_is_unnamed` (one summary) and
    `CargoBinariesPrintTheirSummary` (a cut-short run)."""

    def unnamed(self, *lines):
        found: list = []
        reds.failed_tests(list(lines), found)
        return found

    def test_a_multi_target_step_whose_names_are_all_present_is_named(self):
        self.assertEqual(self.unnamed(*LIVE_MULTI_TARGET), [])
        found = reds.read(log(*LIVE_MULTI_TARGET))
        self.assertEqual((found.unnamed, found.truncated), ([], []))
        self.assertEqual(sum(reds.failed_in(log(*LIVE_MULTI_TARGET)).values()), 20)

    def test_a_multi_target_step_is_judged_on_the_sum_not_the_last_summary(self):
        # The last summary alone is fully named; the step is not, because one failure of an earlier summary is not.
        lines = [*LIVE_MULTI_TARGET[:-4], "test hub::origin_tests::case_0 ... FAILED", cargo_summary(320, 3)]
        self.assertEqual(self.unnamed(*lines), [cargo_summary(320, 3)])

    def test_an_unnamed_failure_in_a_multi_target_step_still_refuses(self):
        # cargo's doctest line (`test src/lib.rs - f (line 3) ... FAILED`) is named by no parser: the step reports 21
        # failures and names 20, so it is refused however many summaries it has.
        lines = [*LIVE_MULTI_TARGET[:-1], "test src/lib.rs - f (line 3) ... FAILED", cargo_summary(320, 4)]
        self.assertEqual(self.unnamed(*lines), [cargo_summary(320, 4)])

    def test_a_later_summarys_names_never_cover_an_earlier_unnamed_failure(self):
        # A deficit never carries: the first summary reports 2 with one name, and the names the next binary prints
        # afterwards are not its. (A surplus does carry: that is what the live shape needs.)
        lines = ["test a::one ... FAILED", cargo_summary(0, 2),
                 "test b::one ... FAILED", "test b::two ... FAILED", cargo_summary(0, 2)]
        self.assertEqual(self.unnamed(*lines), [cargo_summary(0, 2)])


class CargoBinariesPrintTheirSummary(unittest.TestCase):
    """A multi-target step cut short -- a test binary killed before its `test result:` line -- is never a base red,
    whatever the summaries that did print tally to. Detector: `tests/test_test_reds.py`
    `CargoBinariesPrintTheirSummary`."""

    def test_a_binary_with_no_summary_leaves_the_results_not_whole(self):
        lines = ["running 2 tests", "test a::one ... FAILED", cargo_summary(1, 1),
                 "running 3 tests", "test b::one ... FAILED"]
        found = reds.read(log(*lines))
        self.assertEqual(found.unnamed, [])  # the tally balances; the missing summary is what refuses
        self.assertTrue(any("printed no `test result:` line" in why for why in found.truncated), found.truncated)
        self.assertTrue(reds.classify(log(*lines), log(*lines), "acpmux tests").own)


# The three shapes a Rust step's failure names come in, each named so a later reader never has to guess at a fixture:
#
# ONE TARGET, EACH NAME PRINTED ONCE: libtest's own shape. A failure prints `test NAME ... FAILED` as it fails, and
# the run closes with a `failures:` list of bare indented names. Only the first is a name line, so the closing list
# never counts twice -- ONE_TARGET_CLOSING_LIST.
#
# SEVERAL TARGETS, EACH WITH ITS OWN SUMMARY: one `cargo test` over several test binaries, cmux#50814's shape
# (LIVE_MULTI_TARGET above). The totals sum and the names are read per line, so two targets that each fail a test of
# the same path are two failures, not one -- SAME_PATH_IN_TWO_TARGETS. This is why names are counted per line and
# never deduplicated by test name across the step: a dedupe would read these two as one identity, leave a summed
# total of 2 against 1 name, and refuse the step as a failure no parser names, which is cmux#50814's bug again in a
# narrower shape.
#
# ONE TARGET, EACH NAME PRINTED TWICE: nextest under `failure-output = "immediate-final"`
# (cmux-tui/.config/nextest.toml `[profile.ci]`), which prints each failure when it fails and again in a closing
# list, with the same duration and thread id. No pattern here reads nextest: its `FAIL [ 1.00s] crate test::name`
# lines name nothing to this parser and its `Summary [ ... ] N tests run:` line is no summary marker, so a nextest
# step has no names and no reported total and the tally never runs on it -- NEXTEST_IMMEDIATE_FINAL pins that, so a
# later reader does not take this parser for one that reads nextest.
ONE_TARGET_CLOSING_LIST = ["running 3 tests", "test gauges::tests::rate_is_per_second ... FAILED",
                          "failures:", "", "---- gauges::tests::rate_is_per_second stdout ----",
                          "assertion failed", "",
                          "failures:", "    gauges::tests::rate_is_per_second", "",
                          cargo_summary(2, 1)]
SAME_PATH_IN_TWO_TARGETS = ["running 2 tests", "test tests::smoke ... FAILED", cargo_summary(1, 1),
                           "running 2 tests", "test tests::smoke ... FAILED", cargo_summary(1, 1)]
# The smallest reproduction of the duplicated shape, measured 2026-11-22: one package, `--lib` only, one selected
# test of 6971, `0 measured`, no second target and no retry. `failure-output = "immediate-final"`
# (cmux-tui/.config/nextest.toml `[profile.ci]`, the `failure-output` line) prints each failure once when it fails
# and once in the closing list, so a one-test run prints four lines:
#   cd cmux-tui && cargo nextest run -p acpmux --lib --profile ci --no-fail-fast -E "test(help_examples)"
# The duplication is SYMMETRIC -- the name line and its `test result:` summary are both printed twice -- which is
# why this parser counts name lines and sums totals: 2 name lines against 1 + 1 reported balances exactly. Deduping
# the names by test name while still summing the totals would compare 1 name against a total of 2 and refuse this
# run as a failure no parser names, so the dedupe breaks on the very shape it was meant to handle.
ONE_TEST_PRINTED_TWICE = [
    "test cli::help_examples::tests::every_visible_command_has_an_about_line_and_examples ... FAILED",
    "test result: FAILED. 0 passed; 1 failed; 0 ignored; 0 measured; 6970 filtered out; finished in 0.00s",
    "test cli::help_examples::tests::every_visible_command_has_an_about_line_and_examples ... FAILED",
    "test result: FAILED. 0 passed; 1 failed; 0 ignored; 0 measured; 6970 filtered out; finished in 0.00s",
    "error: test run failed",
]
NEXTEST_IMMEDIATE_FINAL = ["    Starting 6872 tests across 1 binary",
                          "        FAIL [ 107.440s] acpmux gauges::tests::rate_is_per_second",
                          "--- STDERR:              acpmux gauges::tests::rate_is_per_second ---",
                          "thread 'gauges::tests::rate_is_per_second' (48474) panicked at gauges.rs:91:9:",
                          "        FAIL [ 107.440s] acpmux gauges::tests::rate_is_per_second",
                          "------------",
                          "     Summary [ 450.123s] 6872 tests run: 6867 passed, 5 failed, 77 skipped"]


class EveryRustStepShapeIsNamed(unittest.TestCase):
    """Which shape each Rust fixture is, and that the tally reads names per line rather than deduplicating them by
    test name across the step. Detector: `tests/test_test_reds.py` `EveryRustStepShapeIsNamed`, beside
    `SeveralSummariesInOneStepAreOneTally` (the summing rule) and `CargoBinariesPrintTheirSummary` (a cut-short
    run)."""

    def test_one_targets_closing_failures_list_is_not_a_second_name(self):
        lines = ONE_TARGET_CLOSING_LIST
        self.assertEqual(reds.failed_names(reds.lines_of(log(*lines))), {"gauges::tests::rate_is_per_second"})
        self.assertEqual(sum(reds.failed_in(log(*lines)).values()), 1)  # printed twice, counted once
        self.assertEqual(reds.read(log(*lines)).unnamed, [])

    def test_two_targets_failing_the_same_test_path_are_two_failures(self):
        lines = SAME_PATH_IN_TWO_TARGETS
        # One name, two name lines, 1 + 1 reported: a dedupe by test name would refuse this step.
        self.assertEqual(reds.failed_names(reds.lines_of(log(*lines))), {"tests::smoke"})
        self.assertEqual(sum(reds.failed_in(log(*lines)).values()), 2)
        self.assertEqual(reds.read(log(*lines)).unnamed, [])

    def test_one_test_printed_twice_balances_its_duplicated_summary(self):
        lines = ONE_TEST_PRINTED_TWICE
        # Symmetric duplication: 2 name lines against 1 + 1 reported. A dedupe by test name would leave 1 against 2.
        self.assertEqual(len(reds.failed_names(reds.lines_of(log(*lines)))), 1)
        self.assertEqual(sum(reds.failed_in(log(*lines)).values()), 2)
        self.assertEqual(reds.unnamed_failures(reds.lines_of(log(*lines))), [])
        found = reds.read(log(*lines))
        self.assertEqual(found.unnamed, [])
        self.assertEqual(found.truncated, [])

    def test_nextest_immediate_final_is_read_by_no_pattern_here(self):
        lines = NEXTEST_IMMEDIATE_FINAL
        self.assertEqual(reds.failed_names(reds.lines_of(log(*lines))), set())
        self.assertEqual(reds.unnamed_failures(reds.lines_of(log(*lines))), [])
        self.assertEqual(reds.read(log(*lines)).unnamed, [])


# One bun invocation of test/a.test.ts: RESULTS printed in the run, the recap (`N tests failed:`) of RECAP titles, and
# bun's ` N fail` count.
def bun_invocation(results=(), recap=(), fail=None):
    out = ["bun test v1.3.0", "test/a.test.ts:"]
    for title in results:
        out += ["error: expect(received).toBe(expected)", f"(fail) {title} [1.00ms]"]
    if recap:
        out += [f"{len(recap)} test{'s' if len(recap) != 1 else ''} failed:", *(f"(fail) {t}" for t in recap)]
    return out + [" 0 pass", f" {len(results) if fail is None else fail} fail"]


class SubtestParamsKeepAnOffendersIdentity(unittest.TestCase):
    """cmuxterm-hq, 2026-11-22: main was red on `Skills tests / Skill policy tests` (tests/test_py39_names.py,
    `test_every_stdlib_name_3_9_lacks_is_read_behind_a_guard`, one assertEqual of every offender against []), and PRs
    that added new offenders (`tools/lane-gh-broker/test_state.py: sys.stdlib_module_names`, ...) read as the same red:
    one test name on both sides. hq's list-style lints now report each offender as its own subTest; this replays that
    run and holds the key: a subTest's message and parameters are part of a unittest failure's identity, so a new
    offender inside a test the base already fails is a new failing item (hq docs/handbook/excuse-key-drops-identity.md,
    "A test that holds many findings")."""

    TEST = "test_every_stdlib_name_3_9_lacks_is_read_behind_a_guard (__main__.UnderPython39.test_every_stdlib_name_3_9_lacks_is_read_behind_a_guard)"
    OLD = "tools/fleet-reconcilers/test_hold_fences.py"
    NEW = "tools/lane-gh-broker/test_state.py"

    def run_log(self, *paths):
        lines = [*step("python3 tests/test_py39_names.py -v")]
        for path in paths:
            lines += ["=" * 70, f"FAIL: {self.TEST} (path='{path}')", "-" * 70,
                      "Traceback (most recent call last):",
                      '  File "/w/tests/test_py39_names.py", line 690, in test_every_stdlib_name_3_9_lacks_is_read_behind_a_guard',
                      "    self.fail(...)",
                      f"AssertionError: Python 3.9 lacks these names and nothing guards the read: {path}:1: tomllib"]
        lines += ["-" * 70, "Ran 9 tests in 12.000s", f"FAILED (failures={len(paths)})",
                  "##[error]Process completed with exit code 1."]
        return log(*lines)

    def test_each_subtest_is_its_own_failing_test(self):
        found = reds.read(self.run_log(self.OLD, self.NEW))
        self.assertEqual(found.failed, {f"{self.TEST} (path='{self.OLD}')", f"{self.TEST} (path='{self.NEW}')"})
        self.assertEqual(found.truncated, [])
        self.assertEqual(reds.failed_names([f"FAIL: {self.TEST} [msg only]"]), {f"{self.TEST} [msg only]"})
        self.assertEqual(reds.failed_names([f"FAIL: {self.TEST} [m] (n=1)  "]), {f"{self.TEST} [m] (n=1)"})
        self.assertEqual(reds.failed_names([f"FAIL: {self.TEST}"]), {self.TEST})

    def test_a_new_offender_in_a_test_the_base_fails_is_refused(self):
        verdict = reds.classify(self.run_log(self.OLD, self.NEW), self.run_log(self.OLD), "Skill policy tests")
        self.assertTrue(verdict.own, verdict.reasons)
        self.assertIn(f"(path='{self.NEW}')", verdict.reasons[0])
        self.assertEqual(verdict.shared, [f"{self.TEST} (path='{self.OLD}')"])

    def test_the_base_offender_alone_is_excused(self):
        verdict = reds.classify(self.run_log(self.OLD), self.run_log(self.OLD), "Skill policy tests")
        self.assertFalse(verdict.own, verdict.reasons)

    def test_a_fixed_offender_does_not_excuse_a_new_one(self):
        # The count alone was not enough: the base's offender fixed and a new one added is one failure on each side.
        verdict = reds.classify(self.run_log(self.NEW), self.run_log(self.OLD), "Skill policy tests")
        self.assertTrue(verdict.own, verdict.reasons)


class UnnamedFailuresAreReadOnceForEveryConsumer(unittest.TestCase):
    """#41222's review, earlier F1: "Move the refusal into the shared path every consumer goes through ... Cover each
    entry point (classify, read, expand_job)". read() records a failure no parser names (Result.unnamed) and calls
    its per-test results not whole, so classify, classify_any, judge()'s read_head and next_batch's expand_job all
    refuse it from the one reading."""

    CARGO = ["running 2 tests", "test tests::reconnects ... FAILED", "test src/lib.rs - parse (line 3) ... FAILED",
             "test result: FAILED. 0 passed; 2 failed; 0 ignored; 0 measured; 0 filtered out; finished in 0.01s"]

    def test_read_says_the_results_are_not_whole(self):
        found = reds.read(log(*self.CARGO))
        self.assertEqual(found.unnamed, [self.CARGO[-1]])
        self.assertTrue(any("more failing tests than it names" in why for why in found.truncated), found.truncated)
        named = [line for line in self.CARGO if "src/lib.rs" not in line]
        named[-1] = named[-1].replace("2 failed", "1 failed")
        self.assertEqual((reds.read(log(*named)).unnamed, reds.read(log(*named)).truncated), ([], []))

    def test_classify_calls_it_the_heads_own_whatever_the_base(self):
        verdict = reds.classify(log(*self.CARGO), log(*self.CARGO), "cmux-next rust tests")
        self.assertTrue(verdict.own)
        self.assertIn("more failing tests than it names", "; ".join(verdict.reasons))
        verdict = reds.classify_any(log(*self.CARGO), [("base run 1", log(*self.CARGO)),
                                                      ("base run 2", log(*self.CARGO))], "cmux-next rust tests")
        self.assertTrue(verdict.own)

    def test_bun_is_read_by_the_same_reading(self):
        lines = bun_invocation(results=["a > one"], fail=2)
        self.assertEqual(reds.read(log(*lines)).unnamed, [" 2 fail"])
        self.assertTrue(reds.classify(log(*lines), log(*lines), "web tests").own)


def cargo_run(failed, nested, total=None, listed=None):
    """A cargo test binary's run as libtest prints it (shaped after cmux run 45048355800's `acpmux tests (lib,
    hub_integration)`): FAILED lines, a `failures:` section whose test `nested` printed a whole nested libtest run in
    its captured stdout (a test that re-execs its own binary with a filter), the closing list, and the summary."""
    lines = ["     Running unittests src/lib.rs (target/debug/deps/acpmux-02edcd1085c33921)", "",
             f"running {len(failed) + 2} tests", "test a::passes ... ok"]
    lines += [f"test {name} ... FAILED" for name in failed] + ["test z::passes ... ok", "", "failures:", ""]
    for name in failed:
        lines += [f"---- {name} stdout ----", "", f"thread '{name}' (816903) panicked at src/lib.rs:888:9:"]
        if name == nested:
            lines += ["", "running 1 test", "test other::child_only ... FAILED", "",
                      "failures:", "", "failures:", "    other::child_only", "",
                      "test result: FAILED. 0 passed; 1 failed; 0 ignored; 0 measured; 6881 filtered out; "
                      "finished in 0.01s", "", "", "",
                      f"thread '{name}' (816915) panicked at src/lib.rs:948:82:"]
        lines += ["note: run with `RUST_BACKTRACE=1` environment variable to display a backtrace", ""]
    lines += ["", "failures:"] + [f"    {name}" for name in sorted(listed or failed)] + [""]
    lines += [f"test result: FAILED. 6795 passed; {len(failed) if total is None else total} failed; 76 ignored; "
              "0 measured; 0 filtered out; finished in 416.77s", "",
              "error: test failed, to rerun pass `-p acpmux --lib`"]
    return lines


class NestedCargoOutputIsTheTestsOwn(unittest.TestCase):
    """2026-11-22, cmux run 45048355800: `acpmux tests (lib, hub_integration)` was refused as "its log reports more
    failing tests than it names (test result: FAILED. 6795 passed; 11 failed; ...)" while base had the same reds.
    linux_sandbox::bwrap::tests::real_second_home_mount_hides_denied_names re-execs its own binary, and the nested
    run it printed in its captured stdout (`test ... FAILED`, `test result: FAILED. 0 passed; 1 failed`) was read as
    the job's: the nested summary took the cargo count, the real one was compared against nothing. The failures are
    the outer run's `test NAME ... FAILED` lines, counted against its own last summary (cargo_captured)."""

    OUTER = ["cli::help_examples::tests::every_visible_command_has_an_about_line_and_examples",
             "linux_sandbox::bwrap::tests::real_second_home_mount_hides_denied_names",
             "protocol::tests::protocol_ir_is_current"]
    NESTED = "linux_sandbox::bwrap::tests::real_second_home_mount_hides_denied_names"

    def test_the_excuse_names_exactly_the_outer_failures_and_the_counts_agree(self):
        lines = cargo_run(self.OUTER, self.NESTED)
        found = reds.read(log(*lines))
        self.assertEqual(found.failed, set(self.OUTER))  # never the child's other::child_only
        self.assertEqual((found.unnamed, found.truncated), ([], []))
        self.assertEqual(reds.failed_in(log(*lines)), Counter({name: 1 for name in self.OUTER}))
        self.assertEqual(reds.unnamed_failures(lines), [])
        verdict = reds.classify(log(*lines), log(*cargo_run(self.OUTER, self.NESTED)), "acpmux tests (lib)")
        self.assertFalse(verdict.own, verdict.reasons)
        self.assertEqual(verdict.shared, sorted(self.OUTER))

    def test_the_real_log_reads_no_unnamed_summary(self):
        # The real job log's three cargo runs (the lib's, and the two `retry ... alone` runs), trimmed.
        text = (FIXTURES / "cargo-nested-run-45048355800.log").read_text()
        found = reds.read(text)
        self.assertEqual((found.unnamed, found.truncated), ([], []))
        self.assertNotIn("other::child_only", found.failed)
        self.assertEqual(reds.failed_in(text)[self.NESTED], 3)  # once per run, never its nested line too

    def test_a_summary_counting_more_than_the_outer_run_named_still_refuses(self):
        lines = cargo_run(self.OUTER, self.NESTED, total=4)
        found = reds.read(log(*lines))
        self.assertEqual(found.unnamed, [lines[-3]])
        self.assertTrue(reds.classify(log(*lines), log(*lines), "acpmux tests (lib)").own)

    def test_a_closing_list_the_failed_lines_disagree_with_hides_nothing(self):
        # A failed test with no `test NAME ... FAILED` line of its own: the list names it, so no summary is the
        # outer run's own and its captured output is not hidden. Its count is named by the closing list itself
        # (#50988: a cargo summary counts the names in its closing `failures:` list).
        lines = cargo_run(self.OUTER, self.NESTED, total=4, listed=self.OUTER + ["tests::printed_no_failed_line"])
        hidden = reds.cargo_captured(lines)
        self.assertFalse(any(lines[n].startswith("---- ") for n in hidden), [lines[n] for n in hidden])
        self.assertEqual(reds.read(log(*lines)).unnamed, [])


class BunCountsTheIdentitiesItKeeps(unittest.TestCase):
    """#41222's review F1 (test_reds.py:508): "Two identical `(fail)` recap entries followed by `2 fail` produce one
    identity because `read_bun` deduplicates them, but `recap == 2` prevents an unnamed marker." The count is set
    against the failures read_bun keeps, never the recap's lines. And at 6719ba22: "Count identities with
    multiplicity: a name failing twice is 2." A recap title counts as often as the recap lists it, less the results
    of its run that named it."""

    def unnamed(self, lines):
        return reds.unnamed_failures(lines)

    def test_two_recap_lines_of_one_title_are_two_failures_of_it(self):
        lines = bun_invocation(recap=["a > one", "a > one"], fail=2)
        found = reds.Result()
        reds.read_bun(lines, found)
        self.assertEqual(found.counts, Counter({"a > one": 2}))
        self.assertEqual(self.unnamed(lines), [])
        self.assertEqual(reds.read(log(*lines)).truncated, [])
        # A count above what the recap names is still unnamed.
        self.assertEqual(self.unnamed(bun_invocation(recap=["a > one", "a > one"], fail=3)), [" 3 fail"])

    def test_a_recap_that_repeats_the_results_names_them_once_each(self):
        for lines, counts in (
                (bun_invocation(results=["a > one", "a > two"], recap=["a > one", "a > two"]),
                 {"test/a.test.ts > a > one": 1, "test/a.test.ts > a > two": 1}),
                (bun_invocation(results=["a > one", "a > one"], recap=["a > one", "a > one"]),
                 {"test/a.test.ts > a > one": 2}),
                (bun_invocation(results=["a > one"], recap=["a > one", "a > two"], fail=2),
                 {"test/a.test.ts > a > one": 1, "a > two": 1}),
                (bun_invocation(recap=["a > one", "a > two"], fail=2), {"a > one": 1, "a > two": 1})):
            with self.subTest(lines=lines):
                found = reds.Result()
                reds.read_bun(lines, found)
                self.assertEqual(found.counts, Counter(counts))
                self.assertEqual(self.unnamed(lines), [])



class RetryDropsEveryKindOfItsAttempt(unittest.TestCase):
    """#41329's review F1: "recap_failures() records bare titles, but retry cleanup removes only file-prefixed
    identities. Two attempts that each recap `a > one` count it twice ... Class: a retry merge that drops only one of
    an attempt's record kinds." And its follow-up F1 (test_reds.py:737): "retry cleanup removes only `file > title`
    failures, while recap failures are stored as bare titles, so a superseded first run stays charged after a passing
    retry. Store every failure, recap or named, under one identity that carries its file and attempt, and drop by
    attempt." Each kind read_bun keeps goes with its attempt (BunAttempt): named failures, counts, diagnostics,
    passes, ` N fail` markers, recap-only titles, an unhandled error named before its file's header, and whether the
    attempt named anything at all."""

    RETRY = "--- retry, alone ---"

    def read(self, *lines):
        found = reds.Result()
        reds.read_bun(list(lines), found)
        return found

    def test_recap_only_titles_of_the_superseded_attempt_go(self):
        attempt = bun_invocation(recap=["a > one"], fail=1)
        found = self.read(*attempt, self.RETRY, *attempt)
        self.assertEqual((found.counts, found.unnamed), (Counter({"a > one": 1}), []))

    def test_a_superseded_recap_failure_is_not_charged_after_a_passing_retry(self):
        found = self.read(*bun_invocation(recap=["a > one"], fail=1), self.RETRY, *bun_invocation())
        self.assertEqual((found.failed, found.counts, found.unnamed), (set(), Counter(), []))
        self.assertEqual(found.records, [])

    def test_an_unhandled_error_before_the_files_header_goes_with_its_attempt(self):
        first = ["bun test v1.3.0", "# Unhandled error between tests", "-------------------------------",
                 "error: listen EADDRINUSE", "-------------------------------", "test/a.test.ts:",
                 "error: expect(received).toBe(expected)", "(fail) a > one [1.00ms]", " 0 pass", " 2 fail"]
        retry = bun_invocation(results=["a > one"])
        self.assertIn("unhandled error: listen EADDRINUSE", self.read(*first).failed)
        found = self.read(*first, self.RETRY, *retry)
        self.assertEqual((found.failed, found.unnamed), ({"test/a.test.ts > a > one"}, []))

    def test_a_superseded_attempts_named_failure_never_names_the_retry(self):
        # The retry failed with nothing named (no `(fail)`, ` 0 fail`): the wrapper's `FAIL file` line is unnamed,
        # whatever the superseded attempt named.
        lines = [*bun_invocation(results=["a > one"]), self.RETRY, "bun test v1.3.0", "test/a.test.ts:",
                 "error: Cannot find module './gone'", " 0 pass", " 0 fail", "FAIL test/a.test.ts (limit 120s)"]
        self.assertEqual(reds.unnamed_failures(lines), ["FAIL test/a.test.ts (limit 120s)"])

    def test_every_record_carries_its_step_and_attempt(self):
        found = reds.read(log(*step("bun test a"), *bun_invocation(results=["a > one"]),
                              "##[error]Process completed with exit code 1.",
                              *step("bun test b"), *bun_invocation(recap=["b > two"], fail=2),
                              "##[error]Process completed with exit code 1."))
        self.assertEqual(found.records, [(1, 1, "failed", "test/a.test.ts > a > one"), (2, 1, "failed", "b > two"),
                                         (2, 1, "unnamed", " 2 fail")])


class BunStateStaysInItsStep(unittest.TestCase):
    """#41329's review follow-up F2 (test_reds.py:751): "a `(fail)` from a passing step sets the global any_named,
    which hides a later failed step's fallback `FAIL file` markers, so an unnamed failed file goes missing from
    `unnamed`. Keep that state per step or invocation, not global." A step that passed is read by no reader
    (red_lines); here a failed step's named failure must not name another failed step's file either."""

    def test_a_named_failure_in_one_failed_step_never_names_anothers_fail_file(self):
        named = [*step("bun test a"), *bun_invocation(results=["a > one"]),
                 "##[error]Process completed with exit code 1."]
        unnamed = [*step("bash scripts/run-webviews-tests.sh"), "FAIL test/b.test.ts (exit 1)",
                   "##[error]Process completed with exit code 1."]
        found = reds.read(log(*named, *unnamed))
        self.assertEqual(found.unnamed, ["FAIL test/b.test.ts (exit 1)"])
        unnamed_list: list = []
        reds.failed_in(log(*named, *unnamed), unnamed_list)
        self.assertEqual(unnamed_list, ["FAIL test/b.test.ts (exit 1)"])


class PassingStepsPrintNoUnnamedFailure(unittest.TestCase):
    """#41244's review F1: "read_bun keeps unnamed markers from passing steps, so a passing negative-case step printing
    "(fail)" and "2 fail" makes judge() refuse an unrelated inherited red." A step that passed (passed_steps) prints no
    red's marker."""

    def test_a_passing_steps_bun_count_is_not_unnamed(self):
        passing = ["##[group]Run bun test test/negative.test.ts", "shell: /usr/bin/bash -e {0}", "##[endgroup]",
                   *bun_invocation(results=["a > one"], fail=2)]
        failing = ["##[group]Run cargo test", "shell: /usr/bin/bash -e {0}", "##[endgroup]",
                   "test tests::reconnects ... FAILED",
                   "test result: FAILED. 0 passed; 1 failed; 0 ignored; 0 measured; 0 filtered out",
                   "##[error]Process completed with exit code 101."]
        found = reds.read(log(*passing, *failing))
        self.assertEqual((found.unnamed, found.truncated), ([], []))
        # Printed by the failed step, the same count is the red's own.
        found = reds.read(log(*failing[:3], *bun_invocation(results=["a > one"], fail=2), *failing[3:]))
        self.assertEqual(found.unnamed, [" 2 fail"])



class NoReaderSeesAPassingStepsLines(unittest.TestCase):
    """#41244's review F1: "parse_log() hands every line to read_bun() before the passing-step filter, so a Bun
    Result.unnamed marker from a passing step (one `(fail)` plus `2 fail`) marks the whole job truncated, and
    read_head() can then refuse an unrelated red. Apply the step filter before every reader, not inside each one.
    Fixture: a passing Bun step with those markers next to a failing step." parse_log filters the lines once
    (red_lines); failed_tests' callers read the same source."""

    PASSING = ["##[group]Run bun test test/negative.test.ts", "shell: /usr/bin/bash -e {0}", "##[endgroup]",
               *bun_invocation(results=["a > one"], fail=2)]
    FAILING = ["##[group]Run cargo test", "shell: /usr/bin/bash -e {0}", "##[endgroup]",
               "test tests::reconnects ... FAILED",
               "test result: FAILED. 0 passed; 1 failed; 0 ignored; 0 measured; 0 filtered out",
               "##[error]Process completed with exit code 101."]

    def test_a_passing_bun_steps_fail_and_count_are_no_readers(self):
        job = log(*self.PASSING, *self.FAILING)
        found = reds.read(job)
        self.assertEqual((found.failed, found.unnamed, found.truncated), ({"tests::reconnects"}, [], []))
        unnamed: list = []
        self.assertEqual(reds.failed_tests(reds.red_lines(job), unnamed), Counter({"tests::reconnects": 1}))
        self.assertEqual(unnamed, [])
        # A base that fails only the cargo test fails the same way: the passing step's `(fail)` is no new failure.
        base = log(*self.FAILING)
        verdict = reds.classify(job, base, "web / tests")
        self.assertFalse(verdict.own, verdict.reasons)

    def test_a_passing_steps_named_bun_failure_does_not_hide_a_failing_steps_unnamed_one(self):
        # The wrapper's `FAIL file` with no bun line naming a failure is unnamed; a `(fail)` a passing step printed
        # named nothing of this red, so it is still unnamed.
        failing = ["##[group]Run bash scripts/run-webviews-tests.sh", "shell: /usr/bin/bash -e {0}", "##[endgroup]",
                   "FAIL test/b.test.ts (exit 1)", "##[error]Process completed with exit code 1."]
        found = reds.read(log(*self.PASSING, *failing))
        self.assertEqual(found.unnamed, ["FAIL test/b.test.ts (exit 1)"])
        self.assertEqual(found.failed, set())


class BunRetrySupersedesItsCount(unittest.TestCase):
    """#41222's review F2 (test_reds.py:493): "The wrapper retry resets counters but retains earlier unnamed markers in
    `found`. ... Apply the same final-attempt rule to unnamed markers". The attempt run-webviews-tests.sh ran again
    alone is dropped with its count, as read_bun drops its failures."""

    def test_a_fully_named_retry_supersedes_an_unnamed_first_attempt(self):
        lines = bun_invocation(results=["a > one"], fail=2) + ["--- retry, alone ---"] + bun_invocation(results=["a > one"])
        self.assertEqual(reds.unnamed_failures(lines), [])
        found = reds.read(log(*lines))
        self.assertEqual((found.unnamed, found.truncated, found.failed), ([], [], {"test/a.test.ts > a > one"}))

    def test_an_unnamed_retry_is_still_unnamed(self):
        lines = bun_invocation(results=["a > one"]) + ["--- retry, alone ---"] + bun_invocation(results=["a > one"], fail=2)
        self.assertEqual(reds.unnamed_failures(lines), [" 2 fail"])

    def test_another_files_unnamed_run_is_kept(self):
        other = [line.replace("test/a.test.ts", "test/b.test.ts") for line in bun_invocation(results=["b > x"], fail=2)]
        lines = other + bun_invocation(results=["a > one"], fail=2) + ["--- retry, alone ---"] + bun_invocation(results=["a > one"])
        self.assertEqual(reds.unnamed_failures(lines), [" 2 fail"])


class GalleryHealth(unittest.TestCase):
    """Gallery health's broken and over-budget states, judged per state against the same states rendered on the base
    (gallery-health.yml): the base entries that held SHIP'd webview PRs (streaming-text#jump-during-stream over budget,
    narrow#model-menu and model-picker#many-harnesses never reaching their state) are warnings, nothing else is."""

    # Base run 40777215289 (feat-cmux-next 4e1a84f9), shards 0, 2 and 3.
    BASE = health(fresh=[("agent-pane.empty-state#search", WAIT), ("agent-pane.narrow#model-menu", WAIT),
                         ("agent-pane.model-picker#many-harnesses", WAIT)],
                  slow=[("agent-pane.streaming-text#jump-during-stream", 17342, 2000)])

    def test_states_broken_the_same_way_on_the_base_are_the_bases(self):
        head = health(fresh=[("agent-pane.narrow#model-menu", WAIT)],
                      slow=[("agent-pane.streaming-text#jump-during-stream", 16890, 2000)])
        verdict = reds.gallery_classify(head, self.BASE, "feat-cmux-next 4e1a84f9")
        self.assertFalse(verdict.own, verdict.reasons)
        self.assertEqual(verdict.shared, ["agent-pane.narrow#model-menu: " + WAIT.replace("5000", "#"),
                                          "agent-pane.streaming-text#jump-during-stream: over its ready-time budget"])

    def test_a_state_the_allowlist_names_on_the_base_counts_as_broken_there(self):
        verdict = reds.gallery_classify(health(fresh=[("a.b#c", WAIT)]), health(known=[("a.b#c", WAIT)]))
        self.assertFalse(verdict.own, verdict.reasons)

    def test_a_state_the_base_renders_is_the_heads_own(self):
        head = health(fresh=[("agent-pane.narrow#model-menu", WAIT), ("agent-pane.composer#new", WAIT)])
        verdict = reds.gallery_classify(head, self.BASE)
        self.assertTrue(verdict.own)
        self.assertIn("agent-pane.composer#new", verdict.reasons[0])
        self.assertNotIn("narrow", verdict.reasons[0])

    def test_a_state_broken_another_way_on_the_base_is_the_heads_own(self):
        # The base reaches the state slowly; the head never reaches it: another red.
        base = health(slow=[("a.b#c", 4000, 2000)])
        self.assertTrue(reds.gallery_classify(health(fresh=[("a.b#c", WAIT)]), base).own)
        self.assertTrue(reds.gallery_classify(health(slow=[("a.b#c", 4000, 2000)]), health(fresh=[("a.b#c", WAIT)])).own)
        thrown = health(fresh=[("a.b#c", "play threw: no tray")])
        self.assertTrue(reds.gallery_classify(thrown, health(fresh=[("a.b#c", "play threw: no rows")])).own)
        # Any budget miss is the same red, however far over; the numbers in a reason are not its kind.
        self.assertFalse(reds.gallery_classify(health(slow=[("a.b#c", 9000, 2000)]), base).own)
        within = health(fresh=[("a.b#c", "play: waitFor did not hold within 3000 ms")])
        self.assertFalse(reds.gallery_classify(within, health(fresh=[("a.b#c", WAIT)])).own)

    def test_a_state_past_its_shift_baseline_is_red_and_the_base_can_share_it(self):
        shifted = [{"state": "agent-pane.tool-expand#bottom", "score": 0.02, "baseline": 0, "moves": []}]
        head = health(shifted=shifted)
        self.assertTrue(reds.gallery_classify(head, health()).own)
        self.assertFalse(reds.gallery_classify(head, health(shifted=shifted)).own)
        self.assertEqual(reds.gallery_entries(head), ["agent-pane.tool-expand"])
        # A base checker from before the shift gate wrote no `shifted` list: it still reads as whole.
        self.assertIsNone(reds.gallery_classify(health(), health()))

    def test_a_geometry_break_is_red_per_violation_and_the_base_can_share_it(self):
        broke = [{"state": "agent-pane.transcript#worked", "violations": [{"rule": "icon-column", "key": "icon-column:row r1", "detail": "x"}]}]
        head = health(geometry=broke)
        self.assertTrue(reds.gallery_classify(head, health()).own)
        self.assertFalse(reds.gallery_classify(head, health(geometry=broke)).own)
        other = [{"state": "agent-pane.transcript#worked", "violations": [{"rule": "icon-column", "key": "icon-column:row r2", "detail": "x"}]}]
        self.assertTrue(reds.gallery_classify(head, health(geometry=other)).own)

    def test_a_crashed_render_is_never_the_bases(self):
        crashed = health(fresh=[("a.b#c", "did not render: page.goto: Target crashed")])
        verdict = reds.gallery_classify(crashed, crashed)
        self.assertTrue(verdict.own)
        self.assertIn("crashed", verdict.reasons[0])

    def test_a_cut_short_or_unreadable_head_is_never_the_bases(self):
        for head in (None, "", "{not json", json.dumps({"error": "gallery health could not render: browser launch"}),
                     json.dumps({"fresh": []})):
            with self.subTest(head=head):
                verdict = reds.gallery_classify(head, self.BASE)
                self.assertTrue(verdict.own)
                self.assertIn("per-state results are not whole", verdict.reasons[0])

    def test_no_base_or_a_cut_short_base_excuses_nothing(self):
        head = health(fresh=[("agent-pane.narrow#model-menu", WAIT)])
        for base in (None, "", json.dumps({"error": "gallery health could not render: browser launch"})):
            with self.subTest(base=base):
                verdict = reds.gallery_classify(head, base)
                self.assertTrue(verdict.own)
                self.assertIn("no whole base result", verdict.reasons[-1])

    def test_a_head_with_nothing_red_is_not_a_gallery_red(self):
        self.assertIsNone(reds.gallery_classify(health(known=[("a.b#c", WAIT)]), None))

    def test_the_entries_to_replay_are_the_heads_red_entries(self):
        head = health(fresh=[("agent-pane.narrow#model-menu", WAIT), ("agent-pane.narrow#effort", WAIT)],
                      slow=[("agent-pane.streaming-text#jump-during-stream", 17342, 2000)], known=[("x.y#z", WAIT)])
        self.assertEqual(reds.gallery_entries(head), ["agent-pane.narrow", "agent-pane.streaming-text"])

    def test_a_state_red_in_any_base_render_is_the_bases(self):
        head = health(shifted=[{"state": "a.b#c", "score": 0.08, "limit": 0.05}])
        self.assertTrue(reds.gallery_classify(head, [health(), health()]).own)
        self.assertFalse(reds.gallery_classify(head, [health(), health(shifted=[{"state": "a.b#c"}])]).own)
        # Any base render with no verdict leaves nothing excused.
        self.assertTrue(reds.gallery_classify(head, [health(shifted=[{"state": "a.b#c"}]), None]).own)

    def test_the_base_replays_only_the_heads_red_states(self):
        # Replaying whole entries re-rendered 1,308 cases for one shard's ~40 red states and ran past the job's timeout.
        head = health(fresh=[("agent-pane.narrow#model-menu", WAIT), ("agent-pane.narrow#effort", WAIT)],
                      slow=[("agent-pane.streaming-text#jump-during-stream", 17342, 2000)], known=[("x.y#z", WAIT)])
        self.assertEqual(reds.gallery_states(head), ["agent-pane.narrow#effort", "agent-pane.narrow#model-menu",
                                                     "agent-pane.streaming-text#jump-during-stream"])

    def test_the_command_line_warns_on_base_reds_and_fails_on_its_own(self):
        with tempfile.TemporaryDirectory() as tmp:
            head, base = Path(tmp, "head.json"), Path(tmp, "base.json")
            base.write_text(self.BASE)
            run = lambda *args: subprocess.run([sys.executable, str(ROOT / "scripts/ci/test_reds.py"), "gallery",
                                                "--head", str(head), *args], capture_output=True, text=True)
            head.write_text(health(fresh=[("agent-pane.narrow#model-menu", WAIT)]))
            found = run("--entries")
            self.assertEqual((found.returncode, found.stdout.strip()), (0, "agent-pane.narrow"))
            found = run("--states")
            self.assertEqual((found.returncode, found.stdout.strip()), (0, "agent-pane.narrow#model-menu"))
            found = run("--base", str(base), "--annotate")
            self.assertEqual(found.returncode, 0, found.stdout + found.stderr)
            self.assertIn("::warning title=gallery health: base red::agent-pane.narrow#model-menu", found.stdout)
            head.write_text(health(fresh=[("agent-pane.composer#new", WAIT)]))
            found = run("--base", str(base), "--annotate")
            self.assertEqual(found.returncode, 1)
            self.assertIn("::error title=gallery health::", found.stdout)
            # A crash needs no replay: it is the head's whatever the base shows.
            head.write_text(health(fresh=[("a.b#c", "did not render: Target crashed")]))
            self.assertEqual(run("--entries").returncode, 1)
            self.assertEqual(run("--states").returncode, 1)
            head.write_text(health())
            self.assertEqual(run("--entries").returncode, 2)
            head.unlink()
            self.assertEqual(run("--base", str(base)).returncode, 1)


class Demangle(unittest.TestCase):
    def test_a_word_substituted_test_name(self):
        self.assertEqual(reds.demangle_test("$s16CmuxNextAppTests015HomeTypeToFocusD0V05aPaneh19ShortcutFromAnotherI21"
                                            "ThenTypingFillsTheBoxyyAC9ContainerOYaKFTQ0_"),
                         ("HomeTypeToFocusTests", "aPaneFocusShortcutFromAnotherPaneThenTypingFillsTheBox"))

    def test_a_literal_test_name(self):
        self.assertEqual(reds.demangle_test("$s16CmuxNextAppTests015HomeChiefRosterD0V35noSegmentedControlFloatsOver"
                                            "TheChatyyF"), ("HomeChiefRosterTests", "noSegmentedControlFloatsOverTheChat"))

    def test_a_frame_outside_a_tests_module_is_not_a_test(self):
        self.assertIsNone(reds.demangle_test("$s12CmuxNextHome0C12FirstRunViewC12applySpacing"))



def web_job(*files, summary=True):
    """A webview test job log (run-webviews-tests.sh): each file is (name, [(test, error, line) or (test, None)])."""
    lines = []
    for name, tests in files:
        lines.append(f"##[group]FAIL {name}")
        lines.append("--- first run: FAIL ---")
        for test, *rest in tests:
            error, at = (rest + [None, None])[:2]
            if error:
                lines += [f"error: {error}", "", f"      at <anonymous> (/home/runner/_work/cmux/cmux/webviews/{name}:{at}:22)"]
            lines.append(f"(fail) {test} [12.00ms]")
        lines.append("##[endgroup]")
    lines.append(f"### webviews tests: 295 files, {len(files)} failed or timed out")
    if summary:
        lines += [f"FAIL {name} (limit 120s)" for name, _ in files]
    return log(*lines)


def replay(charged=(), shared=()):
    """react-apps-base-check's log: guards_new_reds.py's verdicts on the head's reds replayed on the merge parent."""
    return log(*[f"##[error]{name}" for name in charged], *[f"##[warning]{name}" for name in shared],
               f"{len(charged)} webview test steps red on this change, {len(shared)} red on the base too, 0 flaky on the base, "
               "0 fixed")


CAPSULES = "test/agent-pane-no-capsules.test.ts"
CAPSULE_TEST = "agent pane page > rounds its controls as small-radius rects, not capsules"
CAPSULE_ERROR = "expect(received).toBe(expected)"


class WebviewTestsAcrossJobs(unittest.TestCase):
    """2026-10-29: agent-pane-no-capsules was red on feat-cmux-next as `react-apps-check (1)` and on a PR as
    `react-apps-base-check (4)`; a per-job comparison could never match the two names. A webview test is judged by its
    file, title and error across every job that ran it."""

    def test_a_replay_red_the_base_shares_in_another_shard_is_the_base(self):
        head_shard = web_job((CAPSULES, [(CAPSULE_TEST, CAPSULE_ERROR, 87)]))  # react-apps-check (3) on the head
        base_shard = web_job((CAPSULES, [(CAPSULE_TEST, CAPSULE_ERROR, 87)]))  # react-apps-check (1) on the base
        verdict = reds.classify_web([replay(charged=[f"{CAPSULES} > {CAPSULE_TEST}"]), head_shard], [base_shard],
                                    "react-apps-base-check (4)", "feat-cmux-next")
        self.assertFalse(verdict.own, verdict.reasons)
        self.assertEqual(verdict.shared, [f"{CAPSULES} > {CAPSULE_TEST}"])

    def test_the_same_test_failing_differently_on_the_base_is_its_own(self):
        head_shard = web_job((CAPSULES, [(CAPSULE_TEST, "expect(received).toEqual(expected)", 140)]))
        base_shard = web_job((CAPSULES, [(CAPSULE_TEST, CAPSULE_ERROR, 87)]))
        verdict = reds.classify_web([replay(charged=[f"{CAPSULES} > {CAPSULE_TEST}"]), head_shard], [base_shard])
        self.assertTrue(verdict.own)
        self.assertIn("fail differently", verdict.reasons[0])

    def test_a_test_only_the_head_fails_is_its_own_and_one_shared_test_excuses_nothing_else(self):
        other = "test/composer-footer-plain.test.ts"
        head_shard = web_job((CAPSULES, [(CAPSULE_TEST, CAPSULE_ERROR, 87)]), (other, [("rests flat", CAPSULE_ERROR, 9)]))
        base_shard = web_job((CAPSULES, [(CAPSULE_TEST, CAPSULE_ERROR, 87)]))
        verdict = reds.classify_web([replay(charged=[f"{CAPSULES} > {CAPSULE_TEST}", f"{other} > rests flat"]),
                                     head_shard], [base_shard])
        self.assertTrue(verdict.own)
        self.assertIn("composer-footer-plain", verdict.reasons[0])

    def test_a_head_shard_red_matches_the_base_in_another_shard(self):
        verdict = reds.classify_web([web_job((CAPSULES, [(CAPSULE_TEST, CAPSULE_ERROR, 87)]))],
                                    [web_job(("test/x.test.ts", [("x", "boom", 1)])),
                                     web_job((CAPSULES, [(CAPSULE_TEST, CAPSULE_ERROR, 87)]))])
        self.assertFalse(verdict.own, verdict.reasons)

    def test_an_error_read_on_one_side_only_or_a_timeout_or_no_base_is_its_own(self):
        named = f"{CAPSULES} > {CAPSULE_TEST}"
        no_error = web_job((CAPSULES, [(CAPSULE_TEST, None)]))
        with_error = web_job((CAPSULES, [(CAPSULE_TEST, CAPSULE_ERROR, 87)]))
        self.assertTrue(reds.classify_web([replay(charged=[named]), no_error], [with_error]).own)
        timed = log(f"##[group]TIMEOUT {CAPSULES}", "##[endgroup]", "### webviews tests: 1 files",
                    f"TIMEOUT {CAPSULES} (limit 120s)")
        verdict = reds.classify_web([timed], [timed])
        self.assertTrue(verdict.own)
        self.assertIn("timed out", verdict.reasons[0])
        self.assertTrue(reds.classify_web([with_error], []).own)
        self.assertTrue(reds.classify_web([with_error], [None]).own)
        self.assertTrue(reds.classify_web([None], [with_error]).own)

    def test_assertion_values_are_part_of_the_error(self):
        head = web_job((CAPSULES, [(CAPSULE_TEST, CAPSULE_ERROR + "\nExpected: 3\nReceived: 9", 87)]))
        base = web_job((CAPSULES, [(CAPSULE_TEST, CAPSULE_ERROR + "\nExpected: 3\nReceived: 4", 87)]))
        self.assertTrue(reds.classify_web([head], [base]).own)

    def test_an_unnamed_file_failure_needs_a_matching_error(self):
        def unloadable(error):
            return log(f"##[group]FAIL {CAPSULES}", f"error: {error}", "##[endgroup]",
                       "### webviews tests: 1 files, 1 failed or timed out", f"FAIL {CAPSULES} (limit 120s)")
        self.assertTrue(reds.classify_web([unloadable("missing export foo")],
                                          [unloadable("missing export bar")]).own)
        self.assertTrue(reds.classify_web([unloadable("")], [unloadable("")]).own)
        self.assertFalse(reds.classify_web([unloadable("missing export foo")],
                                           [unloadable("missing export foo")]).own)

    def test_crashes_and_cut_short_logs_are_never_shared(self):
        shared = web_job((CAPSULES, [(CAPSULE_TEST, CAPSULE_ERROR, 87)]))
        for broken in (shared + "\n2026-10-28T03:40:35Z Segmentation fault (core dumped)",
                       shared.split("### webviews tests:")[0],
                       shared.replace("##[endgroup]", "... output truncated; complete log retained ...\n##[endgroup]")):
            with self.subTest(log=broken):
                self.assertTrue(reds.classify_web([broken], [broken]).own)

    def test_replay_cannot_excuse_a_crashed_head_shard(self):
        head = web_job((CAPSULES, [(CAPSULE_TEST, CAPSULE_ERROR, 87)]))
        head += "\n2026-10-28T03:40:35Z oh no: Bun has crashed"
        verdict = reds.classify_web([replay(charged=[f"{CAPSULES} > {CAPSULE_TEST}"]), head], [head])
        self.assertTrue(verdict.own)

    def test_a_replay_names_only_its_head_rerun_and_final_verdict(self):
        # cmux#34111's replay (2): the merge parent timed out a file; the head re-run then passed one charged test.
        named, again = f"{CAPSULES} > {CAPSULE_TEST}", "test/composer-footer-plain.test.ts > rests flat"
        merge_parent = log("##[group]TIMEOUT test/transcript-toggle.test.ts", "##[endgroup]",
                           "### webviews tests: 1 files", "TIMEOUT test/transcript-toggle.test.ts (limit 120s)")
        text = "\n".join([merge_parent, replay(charged=[named, again]), log("re-running alone on the head:"),
                          web_job((CAPSULES, [(CAPSULE_TEST, CAPSULE_ERROR, 87)])),
                          replay(charged=[named], shared=[again])])
        found = reds.web_failures(text)
        self.assertEqual(found.charged, {named})
        self.assertEqual(found.timed_out, set())
        self.assertNotIn("transcript-toggle", "".join(reds.read(reds.web_head_part(text)).truncated))
        self.assertIn("transcript-toggle", "".join(reds.read(text).truncated))
        self.assertFalse(reds.classify_web_window(
            [text, web_job((CAPSULES, [(CAPSULE_TEST, CAPSULE_ERROR, 87)]))],
            iter([("base run 1", [web_job((CAPSULES, [(CAPSULE_TEST, CAPSULE_ERROR, 87)]))])])).own)
        # A replay with no head re-run holds no run of the head.
        self.assertEqual(reds.web_head_part("\n".join([merge_parent, replay(charged=[named])])), "")
        self.assertEqual(reds.web_failures("\n".join([merge_parent, replay(charged=[named])])).timed_out, set())

    def test_a_replay_cut_at_its_stop_compares_its_unknown_tests_with_the_base(self):
        # cmux#54692 (job 138764620789): the first replay stopped at CMUX_WEB_TEST_STOP_AT with 593 head reds it never
        # reached, deferred to the merge gate as `unknown`, and 0 charged. Their "base result unavailable" warnings are
        # no base verdict: each unknown test is compared with the base's runs, never cleared, and the head re-run's
        # flake alone never decides the replay.
        unknown, flake = f"{CAPSULES} > {CAPSULE_TEST}", "test/composer-footer-plain.test.ts > rests flat"

        def verdict(*names, kind):
            return log(*[f"webview test red step ({kind}): {name}" for name in names])

        def cut_replay(unknowns):
            first = log(*[f"##[warning]{name}" for name in [*unknowns, flake]],
                        "0 webview test steps red on this change, 0 red on the base too, 0 flaky on the base, 0 fixed")
            final = log(*[f"##[warning]{name}" for name in [*unknowns, flake]],
                        "0 webview test steps red on this change, 0 red on the base too, 1 flaky on the base, 0 fixed",
                        f"{len(unknowns)} webview test steps have no base result (deferred to the merge gate)")
            return "\n".join([first, verdict(*unknowns, kind="unknown"), log("re-running alone on the head:"),
                              web_job(("test/composer-footer-plain.test.ts", [("rests flat", "boom", 9)])),
                              final, verdict(flake, kind="flaky"), verdict(*unknowns, kind="unknown")])

        text = cut_replay([unknown])
        found = reds.web_failures(text)
        self.assertEqual(found.unknown, {unknown})
        self.assertNotIn(unknown, found.shared)
        self.assertEqual(found.charged, set())
        head = web_job((CAPSULES, [(CAPSULE_TEST, CAPSULE_ERROR, 87)]))
        same = [web_job((CAPSULES, [(CAPSULE_TEST, CAPSULE_ERROR, 87)]))]
        self.assertFalse(reds.classify_web_window([text, head], iter([("run 1", same)])).own)
        # The base passes it (its red is the change's), or fails it another way: the replay is the change's own.
        for base in ([web_job(("test/composer-footer-plain.test.ts", [("rests flat", "boom", 9)]))],
                     [web_job((CAPSULES, [(CAPSULE_TEST, "expect(received).toEqual(expected)", 140)]))]):
            with self.subTest(base=base[0][-80:]):
                judged = reds.classify_web_window([text, head], iter([("run 1", base)]))
                self.assertTrue(judged.own)
                self.assertIn("agent-pane-no-capsules", " ".join(judged.reasons))
        # A head shard log that never printed the unknown test's error is no match either.
        self.assertTrue(reds.classify_web_window([text, web_job((CAPSULES, [(CAPSULE_TEST, None)]))],
                                                 iter([("run 1", same)])).own)

    def test_a_replay_compares_only_what_its_final_verdict_charged_in_a_shared_file(self):
        # Review F2 on #38380: the head failed A and B in one file; the final verdict charged A only (B passed alone).
        # B is not compared, so the base failing A alone excuses the replay; an unnamed diagnostic there still counts.
        a, b = f"{CAPSULES} > {CAPSULE_TEST}", f"{CAPSULES} > rests flat"
        head = web_job((CAPSULES, [(CAPSULE_TEST, CAPSULE_ERROR, 87), ("rests flat", "boom", 9)]))
        text = "\n".join([replay(charged=[a, b]), log("re-running alone on the head:"),
                          web_job((CAPSULES, [(CAPSULE_TEST, CAPSULE_ERROR, 87)])), replay(charged=[a], shared=[b])])
        base = [web_job((CAPSULES, [(CAPSULE_TEST, CAPSULE_ERROR, 87)]))]
        self.assertFalse(reds.classify_web_window([text, head], iter([("run 1", base)])).own)
        self.assertFalse(reds.classify_web([text, head], base).own)
        unhandled = head.replace("### webviews tests:", f"##[group]FAIL {CAPSULES}\nerror: thrown outside a test\n"
                                 "##[endgroup]\n### webviews tests:")
        self.assertTrue(reds.classify_web_window([text, unhandled], iter([("run 1", base)])).own)

    def test_a_replay_with_no_final_charged_test_verdict_is_never_judged_per_test(self):
        # Review follow-up (1) on #38380: the head re-run ended (cut short, or its compare never ran) before
        # guards_new_reds.py printed the final verdict. The failures it printed are no charged-test verdict: the
        # replay is the head's own, never compared with the base per test.
        named = f"{CAPSULES} > {CAPSULE_TEST}"
        rerun = web_job((CAPSULES, [(CAPSULE_TEST, CAPSULE_ERROR, 87)]))
        base = [web_job((CAPSULES, [(CAPSULE_TEST, CAPSULE_ERROR, 87)]))]
        whole = "\n".join([replay(charged=[named]), log("re-running alone on the head:"), rerun,
                           replay(charged=[named])])
        self.assertFalse(reds.classify_web_window([whole, rerun], iter([("run 1", base)])).own)
        for cut in ("\n".join([replay(charged=[named]), log("re-running alone on the head:"), rerun]),
                    "\n".join([replay(charged=[named]), log("re-running alone on the head:"), rerun,
                               log(f"##[error]{named}")]),
                    "\n".join([log(f"##[error]{named}"), log("re-running alone on the head:"), rerun,
                               replay(charged=[named])]).replace("1 webview test steps red", "webview test steps red")):
            with self.subTest(log=cut[-120:]):
                found = reds.web_failures(cut)
                self.assertIn("no final charged-test verdict", " ".join(found.truncated))
                verdict = reds.classify_web_window([cut, rerun], iter([("run 1", base)]))
                self.assertTrue(verdict.own)
                self.assertIn("no final charged-test verdict", " ".join(verdict.reasons))
        # A replay with no head re-run needs its one verdict line too.
        self.assertIn("no final charged-test verdict", " ".join(reds.web_failures(log(f"##[error]{named}")).truncated))
        self.assertEqual(reds.web_failures(replay(charged=[named])).truncated, [])

    def test_a_cut_off_final_verdict_line_is_no_verdict(self):
        # Review F1 on #38434: a log cut off right after "red on the base too" printed no whole closing line.
        named = f"{CAPSULES} > {CAPSULE_TEST}"
        whole = "1 webview test steps red on this change, 0 red on the base too, 0 flaky on the base, 0 fixed"
        for line, cut in ((whole, False),
                          ("1 webview test steps red on this change, 0 red on the base too, 0 fixed", False),
                          ("1 webview test steps red on this change, 0 red on the base too", True),
                          ("1 webview test steps red on this change, 0 red on the base too, 0 flaky on the base", True),
                          ("1 webview test steps red on this change, 0 red on the base too, 0 flaky on the base, 0", True),
                          (whole + ", 2 more", True)):
            with self.subTest(line=line):
                found = reds.web_failures(log(f"##[error]{named}", line))
                self.assertEqual("no final charged-test verdict" in " ".join(found.truncated), cut)

    def test_a_window_matches_each_test_on_any_one_run_and_reads_no_further(self):
        other = "test/composer-footer-plain.test.ts"
        head = web_job((CAPSULES, [(CAPSULE_TEST, CAPSULE_ERROR, 87)]), (other, [("rests flat", "boom", 9)]))
        read = []

        def windows():
            for label, logs in (("run 3", [web_job((CAPSULES, [(CAPSULE_TEST, "other error", 87)]))]),
                                ("run 2", [web_job((other, [("rests flat", "boom", 9)]))]),
                                ("run 1", [web_job((CAPSULES, [(CAPSULE_TEST, CAPSULE_ERROR, 87)]))]),
                                ("run 0", [None])):
                read.append(label)
                yield label, logs
        verdict = reds.classify_web_window([head], windows())
        self.assertFalse(verdict.own, verdict.reasons)
        self.assertEqual(read, ["run 3", "run 2", "run 1"])
        verdict = reds.classify_web_window([head], iter([("run 3", [web_job((CAPSULES, [(CAPSULE_TEST, "x", 87)]))])]))
        self.assertTrue(verdict.own)
        self.assertIn("1 failing test(s) pass or do not run on run 3: test/composer-footer-plain.test.ts > rests flat",
                      verdict.reasons)
        self.assertTrue(any("fail on none of run 3 the same way" in reason for reason in verdict.reasons))
        self.assertTrue(reds.classify_web_window([head], iter([])).own)

    def test_retry_only_failure_cannot_be_excused_by_the_first_attempt(self):
        head = web_job((CAPSULES, [(CAPSULE_TEST, CAPSULE_ERROR, 87)]))
        head = head.replace("##[endgroup]", "--- retry, alone ---\nerror: new retry failure\n(fail) " + CAPSULE_TEST + "\n##[endgroup]")
        base = web_job((CAPSULES, [(CAPSULE_TEST, CAPSULE_ERROR, 87)]))
        self.assertTrue(reds.classify_web([head], [base]).own)

    def test_another_head_job_cannot_overwrite_the_red_jobs_diagnostic(self):
        own = web_job((CAPSULES, [(CAPSULE_TEST, "new failure", 87)]))
        shared = web_job((CAPSULES, [(CAPSULE_TEST, CAPSULE_ERROR, 87)]))
        self.assertTrue(reds.classify_web([own, shared], [shared]).own)

    def test_a_started_webview_file_without_results_is_cut_short(self):
        broken = log(f"START {CAPSULES} (hard limit 120s)")
        verdict = reds.classify_web([broken], [broken])
        self.assertIsNotNone(verdict)
        self.assertTrue(verdict.own)

    def test_a_later_invocation_needs_its_own_completion(self):
        shared = web_job((CAPSULES, [(CAPSULE_TEST, CAPSULE_ERROR, 87)]))
        later = shared + "\n" + log("START test/other.test.ts (hard limit 120s)")
        self.assertTrue(reds.classify_web([later], [later]).own)
        later += "\n" + log("PASS test/other.test.ts (raw log retained for the final bounded summary)")
        self.assertTrue(reds.classify_web([later], [later]).own)

    def test_a_pass_does_not_erase_an_unnamed_error(self):
        shared = web_job((CAPSULES, [(CAPSULE_TEST, CAPSULE_ERROR, 87)]))
        extra = shared.replace("--- first run: FAIL ---", "--- first run: FAIL ---\nerror: unhandled failure\n(pass) unrelated test")
        self.assertTrue(reds.classify_web([extra], [shared]).own)

    def test_replay_compares_unnamed_errors_in_its_charged_files(self):
        shared = web_job((CAPSULES, [(CAPSULE_TEST, CAPSULE_ERROR, 87)]))
        extra = shared.replace("--- first run: FAIL ---", "--- first run: FAIL ---\nerror: unhandled failure\n(pass) unrelated test")
        verdict = reds.classify_web([replay(charged=[f"{CAPSULES} > {CAPSULE_TEST}"]), extra], [shared])
        self.assertTrue(verdict.own)
        self.assertIn(CAPSULES, verdict.reasons[0])

    def test_missing_auxiliary_head_evidence_is_own(self):
        shared = web_job((CAPSULES, [(CAPSULE_TEST, CAPSULE_ERROR, 87)]))
        self.assertTrue(reds.classify_web([shared, None], [shared]).own)

    def test_a_job_that_names_no_webview_test_is_not_this_classifiers(self):
        self.assertIsNone(reds.classify_web([log("error: oxlint found 3 problems")], [replay()]))


UNAVAILABLE = "test/chat-unavailable.test.ts"


def bun_run(*files, recap=True, counts=True):
    """A raw `bun test` log as Actions prints it: each file is (name, [(test, error or None, timeout ms or None)]);
    a test with no error passed."""
    lines, failures = [], []
    for name, tests in files:
        lines.append(f"##[group]{name}:")
        for test, error, *timeout in tests:
            if error:
                lines += [f"error: {error}", "", f"      at <anonymous> (/home/runner/work/cmux/webviews/{name}:9:5)"]
                lines.append(f"(fail) {test} [12.34ms]")
                if timeout and timeout[0]:
                    lines.append(f"  ^ this test timed out after {timeout[0]}ms.")
                failures.append(f"(fail) {test} [12.34ms]")
            else:
                lines.append(f"(pass) {test} [0.51ms]")
        lines.append("##[endgroup]")
    if recap and failures:
        lines += ["", f"{len(failures)} tests failed:", *failures]
    if counts:
        lines += ["", " 4 pass", f" {len(failures)} fail", " 9 expect() calls",
                  f"Ran {4 + len(failures)} tests across {len(files)} files. [1.02s]"]
    return log(*lines)


class BunTestReds(unittest.TestCase):
    """A raw `bun test` log (cmux-ci test, fast checks) is judged per test like Swift's: before, test_reds.py read no
    bun output and exited 2 on it, so every bun red was compared with the base by hand."""

    def test_the_chat_unavailable_red_on_ad6de25e_compares_by_name_wherever_bun_ran(self):
        head = BUN_CHAT_UNAVAILABLE.read_text()
        found = reds.read(head)
        self.assertEqual(sorted(found.failed), [
            f"{UNAVAILABLE} > ChatUnavailableState > a chat never seen here is not found, never deleted",
            f"{UNAVAILABLE} > ChatUnavailableState > a deleted chat names the machine it was on, not the tab's",
            f"{UNAVAILABLE} > ChatUnavailableState > every case keeps the session id and Resume; Close Tab on all but "
            "deleted (Remove from Sidebar)"])
        for said, line, expected in zip(sorted(found.messages.values(), key=lambda said: said[-3:]), (133, 140, 155),
                                        ("It&#x27;s no longer on build-box.", "Can&#x27;t find this chat",
                                         "Session 01a1201b-d3c3")):
            self.assertTrue(said.startswith(f'expect(received).toContain(expected) / Expected to contain: "{expected}" / '
                                            'Received: "<div class='), said)
            self.assertTrue(said.endswith(f" at {UNAVAILABLE}:{line}"), said)
        self.assertEqual((found.crashes, found.truncated), ([], []))
        # The base ran it from webviews/: the same tests by name.
        base = head.replace("##[group]webviews/test/", "##[group]test/")
        verdict = reds.classify(head, base, "fast checks", "feat-cmux-next")
        self.assertFalse(verdict.own, verdict.reasons)
        self.assertEqual(verdict.shared, sorted(found.failed))

    def test_the_paste_wall_red_is_its_own_when_the_base_passes_it(self):
        head = BUN_PASTE_WALL.read_text()
        name = ("test/reopened-chat-history.test.ts > a reopened pasteWall chat shows its history under the composer, "
                "with no blank band")
        found = reds.read(head)
        self.assertEqual(found.failed, {name})
        said = ("expect(received).toBeLessThan(expected) / Expected: < 96 / Received: 368.25 "
                "at test/reopened-chat-history.test.ts:505")
        self.assertEqual(found.messages[name], said)
        passing = head.replace("(fail) a reopened pasteWall", "(pass) a reopened pasteWall").replace(" 1 fail", " 0 fail")
        verdict = reds.classify(head, passing, "fast checks", "feat-cmux-next")
        self.assertTrue(verdict.own)
        self.assertEqual(verdict.reasons, [f"1 failing test(s) pass or do not run on feat-cmux-next: {name} ({said})"])
        self.assertFalse(reds.classify(head, head, "fast checks").own)

    def test_bun_raw_output_names_each_failure_with_its_error(self):
        found = reds.read(BUN_RAW.read_text())
        red, load = "test/zz-capture/red.test.ts > chat unavailable > ", "test/zz-capture/load.test.ts > "
        self.assertEqual(found.messages, {
            red + "shows the notice": ('expect(received).toBe(expected) / Expected: "unavailable" / Received: "open" '
                                       "at test/zz-capture/red.test.ts:3"),
            red + "pasteWall settles at the bottom": ("expect(received).toBeLessThan(expected) / Expected: < 2 / "
                                                      "Received: 3.5 at test/zz-capture/red.test.ts:5"),
            red + "reads the slow history": "timed out after 50ms",
            "test/zz-capture/unhandled.test.ts > waits": "late failure outside a test at test/zz-capture/unhandled.test.ts:3",
            load + "unhandled error: Cannot find module './does-not-exist' from 'test/zz-capture/load.test.ts'":
                "Cannot find module './does-not-exist' from 'test/zz-capture/load.test.ts'",
        })
        self.assertEqual(found.failed, set(found.messages))
        self.assertEqual((found.crashes, found.truncated), ([], []))

    def test_a_bun_run_killed_mid_file_is_a_crash_and_cut_short(self):
        killed = BUN_RAW_KILLED.read_text()
        found = reds.read(killed)
        self.assertEqual(found.failed, {"test/zz-capture/slow.test.ts > first"})
        self.assertEqual(found.crashes, ["the test process crashed (signal 9)"])
        self.assertEqual(found.truncated, ["a bun test run printed no ` N pass` / ` N fail` summary before the log ended"])
        self.assertTrue(reds.classify(killed, killed, "fast checks").own)

    def test_the_same_bun_failure_on_both_sides_is_a_base_red_and_a_new_one_is_its_own(self):
        both = (UNAVAILABLE, [("chat > shows the notice", "expect(received).toBe(expected)"), ("chat > opens", None)])
        head = bun_run(both, ("test/b.test.ts", [("b > rests", "expect(received).toEqual(expected)")]))
        verdict = reds.classify(bun_run(both), bun_run(both))
        self.assertFalse(verdict.own, verdict.reasons)
        self.assertEqual(verdict.shared, [f"{UNAVAILABLE} > chat > shows the notice"])
        verdict = reds.classify(head, bun_run(both))
        self.assertTrue(verdict.own)
        self.assertEqual(verdict.reasons, ["1 failing test(s) pass or do not run on the base: "
                                           "test/b.test.ts > b > rests (expect(received).toEqual(expected) at test/b.test.ts:9)"])
        self.assertEqual(verdict.shared, [f"{UNAVAILABLE} > chat > shows the notice"])

    def test_the_same_bun_test_failing_with_another_error_on_the_base_is_its_own(self):
        # Sol on #28330 at a0afd92b: an assertion on the base must not excuse a new TypeError on the head.
        base = BUN_PASTE_WALL.read_text()
        name = ("test/reopened-chat-history.test.ts > a reopened pasteWall chat shows its history under the composer, "
                "with no blank band")
        for head in (base.replace("error: expect(received).toBeLessThan(expected)",
                                  "error: TypeError: undefined is not an object (evaluating 'state.lastLine')"),
                     base.replace("reopened-chat-history.test.ts:505:30)", "reopened-chat-history.test.ts:503:20)")):
            with self.subTest(head=head[-200:]):
                verdict = reds.classify(head, base, "fast checks", "feat-cmux-next")
                self.assertTrue(verdict.own)
                self.assertEqual(verdict.shared, [])
                self.assertIn(f"1 test(s) fail differently on feat-cmux-next: {name} (", verdict.reasons[0])
                self.assertIn("expect(received).toBeLessThan(expected) / Expected: < 96 / Received: 368.25 at "
                              "test/reopened-chat-history.test.ts:505 on feat-cmux-next", verdict.reasons[0])
        # The checkout's path and spacing are not the error: the same failure elsewhere is still the base's.
        moved = base.replace("/home/runner/_work/cmux/cmux/.fast-checks-checkout/webviews/", "/Users/ci/cmux/webviews/")
        self.assertFalse(reds.classify(moved, base).own)
        # Swift names carry no error and still compare by name.
        self.assertFalse(reds.classify(log(failed("a()"), SUMMARY), log(failed("a()"), SUMMARY)).own)

    def test_the_same_assertion_with_other_values_on_the_base_is_its_own(self):
        # Sol on #28330 at 9ae70ca2: the headline alone (`expect(received).toBe(expected)`) excused a test whose
        # Expected / Received changed. The whole block is compared; only paths, timings and spacing are not.
        base = BUN_PASTE_WALL.read_text()
        for head in (base.replace("Received: 368.25", "Received: 512"), base.replace("Expected: < 96", "Expected: < 48")):
            with self.subTest(head=head[-300:]):
                verdict = reds.classify(head, base, "fast checks", "feat-cmux-next")
                self.assertTrue(verdict.own)
                self.assertIn("1 test(s) fail differently on feat-cmux-next", verdict.reasons[0])
        def run(took, path):
            return log("##[group]test/a.test.ts:", "error: expect(received).toBe(expected)", "",
                       f"Expected: \"ready after {took}\"", f"Received:   \"{path}/webviews/test/a.test.ts\"", "",
                       f"      at <anonymous> ({path}/webviews/test/a.test.ts:4:9)", "(fail) a > b [1.00ms]",
                       "##[endgroup]", " 0 pass", " 1 fail")
        self.assertFalse(reds.classify(run("120ms", "/home/runner/_work/cmux/cmux"), run("120ms", "/Users/ci/cmux")).own)
        # Sol on #28330 at b669c53c: a duration inside an assertion is the assertion's value, never masked.
        verdict = reds.classify(run("120ms", "/x"), run("95.5 ms", "/x"))
        self.assertTrue(verdict.own)
        self.assertIn("fail differently", verdict.reasons[0])
        self.assertEqual(reds.read(run("1s", "/x")).messages,
                         {"test/a.test.ts > a > b": 'expect(received).toBe(expected) / Expected: "ready after 1s" / '
                                                    'Received: "test/a.test.ts" at test/a.test.ts:4'})

    def test_every_diagnostic_of_a_test_failing_more_than_once_is_compared(self):
        # Sol on #28330 at b669c53c: the first diagnostic of a repeated name hid a later TypeError.
        def run(*errors):
            lines = ["bun test v1.4.4 (38afee6c8)", "##[group]test/a.test.ts:"]
            for error in errors:
                lines += [f"error: {error}", "      at <anonymous> (/r/webviews/test/a.test.ts:4:9)", "(fail) a > b [1.00ms]"]
            return log(*lines, "##[endgroup]", " 0 pass", f" {len(errors)} fail")
        assertion, type_error = "expect(received).toBe(expected)", "TypeError: undefined is not a function"
        head = run(assertion, type_error)
        self.assertEqual(reds.read(head).messages["test/a.test.ts > a > b"],
                         f"{type_error} at test/a.test.ts:4\n--- repeated failure ---\n{assertion} at test/a.test.ts:4")
        verdict = reds.classify(head, run(assertion))
        self.assertTrue(verdict.own)
        self.assertIn("1 test(s) fail differently on the base", verdict.reasons[0])
        self.assertIn(type_error, verdict.reasons[0])
        self.assertFalse(reds.classify(head, run(type_error, assertion, assertion)).own)

    def test_the_command_line_judges_a_bun_log_instead_of_exiting_2(self):
        with tempfile.TemporaryDirectory() as tmp:
            head, base = Path(tmp, "head.log"), Path(tmp, "base.log")
            head.write_text(bun_run((UNAVAILABLE, [("chat > a", "boom")])))
            base.write_text(bun_run((UNAVAILABLE, [("chat > a", "boom"), ("chat > b", "bang")])))
            run = lambda h, b: subprocess.run([sys.executable, str(ROOT / "scripts/ci/test_reds.py"), "classify",
                                               "--head", str(h), "--base", str(b), "--json"],
                                              capture_output=True, text=True)
            done = run(head, base)
            self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
            self.assertEqual(json.loads(done.stdout)["shared"], [f"{UNAVAILABLE} > chat > a"])
            self.assertEqual(run(base, head).returncode, 1)

    def test_timing_is_stripped_the_recap_is_not_counted_twice_and_a_timeout_is_its_message(self):
        found = reds.read(bun_run((UNAVAILABLE, [("chat > slow", "timed out", 5000), ("chat > a", "boom")])))
        self.assertEqual(found.failed, {f"{UNAVAILABLE} > chat > slow", f"{UNAVAILABLE} > chat > a"})
        self.assertEqual(found.messages[f"{UNAVAILABLE} > chat > slow"], "timed out after 5000ms")
        self.assertEqual(found.messages[f"{UNAVAILABLE} > chat > a"], f"boom at {UNAVAILABLE}:9")
        # A failure only the recap names (it failed before its file's header printed) keeps its bare name.
        recap_only = log("1 tests failed:", "(fail) crashed before its header [3.00ms]", " 0 pass", " 1 fail")
        self.assertEqual(reds.read(recap_only).failed, {"crashed before its header"})

    def test_an_unhandled_error_between_tests_is_a_failure_named_by_its_error(self):
        unhandled = log(f"##[group]{UNAVAILABLE}:", "# Unhandled error between tests", "-------------------------------",
                        "error: Cannot find module './gone'", "-------------------------------", "",
                        " 0 pass", " 1 fail", " 1 error")
        self.assertEqual(reds.read(unhandled).failed, {f"{UNAVAILABLE} > unhandled error: Cannot find module './gone'"})
        other = unhandled.replace("./gone", "./missing")
        self.assertTrue(reds.classify(unhandled, other).own)
        self.assertFalse(reds.classify(unhandled, unhandled).own)

    def test_an_unhandled_assertion_compares_its_whole_block_and_location(self):
        # Sol on #28330 at d571e44a: an unhandled error kept only its headline, so two assertions with the same matcher
        # but other values or lines compared as one shared failure.
        def run(received, line=7):
            return log("bun test v1.4.4 (38afee6c8)", f"##[group]{UNAVAILABLE}:", "# Unhandled error between tests",
                       "-------------------------------", "error: expect(received).toBe(expected)", "", "Expected: 1",
                       f"Received: {received}", "",
                       f"      at <anonymous> (/home/runner/_work/cmux/cmux/webviews/{UNAVAILABLE}:{line}:3)",
                       "-------------------------------", "", " 0 pass", " 1 fail", " 1 error")
        name = f"{UNAVAILABLE} > unhandled error: expect(received).toBe(expected)"
        self.assertEqual(reds.read(run(2)).messages,
                         {name: f"expect(received).toBe(expected) / Expected: 1 / Received: 2 at {UNAVAILABLE}:7"})
        for head in (run(3), run(2, line=9)):
            with self.subTest(head=head[-260:]):
                verdict = reds.classify(head, run(2))
                self.assertTrue(verdict.own)
                self.assertIn("1 test(s) fail differently on the base", verdict.reasons[0])
        self.assertFalse(reds.classify(run(2), run(2)).own)

    def test_bun_native_exceptions_are_the_diagnostic(self):
        # Sol on #28330 at d571e44a: bun prints a thrown TypeError / ReferenceError as `TypeError: ...`, not `error:`;
        # ignored, two different exceptions in one test compared as one shared failure.
        def run(error):
            return log("bun test v1.4.4 (38afee6c8)", f"##[group]{UNAVAILABLE}:", "5 |   render(state.pane);",
                       "                   ^", error,
                       f"      at render (/home/runner/_work/cmux/cmux/webviews/{UNAVAILABLE}:5:19)",
                       "(fail) chat > renders [0.40ms]", "##[endgroup]", " 0 pass", " 1 fail")
        type_error = "TypeError: undefined is not an object (evaluating 'state.pane')"
        self.assertEqual(reds.read(run(type_error)).messages,
                         {f"{UNAVAILABLE} > chat > renders": f"{type_error} at {UNAVAILABLE}:5"})
        for base in ("ReferenceError: state is not defined", "TypeError: null is not an object (evaluating 'state.pane')",
                     "error: expect(received).toBe(expected)"):
            with self.subTest(base=base):
                verdict = reds.classify(run(type_error), run(base))
                self.assertTrue(verdict.own)
                self.assertIn("1 test(s) fail differently on the base", verdict.reasons[0])
        self.assertFalse(reds.classify(run(type_error), run(type_error)).own)

    def test_a_cut_short_bun_run_is_never_a_base_red(self):
        tests = (UNAVAILABLE, [("chat > a", "boom"), ("chat > b", None)])
        for cut in (bun_run(tests, recap=False, counts=False), bun_run(tests, counts=False),
                    # a second run that never finished after a whole first one
                    bun_run(tests) + "\n" + log("##[group]test/c.test.ts:", "(pass) c > d [1.00ms]"),
                    # ... or that ended before its first result (Sol on #28330 at a0afd92b)
                    bun_run(tests) + "\n" + log("bun test v1.4.4 (38afee6c8)"),
                    bun_run(tests) + "\n" + log("::group::test/c.test.ts:"),
                    # an earlier run cut short, then a whole one (Sol on #28330 at b669c53c)
                    log("bun test v1.4.4 (38afee6c8)") + "\n" + bun_run(tests, recap=False, counts=False) + "\n"
                    + log("bun test v1.4.4 (38afee6c8)") + "\n" + bun_run(tests)):
            with self.subTest(cut=cut[-80:]):
                verdict = reds.classify(cut, cut, "fast checks")
                self.assertTrue(verdict.own)
                self.assertIn("printed no ` N pass` / ` N fail` summary before", verdict.reasons[0])
        whole = log("bun test v1.4.4 (38afee6c8)") + "\n" + bun_run(tests)
        self.assertFalse(reds.classify(whole + "\n" + whole, whole + "\n" + whole, "fast checks").own)
        # The wrapper's first run, killed, then its retry alone: the first run was cut short.
        retried = log("##[group]FAIL test/a.test.ts", "--- first run: TIMEOUT ---", "bun test v1.4.4 (38afee6c8)",
                      "::group::test/a.test.ts:", "(pass) a > b [1.00ms]", "--- retry, alone ---",
                      "bun test v1.4.4 (38afee6c8)", "::group::test/a.test.ts:", "(fail) a > c [1.00ms]", "::endgroup::",
                      " 1 pass", " 1 fail", "##[endgroup]")
        self.assertIn("before the wrapper ran its file again", reds.read(retried).truncated[0])

    def test_a_bun_run_cut_before_its_first_result_is_judged_whatever_the_job_is_named(self):
        # Sol on #28330 at bd2322b0: a run that only reached `bun test v…` or a file header was cut short but never
        # counted as having run tests, so a job not named for tests ("fast checks") got no verdict (exit 2).
        for cut in (log("bun test v1.4.4 (38afee6c8)"), log("bun test v1.4.4 (38afee6c8)", "::group::test/a.test.ts:"),
                    log("##[group]test/a.test.ts:")):
            with self.subTest(cut=cut):
                found = reds.read(cut)
                self.assertTrue(found.ran)
                self.assertEqual(found.truncated, ["a bun test run printed no ` N pass` / ` N fail` summary before the "
                                                   "log ended"])
                verdict = reds.classify(cut, cut, "fast checks")
                self.assertIsNotNone(verdict)
                self.assertTrue(verdict.own)
                with tempfile.TemporaryDirectory() as tmp:
                    head = Path(tmp, "head.log")
                    head.write_text(cut)
                    done = subprocess.run([sys.executable, str(ROOT / "scripts/ci/test_reds.py"), "classify", "--head",
                                           str(head), "--base", str(head), "--job", "fast checks"],
                                          capture_output=True, text=True)
                    self.assertEqual(done.returncode, 1, done.stdout + done.stderr)

    def test_a_bun_crash_or_a_killed_runner_after_a_whole_run_is_never_a_base_red(self):
        whole = bun_run((UNAVAILABLE, [("chat > a", "boom")]))
        for end in ("panic(main thread): Segmentation fault at address 0x0",
                    "oh no: Bun has crashed. This indicates a bug in Bun, not your code.",
                    "##[error]Process completed with exit code 137.", "bash: line 1: 4242 Killed                  bun test"):
            with self.subTest(end=end):
                crashed = whole + "\n" + log(end)
                verdict = reds.classify(crashed, crashed, "fast checks")
                self.assertTrue(verdict.own, verdict.reasons)
                self.assertIn("crashed", verdict.reasons[0])

    def test_a_webviews_retry_alone_replaces_the_files_first_run(self):
        file = "test/agent-pane.test.ts"
        def wrapper(retry_fails):
            run = lambda fails: [f"::group::{file}:", *[f"(fail) pane > {name} [1.00ms]" for name in fails],
                                 "(pass) pane > rests [1.00ms]", "::endgroup::", " 1 pass", f" {len(fails)} fail"]
            return log(f"##[group]FAIL {file}", "--- first run: FAIL ---", *run(["flake", "real"]),
                       "--- retry, alone ---", *run(retry_fails), "##[endgroup]")
        self.assertEqual(reds.read(wrapper(["real"])).failed, {f"{file} > pane > real"})
        self.assertEqual(reds.read(wrapper([])).failed, set())

    def test_the_webview_wrappers_comparison_is_unchanged(self):
        # web_failures hands read() its log without result lines: a wrapper log of bun output with no counts (as in
        # web_job) is judged as before, by classify_web's own rules.
        head_shard = web_job((CAPSULES, [(CAPSULE_TEST, CAPSULE_ERROR, 87)]))
        self.assertEqual(reds.web_failures(head_shard).truncated, [])
        self.assertFalse(reds.classify_web([head_shard], [head_shard]).own)



class ClassifyAny(unittest.TestCase):
    """base_red_excuse.py's window: a failing test is the base's when any one of the base logs fails it."""

    def test_a_test_red_on_any_base_is_shared_and_names_that_base(self):
        head = log(failed("a()"), failed("b()"), SUMMARY)
        verdict = reds.classify_any(head, [("run 2", log(failed("a()"), SUMMARY)),
                                           ("run 1", log(failed("b()"), SUMMARY))], "cmux-next swift test")
        self.assertFalse(verdict.own, verdict.reasons)
        self.assertEqual(verdict.shared, ["a() (run 2)", "b() (run 1)"])

    def test_a_test_red_on_no_base_is_the_heads(self):
        head = log(failed("a()"), failed("c()"), SUMMARY)
        verdict = reds.classify_any(head, [("run 2", log(failed("a()"), SUMMARY)),
                                           ("run 1", log(failed("b()"), SUMMARY))])
        self.assertTrue(verdict.own)
        self.assertIn("c()", verdict.reasons[0])
        self.assertIn("run 2, run 1", verdict.reasons[0])

    def test_one_base_is_classify(self):
        head = log(failed("a()"), SUMMARY)
        base = log(failed("b()"), SUMMARY)
        self.assertEqual(reds.classify_any(head, [("run 1", base)]).reasons, reds.classify(head, base, "", "run 1").reasons)

    def test_a_crash_is_the_heads_whatever_any_base_shows(self):
        crashed = log(failed("a()"), ABORT)
        verdict = reds.classify_any(crashed, [("run 2", log(SUMMARY)), ("run 1", crashed)], "cmux-next swift test")
        self.assertTrue(verdict.own)


# cmux#33162's `web / react-apps-base-check (3)`, job 126154996598 (run 41698414997 attempt 1, 2026-11-03), as GitHub
# serves it: its runner lost communication mid-step, so the job failed with that annotation, its "Run base reds and
# compare" step still in_progress, and no log stored (the logs endpoint answers BlobNotFound).
LOST_JOB = FIXTURES / "lost-runner-job-126154996598.json"
LOST_NOTES = FIXTURES / "lost-runner-annotations-126154996598.json"
LOST_LOG = FIXTURES / "lost-runner-log-126154996598.txt"


class VolatileTokens(unittest.TestCase):
    """The same error on two runs names each run's own temp dir, checkout root and times (2026-11-04: the
    release-notary red on #34660 and on feat-cmux-next printed /tmp/tmp.Pw5bL0wmeb and /tmp/tmp9j12s3ib-style
    names); those tokens are masked before two errors are compared, and nothing else is."""

    # Lines as the release-notary job printed them on cmux#34660's head run 41808383454 (job 126501169622).
    HEAD = [
        "check_bundle_notices: every Mach-O in /tmp/tmp.Pw5bL0wmeb/cmux.app has its notices",
        "6 media DerivedData dir(s) in /tmp/tmp9j12s3ib outside this tour's and the 0 warm slots'; keeping at most 4",
        '  File "/tmp/tmpckvlipun/workspace/scripts/ci/media_app_cache.py", line 294, in <module>',
        "AssertionError: publish-nightly at /home/runner/work/cmux/cmux/tests/test_nightly_delivery_concurrency.py",
    ]
    BASE = [
        "check_bundle_notices: every Mach-O in /tmp/tmp.Zq81xKcd0A/cmux.app has its notices",
        "6 media DerivedData dir(s) in /tmp/tmpa_yfgwgq outside this tour's and the 0 warm slots'; keeping at most 4",
        '  File "/tmp/tmp_n8aiuq4/workspace/scripts/ci/media_app_cache.py", line 294, in <module>',
        "AssertionError: publish-nightly at /Users/ci/actions-runner/_work/cmux/cmux/tests/"
        "test_nightly_delivery_concurrency.py",
    ]

    def test_each_runs_own_temp_dirs_and_checkout_root_compare_equal(self):
        for head, base in zip(self.HEAD, self.BASE):
            with self.subTest(head=head):
                self.assertNotEqual(head, base)
                self.assertTrue(reds.same_error(head, base), (reds.volatile(head), reds.volatile(base)))

    def test_runner_temp_macos_temp_and_times_are_masked(self):
        pairs = [
            ("wrote /home/runner/work/_temp/4b1c0e2a-9f7d-4d3e-8a55-0c1f2e3d4b5a.sh", "wrote /home/runner/work/_temp/"
             "8e2f1a3b-1c2d-4e5f-9a8b-7c6d5e4f3a2b.sh"),
            ("no such file: /private/var/folders/x1/abc_123/T/cmux-AbC/f.json",
             "no such file: /var/folders/q9/zz_987/T/cmux-AbC/f.json"),
            ("stale since 2026-11-04T09:35:26.94Z", "stale since 2026-11-03T22:01:02Z"),
        ]
        for head, base in pairs:
            with self.subTest(head=head):
                self.assertTrue(reds.same_error(head, base), (reds.volatile(head), reds.volatile(base)))

    def test_a_different_error_still_differs(self):
        pairs = [
            ("AssertionError: publish-nightly", "AssertionError: publish-nightly-next"),
            ("no such file: /tmp/tmpab12cd34/a.json", "permission denied: /tmp/tmpzz99yy88/a.json"),
            ("expected stable to be in Sources/App/Feature.swift", "expected stable to be in Sources/App/Other.swift"),
            ("TypeError: undefined is not a function", "expect(received).toBe(expected)"),
            # Only run-named temp dirs are masked: two plain files in /tmp or $RUNNER_TEMP stay two errors.
            ("missing /tmp/release-notes.md", "missing /tmp/appcast.xml"),
            ("missing /home/runner/work/_temp/notary-key.p8", "missing /home/runner/work/_temp/signing.keychain"),
            ("no such file: /var/folders/x1/abc/T/a.json", "no such file: /var/folders/x1/abc/T/b.json"),
            # A test's message keeps its numbers: a timing or count that changed is another failure.
            ("render took 1200ms, budget 16ms", "render took 20ms, budget 16ms"),
            ("expected 3m rows", "expected 5m rows"),
            # Ids outside a temp dir are compared as they are.
            ("session 0f3e2d1c-aaaa-4bbb-8ccc-1234567890ab expired", "session 9a8b7c6d-1111-4222-8333-abcdefabcdef expired"),
            ("error: artifact deadbeef1 missing", "error: artifact abcdef12 missing"),
        ]
        for head, base in pairs:
            with self.subTest(head=head):
                self.assertFalse(reds.same_error(head, base))
        self.assertFalse(reds.same_error("", ""))
        self.assertFalse(reds.same_error("boom", None))

    def test_a_bun_failure_with_another_temp_dir_fails_the_same_way(self):
        head = bun_run(("test/a.test.ts", [("a > b", "ENOENT: no such file, open '/tmp/tmp.Pw5bL0wmeb/state.json'")]))
        base = bun_run(("test/a.test.ts", [("a > b", "ENOENT: no such file, open '/tmp/tmp.Zq81xKcd0A/state.json'")]))
        verdict = reds.classify(head, base, "react-apps-check (1)")
        self.assertFalse(verdict.own, verdict.reasons)
        other = bun_run(("test/a.test.ts", [("a > b", "EACCES: permission denied, open '/tmp/tmp.Zq81xKcd0A/state.json'")]))
        verdict = reds.classify(head, other, "react-apps-check (1)")
        self.assertTrue(verdict.own)
        self.assertIn("fail differently", verdict.reasons[0])


CHECKOUT_DEATH_LOG = FIXTURES / "51655-changes-checkout-job-514215463833.log"


class DiedInCheckout(unittest.TestCase):
    """A job that died in actions/checkout before any step of the change ran (cmux#51655 at fd3c0b17, 'changes'):
    infra to re-run, read as leo-workspace tools/ws-check's failed_in_checkout reads it."""

    def test_the_real_checkout_death_is_read_with_its_first_error(self):
        said = reds.died_in_checkout(CHECKOUT_DEATH_LOG.read_text())
        self.assertIsNotNone(said)
        self.assertIn("Operation too slow", said)

    def test_the_gh_run_view_shape_reads_the_same(self):
        text = "\n".join(f"changes\tUNKNOWN STEP\t{line}" for line in CHECKOUT_DEATH_LOG.read_text().splitlines())
        self.assertIn("Operation too slow", reds.died_in_checkout(text))

    def test_a_later_step_failure_keeps_its_verdict(self):
        text = "\n".join([
            "2026-11-25T19:16:19Z ##[group]Run actions/checkout@de0fac2e4500dabe0009e67214ff5f5447ce83dd",
            "2026-11-25T19:16:20Z Checking out the ref",
            "2026-11-25T19:16:21Z ##[group]Run python3 tests/test_x.py",
            "2026-11-25T19:16:22Z ##[error]Process completed with exit code 1.",
            "2026-11-25T19:16:23Z A job completed hook has been configured by the self-hosted runner administrator",
        ])
        self.assertIsNone(reds.died_in_checkout(text))

    def test_a_step_that_ran_after_a_checkout_error_keeps_its_verdict(self):
        # A checkout with continue-on-error, then the change's own step: that step ran, so its red is judged.
        text = "\n".join([
            "##[group]Run actions/checkout@v4",
            "##[error]fatal: could not fetch abc from promisor remote",
            "##[group]Run python3 tests/test_x.py",
            "##[error]Process completed with exit code 1.",
        ])
        self.assertIsNone(reds.died_in_checkout(text))

    def test_the_runners_job_completed_hook_is_no_step_of_the_job(self):
        text = "\n".join([
            "##[group]Run actions/checkout@v4",
            "##[error]The process '/usr/local/bin/git' failed with exit code 128",
            "A job completed hook has been configured by the self-hosted runner administrator",
            "##[group]Run '/opt/cmux-job-clean.sh'",
        ])
        self.assertIn("exit code 128", reds.died_in_checkout(text))

    def test_no_error_or_no_log_is_no_checkout_death(self):
        self.assertIsNone(reds.died_in_checkout(None))
        self.assertIsNone(reds.died_in_checkout("##[group]Run actions/checkout@v4\nok"))
        self.assertIsNone(reds.died_in_checkout("##[error]before any step"))


ENOSPC_JOBS = ("139341128013", "139340766008")  # cmux#50809 (run 45639356121), cmux#50827 (run 45649635922)


class RunnerWorkerCrashed(unittest.TestCase):
    """A job whose runner's worker crashed under it on a full disk (`No space left on device` on its own _diag trace,
    then `Unhandled exception.` in GitHub.Runner.Worker) is infra to re-run, never the PR's own red."""

    def real(self, job_id):
        return (json.loads((FIXTURES / f"runner-enospc-job-{job_id}.json").read_text()),
                json.loads((FIXTURES / f"runner-enospc-annotations-{job_id}.json").read_text()))

    def test_both_real_jobs_read_as_a_worker_crash(self):
        for job_id in ENOSPC_JOBS:
            job, notes = self.real(job_id)
            said = reds.runner_worker_crashed(job, notes)
            self.assertIn("No space left on device", said)
            self.assertIn("/actions-runner/_diag/Worker_", said)
            self.assertIn("worker crashed", reds.lost_runner(job, notes))
            # As cmuxterm-hq's next-autoland infra_noted asks: a conclusion and the annotations, nothing else.
            self.assertIn("worker crashed", reds.lost_runner({"conclusion": "failure"}, notes))
            self.assertTrue(reds.lost_runner({"conclusion": "failure"}, [n["message"] for n in notes]))

    def test_the_unhandled_worker_exception_alone_is_a_crash(self):
        _, notes = self.real(ENOSPC_JOBS[0])
        tail = notes[0]["message"][notes[0]["message"].index("Unhandled exception."):]
        alone = tail.replace("No space left on device", "Broken pipe")
        self.assertIn("Unhandled exception", reds.runner_worker_crashed({"conclusion": "failure"}, [alone]))

    def test_a_failed_step_keeps_its_verdict(self):
        job, notes = self.real(ENOSPC_JOBS[0])
        job["steps"][20] = dict(job["steps"][20], status="completed", conclusion="failure")
        self.assertIsNone(reds.runner_worker_crashed(job, notes))

    def test_a_test_quoting_the_words_is_no_crash(self):
        job = {"conclusion": "failure"}
        for message in ("Unhandled exception. TypeError: x is undefined\n    at Object.<anonymous> (a.test.ts:3:1)",
                        "No space left on device : '/tmp/build/out.bin'",
                        "Process completed with exit code 1."):
            self.assertIsNone(reds.runner_worker_crashed(job, [{"annotation_level": "failure", "message": message}]))
        _, notes = self.real(ENOSPC_JOBS[0])
        self.assertIsNone(reds.runner_worker_crashed(job, [dict(notes[0], annotation_level="warning")]))
        self.assertIsNone(reds.runner_worker_crashed({"conclusion": "cancelled"}, notes))


class LostRunner(unittest.TestCase):
    """A job whose runner was lost is infra, not a verdict: never the PR's own red, it needs a re-run."""

    def setUp(self):
        self.job = json.loads(LOST_JOB.read_text())
        self.notes = json.loads(LOST_NOTES.read_text())

    def test_the_real_lost_job_is_infra_from_any_one_signal(self):
        self.assertIn("lost communication", reds.lost_runner(self.job, self.notes))
        self.assertIn("still in_progress", reds.lost_runner(self.job))  # its steps alone, no read
        steps_done = dict(self.job, steps=[dict(s, status="completed") for s in self.job["steps"][:14]])
        self.assertIn("BlobNotFound", reds.lost_runner(steps_done, (), LOST_LOG.read_text()))
        # As cmuxterm-hq's next-autoland asks: the check run's conclusion and its annotations only.
        self.assertTrue(reds.lost_runner({"conclusion": "failure"}, self.notes))
        self.assertTrue(reds.lost_runner({"conclusion": "failure"}, [n["message"] for n in self.notes]))

    def test_a_real_test_failure_keeps_its_verdict(self):
        failed = dict(self.job, steps=[dict(s, status="completed", conclusion="success") for s in self.job["steps"]])
        failed["steps"][14]["conclusion"] = "failure"
        self.assertIsNone(reds.lost_runner(failed))
        self.assertIsNone(reds.lost_runner(failed, [{"annotation_level": "failure",
                                                     "message": "Process completed with exit code 1."}], "log"))
        # A failed step decides even beside an unread log.
        self.assertIsNone(reds.lost_runner(failed, (), LOST_LOG.read_text()))
        # Only a failure is judged: a cancelled or passed job has no lost-runner red.
        self.assertIsNone(reds.lost_runner(dict(self.job, conclusion="cancelled"), self.notes))
        # A notice that quotes the words is not the runner's failure.
        self.assertIsNone(reds.lost_runner({"conclusion": "failure"},
                                           [{"annotation_level": "notice", "message": self.notes[0]["message"]}]))

    def test_the_cli_marks_the_real_job_infra_needing_a_re_run(self):
        script = ROOT / "scripts/ci/test_reds.py"
        done = subprocess.run([sys.executable, str(script), "runner", "--job", str(LOST_JOB), "--annotations",
                               str(LOST_NOTES), "--log", str(LOST_LOG)], capture_output=True, text=True)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("infra, not a verdict: 'web / react-apps-base-check (3)' (job 126154996598)", done.stdout)
        self.assertIn("never the PR's own red; re-run it", done.stdout)
        with tempfile.TemporaryDirectory() as tmp:
            failed = json.loads(LOST_JOB.read_text())
            failed["steps"] = [dict(s, status="completed", conclusion="success") for s in failed["steps"]]
            failed["steps"][14]["conclusion"] = "failure"
            path = Path(tmp) / "job.json"
            path.write_text(json.dumps(failed))
            done = subprocess.run([sys.executable, str(script), "runner", "--job", str(path)],
                                  capture_output=True, text=True)
        self.assertEqual(done.returncode, 1, done.stderr)
        self.assertIn("a verdict", done.stdout)


def checkout_log(*lines, then=()):
    """A job log shaped as cmux job 139514965769's (2026-11-25): set-up, actions/checkout's section, then any later step."""
    stamp = "2026-11-25T21:12:0{}.0000000Z "
    rows = ["##[group]Run actions/checkout@08eba0b27e820071cde6df949e0beb9ba4906955",
            "with:", "  fetch-depth: 2", "  filter: blob:none", "##[endgroup]",
            "##[group]Fetching the repository", "##[endgroup]", *lines, *then]
    return "\n".join(stamp.format(n % 10) + row for n, row in enumerate(["Current runner version: '2.338.2'", *rows]))


class CheckoutInfra(unittest.TestCase):
    """A red in actions/checkout from the network or a reused workspace is infra (a re-run), never the PR's own."""

    job = {"conclusion": "failure", "steps": [
        {"name": "Set up job", "conclusion": "success", "status": "completed"},
        {"name": "Run actions/checkout@08eba0b27e820071cde6df949e0beb9ba4906955", "conclusion": "failure",
         "status": "completed"},
        {"name": "Detect CI change areas", "conclusion": "skipped", "status": "completed"}]}
    stalled = ["##[error]error: Path 'Sources/App.swift' not uptodate; will not remove from working tree.",
               "error: RPC failed; curl 28 Operation too slow. Less than 1 bytes/sec transferred the last 60 seconds",
               "fatal: could not fetch 5e762d93a1b2c3d4e5f60718293a4b5c6d7e8f90 from promisor remote",
               "##[error]The process '/usr/bin/git' failed with exit code 128"]

    def test_the_stalled_blob_fetch_of_job_139514965769_is_infra(self):
        why = reds.checkout_infra(self.job, checkout_log(*self.stalled))
        self.assertIn("checkout step", why)
        self.assertIn("promisor remote", why)
        self.assertEqual(reds.lost_runner(self.job, (), checkout_log(*self.stalled)), why)

    def test_a_checkout_left_by_a_reused_workspace_is_infra(self):
        for line in ("fatal: not a git repository (or any of the parent directories): .git",
                     "fatal: Unable to create '/home/runner/_work/cmux/cmux/.git/index.lock': File exists.",
                     "##[error]error: Entry 'a.txt' not uptodate. Cannot merge."):
            self.assertTrue(reds.checkout_infra(self.job, checkout_log(line, "##[error]exit code 128")), line)

    def test_a_ref_or_path_the_commit_named_stays_the_prs(self):
        for line in ("fatal: remote error: upload-pack: not our ref 0123456789abcdef0123456789abcdef01234567",
                     "error: invalid path 'a:b'", "fatal: couldn't find remote ref refs/heads/gone"):
            self.assertIsNone(reds.checkout_infra(self.job, checkout_log(line, *self.stalled)), line)

    def test_a_later_steps_red_after_a_noisy_checkout_stays_the_prs(self):
        job = dict(self.job, steps=[dict(self.job["steps"][1], conclusion="success"),
                                    {"name": "Detect CI change areas", "conclusion": "failure"}])
        log = checkout_log("warning: Path 'a' not uptodate; will not remove from working tree.",
                           then=["##[group]Run scripts/ci/detect-change-areas.sh", "##[endgroup]",
                                 "fatal: could not fetch 4320dcc5 from promisor remote", "##[error]exit code 128"])
        self.assertIsNone(reds.checkout_infra(job, log))
        # the failed step named alone is not a checkout either
        self.assertIsNone(reds.checkout_infra({"conclusion": "failure"}, log))

    def test_a_passing_job_or_no_log_is_no_verdict_here(self):
        self.assertIsNone(reds.checkout_infra(dict(self.job, conclusion="success"), checkout_log(*self.stalled)))
        self.assertIsNone(reds.checkout_infra(self.job, None))


class EscapesEndAtTheirFirstTerminator(unittest.TestCase):
    r"""cmux#41382's review F1 (test_reds.py:64): "The OSC pattern is greedy and runs to the last ESC \ in the log, so
    plain() deletes every line between two title sequences. Reproduced through cargo_test_verdict.read_text: a head
    with one new and one existing failure loses the new one, and judge() excuses it. Stop at the first terminator (BEL
    or ST), handle multiline sequences, and never let one escape span a newline-separated failure line.\""""

    TITLE_ST = "\x1b]0;cargo test\x1b\\"
    TITLE_BEL = "\x1b]2;cargo test\x07"

    def test_two_titles_keep_every_line_between_them(self):
        text = "\n".join([self.TITLE_ST + "running 1 test", "test a::new ... FAILED", "test result: FAILED. 0 passed; "
                          "1 failed; 0 ignored; 0 measured; 0 filtered out", self.TITLE_ST + "done"])
        self.assertEqual(reds.plain(text).splitlines(),
                         ["running 1 test", "test a::new ... FAILED", "test result: FAILED. 0 passed; 1 failed; "
                          "0 ignored; 0 measured; 0 filtered out", "done"])

    def test_a_bel_title_ends_at_its_bel_and_an_st_one_at_its_st(self):
        self.assertEqual(reds.plain(f"{self.TITLE_BEL}a{self.TITLE_ST}b{self.TITLE_BEL}c"), "abc")
        link = "\x1b]8;;https://example.invalid/x\x1b\\x.rs\x1b]8;;\x1b\\"
        self.assertEqual(reds.plain(f"test {link} ... FAILED"), "test x.rs ... FAILED")

    def test_an_unterminated_or_multiline_escape_never_spans_a_failure_line(self):
        # A title opened on one line and closed lines later: each line between is the log's, never the title's.
        text = "\n".join(["\x1b]0;opening", "test a::new ... FAILED", "closing\x07", "\x1b]0;never closed",
                          "test a::old ... FAILED", "\x1b\\"])
        self.assertEqual(reds.plain(text).splitlines(),
                         ["", "test a::new ... FAILED", "closing", "", "test a::old ... FAILED"])
        self.assertEqual(reds.read(text).failed, {"a::new", "a::old"})


# Every line boundary str.splitlines() splits on, the one split every log reader uses (log_lines, lines_of,
# step_owners): written out here, not read from the code under test, so the tests below check the code against it.
SPLITLINES_BOUNDARIES = ("\n", "\r", "\r\n", "\v", "\f", "\x1c", "\x1d", "\x1e", "\x85", "\u2028", "\u2029")


class EscapesEndAtEveryLineBoundary(unittest.TestCase):
    r"""The follow-up review of cmux#41390, F1 (test_reds.py:68): "an OSC body runs across a bare \r, so
    `\x1b]0;title\rtest new ... FAILED\n` loses the failure that log_lines() sees (it uses splitlines()). Cached logs
    keep raw CRs, and this excuses a head with a new failure. Make plain() end every escape at exactly the line
    boundaries the reader uses: one shared definition, splitlines' set (\n, \r, \r\n, \v, \f, \x1c-\x1e, \x85, U+2028,
    U+2029), used by both.\""""

    def test_the_shared_boundaries_are_exactly_what_splitlines_splits_on(self):
        splits = {chr(point) for point in range(0x110000) if len(f"a{chr(point)}b".splitlines()) == 2}
        self.assertEqual(splits, {b for b in SPLITLINES_BOUNDARIES if len(b) == 1})
        self.assertEqual(set(reds.LINE_BOUNDARIES), splits)

    def test_a_title_before_any_boundary_keeps_the_failure_after_it(self):
        for boundary in SPLITLINES_BOUNDARIES:
            for title in ("\x1b]0;title", "\x1b]8;;https://example.invalid/x"):
                with self.subTest(boundary=repr(boundary), title=repr(title)):
                    text = f"running 1 test\n{title}{boundary}test a::new ... FAILED\ntest result: FAILED. 0 passed; " \
                           "1 failed; 0 ignored; 0 measured; 0 filtered out\n"
                    self.assertIn("test a::new ... FAILED", reds.log_lines(reds.plain(text)))
                    self.assertEqual(len(reds.plain(text).splitlines()), len(text.splitlines()))
                    self.assertEqual(reds.read(reds.plain(text)).failed, {"a::new"})

    def test_a_new_failure_behind_a_title_and_a_bare_cr_is_the_heads_own(self):
        # The review's case through the judge: the base fails a::old; the head fails it and a::new, printed after a
        # title that a bare CR ends. Read raw (as a cached log keeps it), the new failure is the head's own.
        summary = "test result: FAILED. 0 passed; 2 failed; 0 ignored; 0 measured; 0 filtered out"
        base = log("running 2 tests", "test a::old ... FAILED", summary.replace("2 failed", "1 failed"))
        head = log("running 2 tests", "test a::old ... FAILED", "\x1b]0;title\rtest a::new ... FAILED", summary)
        verdict = reds.classify(reds.plain(head), reds.plain(base), "cargo test", "feat-cmux-next run 1")
        self.assertTrue(verdict.own, verdict.reasons)
        self.assertIn("a::new", " ".join(verdict.reasons))


class BunFileOwnershipStaysInItsStep(unittest.TestCase):
    """cmux#41382's review F2 (test_reds.py:806): "The fallback takes file ownership from earlier steps. A passing
    a.test.ts in step 1 plus a headerless failure and FAIL a.test.ts in step 2 creates a spurious unnamed failure, so
    identical head and base logs are refused. The reverse can hide a later unnamed marker. Resolve ownership within the
    current step only.\""""

    PASSING_RUN = ["bun test v1.3.0", "test/a.test.ts:", "(pass) a > ok [1.00ms]", " 1 pass", " 0 fail"]
    NAMED_RUN = ["bun test v1.3.0", "test/a.test.ts:", "error: boom", "(fail) a > bad [1.00ms]", " 0 pass", " 1 fail"]
    HEADERLESS = ["bun test v1.3.0", "error: boom", "(fail) a > bad [1.00ms]", " 0 pass", " 1 fail",
                  "FAIL test/a.test.ts (exit 1)"]
    SILENT = ["bun test v1.3.0", "error: Cannot find module './gone'", " 0 pass", " 0 fail",
              "FAIL test/a.test.ts (exit 1)"]
    ERROR = "##[error]Process completed with exit code 1."

    def test_an_earlier_steps_passing_run_never_unnames_a_later_steps_named_failure(self):
        job = log(*step("bun one"), *self.PASSING_RUN, self.ERROR, *step("bun two"), *self.HEADERLESS, self.ERROR)
        found = reds.read(job)
        self.assertEqual((found.failed, found.unnamed, found.truncated), ({"a > bad"}, [], []))
        verdict = reds.classify(job, job, "web / tests")
        self.assertFalse(verdict.own, verdict.reasons)

    def test_an_earlier_steps_named_failure_never_hides_a_later_steps_unnamed_one(self):
        job = log(*step("bun one"), *self.NAMED_RUN, self.ERROR, *step("bun two"), *self.SILENT, self.ERROR)
        found = reds.read(job)
        self.assertEqual(found.unnamed, ["FAIL test/a.test.ts (exit 1)"])
        self.assertEqual([r for r in found.records if r[2] == "unnamed"], [(2, 1, "unnamed", "FAIL test/a.test.ts (exit 1)")])

    def test_a_headerless_failure_and_its_fail_line_in_one_step_are_that_steps_named_failure(self):
        # dep-fleet-6: "Add a headerless same-step FAIL row": the step's `(fail)` names the failure its own `FAIL file`
        # closes, so the failure is that step's, named, and the marker is no unnamed failure.
        job = log(*step("bun one"), *self.HEADERLESS, self.ERROR)
        found = reds.read(job)
        self.assertEqual((found.failed, found.unnamed, found.truncated), ({"a > bad"}, [], []))
        self.assertEqual(found.records, [(1, 1, "failed", "a > bad")])
        self.assertFalse(reds.classify(job, job, "web / tests").own)

    def test_a_passing_step_then_a_headerless_failure_and_its_fail_line_in_the_next(self):
        # The mirror: the earlier step passed (no `##[error]`, the next step followed), so none of its lines are read,
        # and the next step's headerless failure is its own and named.
        job = log(*step("bun one"), *self.PASSING_RUN, *step("bun two"), *self.HEADERLESS, self.ERROR)
        found = reds.read(job)
        self.assertEqual((found.failed, found.unnamed, found.truncated), ({"a > bad"}, [], []))
        self.assertEqual(found.records, [(1, 1, "failed", "a > bad")])
        self.assertEqual(reds.red_steps(job)[1:], [reds.lines_of(log(*self.HEADERLESS, self.ERROR))])
        self.assertFalse(reds.classify(job, job, "web / tests").own)


def growth(call, small, large, repeats=3, min_seconds=0.005):
    """CALL(LARGE)'s best CPU time over CALL(SMALL)'s, each sample repeating the call until it takes MIN_SECONDS (the
    same count at both sizes), best of REPEATS each, in turn: about LARGE/SMALL when linear."""
    import math
    import time

    def sample(size, loops):
        began = time.process_time()
        for _ in range(loops):
            call(size)
        return (time.process_time() - began) / loops
    loops = max(1, math.ceil(min_seconds / max(sample(small, 1), 1e-9)))
    best = {small: float("inf"), large: float("inf")}
    for _ in range(repeats):
        for size in (small, large):
            best[size] = min(best[size], sample(size, loops))
    return best[large] / max(best[small], 1e-9), best


class PlainCostsLinearInItsInput(unittest.TestCase):
    """The same greed as F1, as cost: an OSC body that ran to the next BEL or ST read the rest of the log from every
    `ESC ]` with no terminator, so a log of N unterminated openers cost N^2 (20,000 took 3 to 9 CPU s at cmux#41382's
    head; a PR's test output can print them). Each opener now reads to the next escape or line end. Linear is about
    10x for 10x the input and quadratic 100x; the bound is 30x, never seconds."""

    SHAPES = {"openers": "\x1b]x", "openers per line": "\x1b]xxxxx\n", "openers before an ST": "\x1b]0;t",
              "CSI introducers": "\x1b[", "stray terminators": "\x1b\\\x07"}

    def test_plain_is_linear_in_hostile_escapes(self):
        for name, shape in self.SHAPES.items():
            with self.subTest(shape=name):
                text = {n: shape * n for n in (2_000, 20_000)}
                ratio, best = growth(lambda n: reds.plain(text[n]), 2_000, 20_000)
                self.assertLess(ratio, 30, f"{name}: 10x the input took {ratio:.0f}x ({best})")


# --- the log-rewrite property test (cmux#41382's review: "a parser that over-reaches hides a new failure") ----------
# Escapes a terminal writes: CSI colours and cursor moves, OSC titles ended by BEL or by ST, OSC 8 hyperlinks.
INLINE_NOISE = ("\x1b[0m", "\x1b[31m", "\x1b[1;32m", "\x1b[38;5;208m", "\x1b[2K", "\x1b[1G", "\x1b]0;cargo test\x07",
                "\x1b]2;bun test\x1b\\", "\x1b]8;;https://example.invalid/x\x1b\\", "\x1b]8;;\x1b\\",
                "\x1b]8;id=1;file:///w/a.rs\x07")


def rewrite_case(seed: int) -> dict:
    """One job log of random steps (failed ones, and passing ones that print failure-shaped lines), each failure line
    known, with OSC/CSI noise inside lines, on lines of its own, unterminated, and opened before a failure line and
    closed after it (multiline), around every step boundary. Returns {"raw", "failed": [step's names], "unnamed":
    [step's unnamed lines], "lines": every failure line as printed, "never": names a passing step printed}."""
    rng = random.Random(seed)
    steps = [rng.random() < 0.75 for _ in range(rng.randint(1, 4))]
    steps[-1] = True  # the last step never passed (passed_steps)
    out: list[str] = []
    expected_failed: list[set] = []
    expected_unnamed: list[list] = []
    failure_lines: list[str] = []
    never: set = set()
    shapes: list[str] = []  # each step's: "passed", or its bun kind ("headerless" when a run of it printed no header)
    ERROR = "##[error]Process completed with exit code 1."

    def noisy(text: str) -> str:
        # Each escape between two characters of the line as printed, never inside another escape.
        cuts = sorted(rng.randint(0, len(text)) for _ in range(rng.choice((0, 0, 1, 2, 3))))
        pieces, last = [], 0
        for at in cuts:
            pieces += [text[last:at], rng.choice(INLINE_NOISE)]
            last = at
        return "".join(pieces) + text[last:]

    def noise_lines() -> list[str]:
        return [rng.choice(("\x1b]0;title only\x07", "\x1b]0;title only\x1b\\", "\x1b[0m", "\x1b]0;never closed",
                            "\x1b]8;;https://example.invalid\x1b\\link\x1b]8;;\x1b\\"))
                for _ in range(rng.choice((0, 0, 1, 2)))]

    def output(lines: list[str]) -> list[str]:
        """LINES with noise between them, and a multiline title opened before a line and closed lines later."""
        made: list[str] = []
        closing = None
        for text in lines:
            made += noise_lines()
            if rng.random() < 0.2:
                # An escape the line's own text follows across a line boundary, any of splitlines' (a bare CR from a
                # progress bar, a form feed, U+2028, ...): the reader splits there, so the line after it is the log's.
                opener = rng.choice(("\x1b]0;title", "\x1b]0;title\x07", "\x1b]8;;https://example.invalid/x",
                                     "\x1b[31m", ""))
                before = opener + rng.choice(SPLITLINES_BOUNDARIES)
            else:
                before = ""
            if closing is None and rng.random() < 0.15:
                made.append("\x1b]0;opening title")
                closing = rng.randint(1, 3)
            made.append(before + noisy(text))
            if closing is not None:
                closing -= 1
                if closing == 0:
                    made.append("closing title" + rng.choice(("\x07", "\x1b\\")))
                    closing = None
        if closing is not None:
            made.append("closing title\x07")
        return made + noise_lines()

    for number, failed in enumerate(steps):
        out += noise_lines() + step(f"fixture-step-{number}")
        lines: list[str] = []
        names: set = set()
        unnamed: list = []
        tag = f"s{number}"
        if not failed:
            # A passing step's negative cases: failure-shaped, and no reader's.
            lines += ["running 1 test", f"test tests::passing_{tag} ... FAILED",
                      "test result: FAILED. 0 passed; 1 failed; 0 ignored; 0 measured; 0 filtered out; finished in 0.01s",
                      "bun test v1.3.0", "test/a.test.ts:", "error: boom", f"(fail) a > passing_{tag} [1.00ms]",
                      " 0 pass", " 2 fail"]
            never |= {f"tests::passing_{tag}", f"test/a.test.ts > a > passing_{tag}"}
            out += output(lines)
            shapes.append("passed")
            continue
        for block in range(rng.randint(1, 3)):
            runner = rng.choice(("cargo", "pytest", "swift"))
            name = f"{tag}_{runner}_{block}"
            if runner == "cargo":
                shown = f"test tests::{name} ... FAILED"
                lines += ["running 2 tests", "test tests::ok ... ok", shown, "test result: FAILED. 1 passed; 1 failed; "
                          "0 ignored; 0 measured; 0 filtered out; finished in 0.01s"]
                names.add(f"tests::{name}")
            elif runner == "pytest":
                shown = f"FAILED tests/test_mod.py::test_{name} - assert 1 == 2"
                lines += ["============================= test session starts ==============================", shown,
                          "========================= 1 failed, 1 passed in 0.12s ========================="]
                names.add(f"tests/test_mod.py::test_{name}")
            else:
                shown = f"✘ Test {name}() recorded an issue at KitTests.swift:3:5: Expectation failed"
                lines += ["◇ Test run started.", shown, f"✘ Test {name}() failed after 0.010 seconds with 1 issue.",
                          "✘ Test run with 1 test in 1 suite failed after 0.100 seconds with 1 issue."]
                names.add(f"{name}()")
            failure_lines.append(shown)
        # One kind of bun run per step, so which file a `FAIL file` line closes is never ambiguous within the step.
        kind = rng.choice(("none", "named", "named", "pass", "silent"))
        shapes.append(kind)
        if kind == "named":
            for run in range(rng.randint(1, 2)):
                title = f"a > {tag}_bun_{run}"
                headed = rng.random() < 0.5
                if not headed:
                    # A headerless failure and the `FAIL file` that closes it, in one step: that step's, named.
                    shapes[-1] = "headerless"
                shown = f"(fail) {title} [1.00ms]"
                lines += ["bun test v1.3.0", *(["test/a.test.ts:"] if headed else []), "error: boom", shown,
                          " 0 pass", " 1 fail", *([] if headed else ["FAIL test/a.test.ts (exit 1)"])]
                names.add(f"test/a.test.ts > {title}" if headed else title)
                failure_lines.append(shown)
        elif kind == "pass":
            lines += ["bun test v1.3.0", "test/a.test.ts:", "(pass) a > ok [1.00ms]", " 1 pass", " 0 fail"]
        elif kind == "silent":
            marker = "FAIL test/a.test.ts (exit 1)"
            lines += ["bun test v1.3.0", "error: Cannot find module './gone'", " 0 pass", " 0 fail", marker]
            unnamed.append(marker)
            failure_lines.append(marker)
        out += output(lines + [ERROR])
        expected_failed.append(names)
        expected_unnamed.append(unnamed)
    return {"raw": log(*out), "failed": expected_failed, "unnamed": expected_unnamed, "lines": failure_lines,
            "never": never, "shapes": shapes}


def rewrite_violations(seed: int) -> list[str]:
    case = rewrite_case(seed)
    text = reds.plain(case["raw"])
    found: list[str] = []
    kept = reds.log_lines(text)
    found += [f"seed {seed}: plain() dropped the failure line {line!r}" for line in case["lines"] if line not in kept]
    # Each failed step's section (red_steps, past the lines before the first step) holds its own failures, no other's.
    sections = reds.red_steps(text)[1:]
    if len(sections) != len(case["failed"]):
        return found + [f"seed {seed}: {len(sections)} failed steps read, {len(case['failed'])} printed"]
    result = reds.read(text)
    bun = {(step - 1, name) for step, _, what, name in result.records if what == "failed"}
    marks = [(step - 1, line) for step, _, what, line in result.records if what == "unnamed"]
    for number, (names, unnamed, section) in enumerate(zip(case["failed"], case["unnamed"], sections)):
        read_here = reds.failed_names(section) | {name for at, name in bun if at == number}
        if read_here != names:
            found.append(f"seed {seed}: failed step {number} read {sorted(read_here)}, printed {sorted(names)}")
        if [line for at, line in marks if at == number] != unnamed:
            found.append(f"seed {seed}: failed step {number} read unnamed {[l for at, l in marks if at == number]}, "
                         f"printed {unnamed}")
    every = set().union(*case["failed"])
    if result.failed != every:
        found.append(f"seed {seed}: read() named {sorted(result.failed)}, the log printed {sorted(every)}")
    if leaked := result.failed & case["never"]:
        found.append(f"seed {seed}: a passing step's lines were read: {sorted(leaked)}")
    if sorted(result.unnamed) != sorted(line for lines in case["unnamed"] for line in lines):
        found.append(f"seed {seed}: unnamed {result.unnamed}, printed {case['unnamed']}")
    return found


class LogRewritesKeepEveryFailure(unittest.TestCase):
    """The detector for "a parser that over-reaches hides a new failure" (cmux#41382's review: "any rewrite of log text
    before judging must be checked for never dropping a failure line"): random OSC/CSI noise and step boundaries
    around known failure lines; every failure survives plain() and is read in its own step, and only there.
    TEST_REDS_REWRITE_SEEDS (default 400) sets how many seeds run, TEST_REDS_REWRITE_START the first; replay one with
    TEST_REDS_REWRITE_START=SEED TEST_REDS_REWRITE_SEEDS=1."""

    def test_every_failure_survives_plain_and_is_read_in_its_own_step(self):
        start = int(os.environ.get("TEST_REDS_REWRITE_START", "0"))
        count = int(os.environ.get("TEST_REDS_REWRITE_SEEDS", "400"))
        found = [v for seed in range(start, start + count) for v in rewrite_violations(seed)]
        self.assertEqual(found[:10], [], f"{len(found)} violations over {count} seeds")

    def test_the_generator_prints_what_it_says(self):
        # Non-vacuity: the cases hold each kind of noise, multiline titles, passing steps, and both bun ownerships.
        raw = "".join(rewrite_case(seed)["raw"] for seed in range(200))
        for piece in ("\x1b]0;opening title", "\x1b]0;never closed", "\x1b\\", "\x07", "\x1b[31m",
                      "passing_", "FAIL test/a.test.ts", "(pass) a > ok"):
            self.assertIn(piece, raw)
        for boundary in SPLITLINES_BOUNDARIES:  # an escape ended by each of the reader's line boundaries
            self.assertIn("\x1b]0;title" + boundary, raw, repr(boundary))
        # dep-fleet-6's headerless same-step FAIL row, both ways: a step that opens the log with it, and one after a
        # passing step.
        shapes = [rewrite_case(seed)["shapes"] for seed in range(200)]
        self.assertTrue(any(shape[0] == "headerless" for shape in shapes))
        self.assertTrue(any(("passed", "headerless") == pair for shape in shapes for pair in zip(shape, shape[1:])))


class ReadOncePerLog(unittest.TestCase):
    """A log is parsed once per process, however often the judge reads it (2026-11-06, cmux#36356 at 2c9f6957):
    base_red_excuse.py's window re-classified every log each time it grew, 50 reads of six 20 to 27 MB logs, 110 s
    of CPU, and land-judge's 120 s bound on the classifier refused the merge."""

    def setUp(self):
        reds._parsed.clear()
        self.addCleanup(reds._parsed.clear)

    def test_a_window_parses_each_log_once(self):
        head, base = HEAD_26346.read_text(), BASE_26346.read_text()
        older = base + "\n"  # another base run's log: another text
        parsed = []
        real = reds.parse_log

        def counting(log, bun=True):
            parsed.append(log)
            return real(log, bun)

        reds.parse_log = counting
        self.addCleanup(setattr, reds, "parse_log", real)
        # As compare_window does as the window grows: the newest, then the newest and an older one.
        first = reds.classify_any(head, [("feat-cmux-next run 1", base)], "cmux-next swift test")
        grown = reds.classify_any(head, [("feat-cmux-next run 1", base), ("feat-cmux-next run 2", older)],
                                  "cmux-next swift test")
        self.assertEqual([parsed.count(text) for text in (head, base, older)], [1, 1, 1])
        reds.parse_log = real
        reds._parsed.clear()
        fresh = reds.classify_any(head, [("feat-cmux-next run 1", base), ("feat-cmux-next run 2", older)],
                                  "cmux-next swift test")
        self.assertEqual((grown.own, grown.reasons, grown.shared), (fresh.own, fresh.reasons, fresh.shared))
        self.assertIsNotNone(first)

    def test_a_kept_read_is_the_callers_own_copy(self):
        log = HEAD_26346.read_text()
        mine = reds.read(log)
        mine.failed.add("a test that never ran")
        mine.crashes.append("a crash that never happened")
        again = reds.read(log)
        self.assertNotIn("a test that never ran", again.failed)
        self.assertNotIn("a crash that never happened", again.crashes)
        self.assertEqual((again.failed, again.crashes), (reds.parse_log(log).failed, reds.parse_log(log).crashes))

    def test_at_most_keep_parsed_logs_are_kept(self):
        for n in range(reds.KEEP_PARSED + 3):
            reds.read(f"✘ Test t{n}() failed after 0.1 seconds with 1 issue.\n")
        self.assertEqual(len(reds._parsed), reds.KEEP_PARSED)


if __name__ == "__main__":
    unittest.main()


class CutShortWordsAreWords(unittest.TestCase):
    """2026-11-22, cmuxterm-hq eb73df0c's 'build-fleet Go tests / go vet + go test' (job 137452468531) was refused
    "a crash, a cut-short run or a failure no parser names is never a base red", quoting `error: Path
    'docs/handbook/stalled-work-nobody-moves.md' not uptodate; will not remove from working tree.`: one of 54
    annotations actions/checkout printed at 02:37:42 narrowing a sparse checkout on a reused self-hosted workspace,
    which failed nothing. The job ran five more minutes and ended at 02:42:40 in a plain Go failure a comparison can
    name. The hang watchdog's words matched with `\\b`, so that file name's `stalled` read as the watchdog's word and
    the first annotation in the log pre-empted the real failure. Each word is read as a word: a path or a longer
    identifier that carries it is not it."""

    CHECKOUT = ["##[error]error: Path 'docs/handbook/%s' not uptodate; will not remove from working tree." % name
                for name in ("stalled-work-nobody-moves.md", "timeout-without-a-deadline.md",
                             "a-run-that-never-finished-its-sweep.md")]
    GO = ["--- FAIL: TestEveryStepModeReservesItsMeasuredDisk (0.00s)", "FAIL",
          "FAIL\tcmuxterm-hq/build-fleet/cmd/controller\t241.426s", "FAIL",
          "##[error]Process completed with exit code 1."]

    def test_a_checkout_annotation_naming_such_a_file_is_not_a_cut_short_run(self):
        self.assertEqual(reds.read(log(*self.CHECKOUT, *self.GO)).truncated, [])

    def test_the_watchdogs_own_words_are_still_a_cut_short_run(self):
        for line in ("##[error]go test timed out after 600s",
                     "##[error]the suite stalled: no output for 600s",
                     "##[error]hung test: TestX made no progress",
                     "##[error]TestX stopped by SIGKILL",
                     "##[error]cancelled test run",
                     "##[error]Timeout waiting for the controller",
                     "##[error]2 test(s) never finished"):
            with self.subTest(line=line):
                self.assertEqual(reds.read(log(line, *self.GO)).truncated, [line.removeprefix("##[error]")])


class AnAssertionMessageQuotingCrashWordsIsNotACrash(unittest.TestCase):
    """cmux#76419, run 47811592468: test_ci_pr_runner_pool's assertNotIn printed a whole workflow file whose comment
    quotes SwiftPM's "Exited with unexpected signal code N"; the log read as "the test process crashed (no signal
    named)" and land-judge refused a normal exit 1 with named failures."""

    FAILS = ("FAIL: test_b (m.T.test_b)\nTraceback (most recent call last):\n"
             "AssertionError: 'x' unexpectedly found in 'name: CI\\n# SwiftPM (\"Exited with unexpected signal code N\")'\n"
             "FAILED (failures=1)\n##[error]Process completed with exit code 1.\n")

    def test_crash_words_inside_an_assertion_message_are_no_crash(self):
        found = reds.read(self.FAILS)
        self.assertEqual(found.crashes, [])
        self.assertIn("test_b (m.T.test_b)", " ".join(found.failed))

    def test_the_same_words_on_their_own_line_still_crash(self):
        found = reds.read("error: Exited with unexpected signal code 11\n" + self.FAILS)
        self.assertTrue(found.crashes)

    def test_a_signal_exit_after_an_assertion_still_crashes(self):
        found = reds.read(self.FAILS.replace("exit code 1", "exit code 139"))
        self.assertTrue(found.crashes)


class UnittestOutputQuotingADiagnosticIsNotACrash(unittest.TestCase):
    """hq#26226, run 45717138906 job 139565977393: parallel_suite printed 4 FAILED modules, but a test's own output
    on its `name (mod.Cls.name) ... ` line quoted `crash report cmux-1.ips: EXC_BAD_ACCESS`, and the log read as
    "the test process crashed (no signal named)", so land-judge refused a normal exit 1 with named failures."""

    QUOTE = ("test_a_gone_app (m.RelaunchTests.test_a_gone_app) ...            ok fresh/first-launch 1 ms\n"
             "           ok library/base 0 ms: relaunched (was gone: crash report cmux-1.ips: EXC_BAD_ACCESS)\n"
             "ok\n")
    FAILS = ("FAIL: test_b (m.T.test_b)\nTraceback (most recent call last):\nAssertionError: 1 != 2\n"
             "FAILED module m: failures=1\n##[error]Process completed with exit code 1.\n")

    def test_a_quoted_diagnostic_in_a_tests_output_is_no_crash(self):
        found = reds.read(self.QUOTE + self.FAILS)
        self.assertEqual(found.crashes, [])
        self.assertIn("test_b (m.T.test_b)", " ".join(found.failed))

    def test_the_same_line_outside_a_test_still_crashes(self):
        found = reds.read("crash report cmux-1.ips: EXC_BAD_ACCESS\n" + self.FAILS)
        self.assertTrue(found.crashes)

    def test_a_fatal_python_error_in_a_tests_output_still_crashes(self):
        found = reds.read("test_a (m.T.test_a) ... Fatal Python error: Segmentation fault\n" + self.FAILS)
        self.assertTrue(found.crashes)

    def test_a_signal_exit_after_named_failures_still_crashes(self):
        found = reds.read(self.QUOTE + self.FAILS.replace("exit code 1", "exit code 139"))
        self.assertTrue(found.crashes)
