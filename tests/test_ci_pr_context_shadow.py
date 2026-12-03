#!/usr/bin/env python3
"""scripts/ci/pr_context_shadow.py sorts a head's skipped jobs without dropping any job that ran."""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts/ci"))
import pr_context_shadow as shadow  # noqa: E402


def cr(name: str, conclusion: str, suite: int) -> dict:
    return {"name": name, "conclusion": conclusion, "check_suite": {"id": suite}}


class ClassifyTest(unittest.TestCase):
    def test_sorts_whole_inner_and_other_skips(self):
        runs = [{"check_suite_id": 1, "path": ".github/workflows/cmux-next.yml"},
                {"check_suite_id": 2, "path": ".github/workflows/pr-router.yml"}]
        checks = [cr("a", "skipped", 1), cr("b", "skipped", 1), cr("c", "skipped", 1),
                  cr("route", "success", 2),
                  cr("pr pipeline / linux", "success", 2), cr("pr pipeline / macos", "skipped", 2),
                  cr("web / lint", "skipped", 2),
                  cr("size-budget", "skipped", 2)]
        got = shadow.classify(runs, checks)
        self.assertEqual((got["created"], got["skipped"], got["ran"]), (8, 6, 2))
        self.assertEqual((got["whole_run_skipped"], got["whole_runs"]), (3, 1))
        self.assertEqual(got["inner_skipped"], 1)  # macos: its caller ran linux
        self.assertEqual(got["other_skipped"], 2)  # web / lint (caller never ran) and size-budget
        self.assertEqual(got["would_create"], 8 - 3 - 1 + 1)

    def test_never_drops_a_job_that_ran(self):
        runs = [{"check_suite_id": 1, "path": "x.yml"}]
        checks = [cr("p / a", "success", 1), cr("p / b", "failure", 1), cr("p / c", "skipped", 1)]
        got = shadow.classify(runs, checks)
        self.assertGreaterEqual(got["would_create"], got["ran"])
        self.assertEqual(got["would_create"], 2)

    def test_total_adds_rows(self):
        rows = [shadow.classify([], [cr("a", "skipped", 9)]), shadow.classify([], [cr("b", "success", 9)])]
        t = shadow.total(rows)
        self.assertEqual((t["heads"], t["created"], t["skipped"], t["would_create"]), (2, 2, 1, 2))


if __name__ == "__main__":
    unittest.main()
