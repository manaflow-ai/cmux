#!/usr/bin/env python3
"""test_reds: a Swift Testing run's issue count, met by its tests' own closing lines as well as by its issue lines."""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import test_reds  # noqa: E402


class SwiftIssuesCountedByTheirTests(unittest.TestCase):
    """A Swift Testing run whose issue lines are fewer than its count, though each failed test's closing line is there
    (shard 9 of the full suite, 2026-12-25: 8 issues, 7 issue lines, tests with 1, 4 and 3)."""
    LOST_LINE = ("✘ Test held() recorded an issue at LiveResizeTests.swift:184:9: Expectation failed: a == 1",
                 "✘ Test held() recorded an issue at LiveResizeTests.swift:185:9: Expectation failed: b == 0",
                 "✘ Test held() failed after 1.593 seconds with 3 issues.",
                 "✘ Suite LiveResizeTests failed after 1.972 seconds with 3 issues.")

    def truncated(self, *lines):
        return test_reds.read("\n".join(lines)).truncated

    def test_an_issue_line_lost_to_other_output_leaves_every_failure_named(self):
        self.assertEqual(self.truncated(*self.LOST_LINE,
                                        "✘ Test run with 5 tests in 1 suite failed after 2.0 seconds with 3 issues."), [])

    def test_a_parametrised_test_counts_its_cases_issues(self):
        self.assertEqual(self.truncated(
            "✘ Test metrics(_:) recorded an issue with 1 argument preset → a at CloseTests.swift:9:3: Expectation failed",
            "✘ Test metrics(_:) with 5 test cases failed after 0.918 seconds with 3 issues.",
            "✘ Test run with 4 tests in 1 suite failed after 1.0 seconds with 3 issues."), [])

    def test_a_failure_no_test_closes_is_still_unnamed(self):
        self.assertEqual(len(self.truncated(
            *self.LOST_LINE, "✘ Test run with 5 tests in 1 suite failed after 2.0 seconds with 4 issues.")), 1)

    SUMMARY = "✘ Test run with 5 tests in 1 suite failed after 2.0 seconds with {} issues."
    SHARED = ("✘ Test old() recorded an issue at OldTests.swift:4:3: Expectation failed: a == b",
              "✘ Test old() failed after 0.010 seconds with 1 issue.")

    def test_a_new_parametrised_red_with_no_issue_line_stays_the_heads_beside_a_base_red(self):
        head = "\n".join((*self.SHARED, "✘ Test metrics(_:) with 5 test cases failed after 0.918 seconds with 3 issues.",
                          self.SUMMARY.format(4)))
        self.assertEqual(test_reds.read(head).failed, {"old()", "metrics(_:)"})
        verdict = test_reds.classify(head, "\n".join((*self.SHARED, self.SUMMARY.format(1))), "suites")
        self.assertTrue(verdict.own)
        self.assertIn("metrics(_:)", "; ".join(verdict.reasons))
        self.assertNotIn("not whole", "; ".join(verdict.reasons))

    def test_a_closing_line_printed_twice_covers_for_no_unnamed_failure(self):
        self.assertEqual(len(self.truncated(*self.LOST_LINE, *self.LOST_LINE[2:], self.SUMMARY.format(6))), 1)

    def test_totals_that_are_not_the_runs_count_leave_the_issue_lines_to_decide(self):
        self.assertEqual(len(self.truncated(*self.LOST_LINE, *self.SHARED[1:], self.SUMMARY.format(3))), 1)  # 4 of 3, 2 lines
        self.assertEqual(self.truncated(*self.LOST_LINE, *self.SHARED[1:], self.SUMMARY.format(2)), [])  # 2 lines for 2

    def test_one_run_never_lends_its_totals_to_the_next(self):
        run = "✘ Test run with 5 tests in 1 suite failed after 2.0 seconds with 3 issues."
        self.assertEqual(len(self.truncated(*self.LOST_LINE, run, run)), 1)


if __name__ == "__main__":
    unittest.main()
