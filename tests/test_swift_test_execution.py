#!/usr/bin/env python3

import pathlib
import subprocess
import sys
import tempfile
import unittest


ROOT = pathlib.Path(__file__).resolve().parents[1]
GUARD = ROOT / "scripts" / "ci" / "require_swift_test_execution.py"

# Trimmed from cmux-ci step 8ecab187bc5c2faaa0619580 (2026-12-22, the package lane): the second test process of
# CmuxRemoteLayerKit ended partway with status 0, and the lane said "All 1 suites passed."
FINISHED_PROCESS = """\
◇ Test run started.
↳ Testing Library Version: 2403
◇ Suite "Resize fences" started.
◇ Test "a full queue refuses at once, and the refused fence is released, not leaked" started.
✔ Test "a full queue refuses at once, and the refused fence is released, not leaked" passed after 0.001 seconds.
✔ Suite "Resize fences" passed after 0.972 seconds.
✔ Test run with 72 tests in 10 suites passed after 0.972 seconds.
"""
ENDED_PARTWAY = """\
◇ Test run started.
↳ Testing Library Version: 2403
◇ Test "SwiftUI's controls keep their ids, list what they take and hear a set text" started.
◇ Test aSetTextReachesASwiftUIBindingWithoutFocus() started.
✔ Test aSetTextReachesASwiftUIBindingWithoutFocus() passed after 0.998 seconds.
◇ Test aPressAnswersThatItWorkedAndIsDoneOnce(_:) started.
◇ Test case passing 1 argument kind → "button" to aPressAnswersThatItWorkedAndIsDoneOnce(_:) started.
"""
# An XCTest process with no test of the filter, as every bundle of a mixed package prints on a Mac.
EMPTY_XCTEST = """\
Test Suite 'Selected tests' started at 2026-12-22 19:18:40.001.
Test Suite 'CmuxConversationCoreTests.xctest' started at 2026-12-22 19:18:40.001.
Test Suite 'CmuxConversationCoreTests.xctest' passed at 2026-12-22 19:18:40.002.
\t Executed 0 tests, with 0 failures (0 unexpected) in 0.000 (0.000) seconds
Test Suite 'Selected tests' passed at 2026-12-22 19:18:40.002.
\t Executed 0 tests, with 0 failures (0 unexpected) in 0.000 (0.001) seconds
"""


class SwiftTestExecutionTests(unittest.TestCase):
    def run_guard(self, output: str, mode: str = "--log", *arguments: str) -> subprocess.CompletedProcess[str]:
        with tempfile.TemporaryDirectory() as directory:
            log = pathlib.Path(directory) / "swift.txt"
            log.write_text(output, encoding="utf-8")
            return subprocess.run(
                [sys.executable, str(GUARD), mode, str(log), *arguments],
                text=True, capture_output=True, check=False,
            )

    def test_accepts_supported_swift_testing_summaries(self) -> None:
        for summary in (
            "✔ Test run with 1 test passed after 0.001 seconds.",
            "✔ Test run with 11 tests in 1 suite passed after 1.230 seconds.",
            "✔ Test run with 11 tests in 2 suites passed after 1.230 seconds.",
            "\x1b[32m✔ Test run with 11 tests in 0 suites passed after 1.230 seconds.\x1b[0m",
            # A run whose only issues are known issues (withKnownIssue) passes.
            "━ Test run with 3 tests in 1 suite passed after 0.066 seconds with 1 known issue.",
        ):
            with self.subTest(summary=summary):
                result = self.run_guard(summary)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertGreater(int(result.stdout), 0)

    def test_a_process_that_ends_partway_with_status_0_is_no_pass(self) -> None:
        for name, output in {
            "after a finished process": FINISHED_PROCESS + ENDED_PARTWAY,
            "before a finished process": ENDED_PARTWAY + FINISHED_PROCESS,
            "after an empty XCTest process": EMPTY_XCTEST + FINISHED_PROCESS + EMPTY_XCTEST + ENDED_PARTWAY,
            "in color": FINISHED_PROCESS + ENDED_PARTWAY.replace("◇", "\x1b[90m◇\x1b[0m"),
            "behind a summary whose start the log lacks": FINISHED_PROCESS.split("\n", 1)[1] + ENDED_PARTWAY,
            "behind text a test printed with no newline": FINISHED_PROCESS + "loading..." + ENDED_PARTWAY,
        }.items():
            for arguments in ((), ("--skip-report", "/dev/null")):
                with self.subTest(name=name, arguments=arguments):
                    result = self.run_guard(output, "--log", *arguments)
                    self.assertNotEqual(result.returncode, 0, result.stdout)
                    self.assertIn("ended partway", result.stderr)
                    # the test that ended the process is named, and one that finished is not
                    self.assertIn("aPressAnswersThatItWorkedAndIsDoneOnce(_:)", result.stderr)
                    self.assertNotIn("aSetTextReachesASwiftUIBindingWithoutFocus", result.stderr)

    def test_a_skip_only_run_that_ends_partway_is_no_skip(self) -> None:
        # With no end line the skipped tests alone read as "every test skipped", which the lane lets pass.
        output = ('◇ Test run started.\n➜ Test a() skipped: "needs a display"\n◇ Test b() started.\n')
        result = self.run_guard(output, "--log", "--skip-report", "/dev/null")
        self.assertNotEqual(result.returncode, 0, result.stdout)

    def test_an_xctest_process_that_ends_partway_is_no_pass(self) -> None:
        output = FINISHED_PROCESS + """\
Test Suite 'Selected tests' started at 2026-12-22 19:18:40.001.
Test Suite 'PageTests' started at 2026-12-22 19:18:40.001.
Test Case '-[KitTests.PageTests testOpens]' started.
Test Case '-[KitTests.PageTests testOpens]' passed (0.001 seconds).
Test Case '-[KitTests.PageTests testCloses]' started.
"""
        result = self.run_guard(output)
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn("XCTest started 1 test run and finished none", result.stderr)
        self.assertIn("testCloses", result.stderr)
        self.assertNotIn("testOpens", result.stderr)

    def test_healthy_logs_of_several_processes_pass(self) -> None:
        one, two = FINISHED_PROCESS.splitlines(), FINISHED_PROCESS.replace("72 tests", "9 tests").splitlines()
        for name, output in {
            "one after another": EMPTY_XCTEST + FINISHED_PROCESS + EMPTY_XCTEST + FINISHED_PROCESS,
            "interleaved": "\n".join(line for pair in zip(one, two) for line in pair),
            "the same tests run again": FINISHED_PROCESS * 3,
            "a summary behind text a test printed with no newline":
                FINISHED_PROCESS.replace("✔ Test run with", "tick ✔ Test run with") + FINISHED_PROCESS,
            "a summary with known issues": FINISHED_PROCESS + FINISHED_PROCESS.replace("✔ Test run", "✘ Test run")
                .replace("0.972 seconds.\n", "0.972 seconds with 2 known issues.\n"),
            "a process whose filter matched no test": FINISHED_PROCESS
                + "◇ Test run started.\n✔ Test run with 0 tests in 0 suites passed after 0.001 seconds.\n",
        }.items():
            with self.subTest(name=name):
                result = self.run_guard(output)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout.strip(), "72")

    def test_an_interleaved_process_that_ends_partway_is_no_pass(self) -> None:
        one, two = FINISHED_PROCESS.splitlines(), ENDED_PARTWAY.splitlines()
        result = self.run_guard("\n".join(line for pair in zip(two, one) for line in pair))
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn("started 2 test runs and finished 1", result.stderr)

    def test_rejects_empty_zero_and_incomplete_runs(self) -> None:
        for output in (
            "",
            "Build complete! (1.0 secs.)\n",
            "◇ Test run started.\n✔ Test one() passed after 0.001 seconds.\n",
            "✔ Test run with 0 tests passed after 0.001 seconds.",
            "✔ Test run with 0 tests in 0 suites passed after 0.001 seconds.",
            "Test run with 4 tests in 2 suites",
            "Executed 0 tests, with 0 failures (0 unexpected) in 0.0 (0.0) seconds",
            "Test Suite 'ChildSuite' passed at 2026-09-23 00:00:00.000.\n"
            "Executed 1 test, with 0 failures (0 unexpected) in 0.0 (0.0) seconds\n",
        ):
            with self.subTest(output=output):
                result = self.run_guard(output)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("no completed nonzero", result.stderr)

    def test_xctest_only_package_can_have_zero_swift_testing_tests(self) -> None:
        result = self.run_guard(
            "Executed 1 test, with 0 failures (0 unexpected) in 0.0 (0.0) seconds\n"
            "Executed 3 tests, with 0 failures (0 unexpected) in 0.0 (0.0) seconds\n"
            "Test Suite 'All tests' passed at 2026-09-23 00:00:00.000.\n"
            "\n"
            "Executed 3 tests, with 0 failures (0 unexpected) in 0.0 (0.0) seconds\n"
            "✔ Test run with 0 tests passed after 0.001 seconds.\n"
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "3")

    def test_selected_xctest_run_requires_overall_completion(self) -> None:
        result = self.run_guard(
            "Test Suite 'Selected tests' passed at 2026-09-23 00:00:00.000.\n"
            "Executed 1 test, with 0 failures (0 unexpected) in 0.0 (0.0) seconds\n"
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "1")

    def test_xctest_skips_do_not_count_as_execution(self) -> None:
        for skipped, expected in ((1, 2), (3, 0)):
            with self.subTest(skipped=skipped):
                result = self.run_guard(
                    "Test Suite 'All tests' passed at 2026-09-23 00:00:00.000.\n"
                    f"Executed 3 tests, with {skipped} tests skipped and 0 failures "
                    "(0 unexpected) in 0.0 (0.0) seconds\n"
                )
                if expected:
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertEqual(result.stdout.strip(), str(expected))
                else:
                    self.assertNotEqual(result.returncode, 0)

    def test_failure_is_not_erased_by_a_later_passing_summary(self) -> None:
        for failure in (
            "✘ Test run with 2 tests in 1 suite failed after 1.0 seconds with 1 issue.",
            "Executed 2 tests, with 1 failure (0 unexpected) in 0.0 (0.0) seconds",
            "Executed 2 tests, with 0 failures (1 unexpected) in 0.0 (0.0) seconds",
            "Test Suite 'All tests' failed at 2026-09-23 00:00:00.000.",
            "Test Suite 'Selected tests' failed at 2026-09-23 00:00:00.000.",
        ):
            with self.subTest(failure=failure):
                result = self.run_guard(failure + "\n✔ Test run with 3 tests passed after 1.0 seconds.\n")
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("fail", result.stderr)

    def test_discovery_preserves_top_level_and_module_qualified_suites(self) -> None:
        result = self.run_guard(
            "FirstTests.Suite/testOne()\nFirstTests.Suite/testTwo()\n"
            "SecondTests.Suite/testThree()\nFirstTests.topLevel()\n",
            "--list-filters",
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.splitlines(), [
            r"^FirstTests\.Suite/", r"^FirstTests\.topLevel\(\)($|/)",
            r"^SecondTests\.Suite/",
        ])

    def test_discovery_fails_closed_on_unrecognized_or_empty_output(self) -> None:
        for output in ("", "FirstTests.Suite/testOne()\nunrecognized new test record\n"):
            with self.subTest(output=output):
                result = self.run_guard(output, "--list-filters")
                self.assertNotEqual(result.returncode, 0)

    def test_discovery_validates_every_requested_filter(self) -> None:
        discovery = "FirstTests.Suite/testOne()\nSecondTests.Other/testTwo()\n"
        matching = self.run_guard(discovery, "--list-filters", "--require-filter", "Suite", "--require-filter", r"^SecondTests\.Other/")
        self.assertEqual(matching.returncode, 0, matching.stderr)
        missing = self.run_guard(discovery, "--list-filters", "--require-filter", "Suite", "--require-filter", "MissingTests")
        self.assertNotEqual(missing.returncode, 0)
        self.assertIn("no discovered test matches", missing.stderr)


if __name__ == "__main__":
    unittest.main()
