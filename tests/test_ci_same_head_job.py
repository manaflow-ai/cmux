#!/usr/bin/env python3
"""scripts/ci/same_head_job.py: a workflow's own job skips at a head where it already passed, and runs otherwise."""
from __future__ import annotations

import json
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))

import pr_router  # noqa: E402
import same_head_job  # noqa: E402

SHA = "a" * 40
JOB = "cmux-next App Store shelf (every listing installs and shows something)"
WF = "cmux-next-guards.yml"


def event(labels=(), action="reopened", fork=False):
    repo = {"full_name": "manaflow-ai/cmux"}
    return {"action": action, "pull_request": {
        "head": {"sha": SHA, "repo": {"full_name": "someone/cmux"} if fork else repo},
        "base": {"ref": "feat-cmux-next", "repo": repo},
        "labels": [{"name": n} for n in labels]}}


def job(conclusion="success", seconds=600, name=JOB, status="completed"):
    return {"name": name, "status": status, "conclusion": conclusion,
            "started_at": "2026-11-28T00:00:00Z", "completed_at": f"2026-11-28T00:{seconds // 60:02d}:{seconds % 60:02d}Z"}


def run(i):
    return {"id": i, "path": f".github/workflows/{WF}@refs/pull/1/merge", "created_at": "2026-11-28T00:00:00Z"}


def decide(ev, jobs_by_run, runs=None, moved=False, switch="1", current="99"):
    runs = runs if runs is not None else [run(i) for i in jobs_by_run]
    return same_head_job.decide(ev, JOB, WF, current, "manaflow-ai/cmux", "tok", switch,
                                runs_reader=lambda *a: runs,
                                jobs_reader=lambda r, *a: jobs_by_run.get(r["id"]),
                                moved=lambda *a: moved)


class SameHeadJobTests(unittest.TestCase):
    def test_skips_after_a_long_green_at_this_head(self):
        self.assertTrue(decide(event(), {5: [job()]})[0])

    def test_runs_after_a_red(self):
        self.assertFalse(decide(event(), {5: [job("failure")]})[0])

    def test_short_green_defers_to_older_run(self):
        self.assertTrue(decide(event(), {6: [job(seconds=20)], 5: [job()]})[0])
        self.assertFalse(decide(event(), {6: [job(seconds=20)], 5: [job("cancelled")]})[0])
        self.assertFalse(decide(event(), {6: [job(seconds=20)]})[0])

    def test_newest_run_decides(self):
        self.assertFalse(decide(event(), {6: [job("failure")], 5: [job()]})[0])

    def test_workflow_moved_or_unread_runs(self):
        self.assertFalse(decide(event(), {5: [job()]}, moved=True)[0])
        self.assertFalse(decide(event(), {5: [job()]}, moved=None)[0])

    def test_opt_outs_and_forks_run(self):
        self.assertFalse(decide(event(labels=["full-ci"]), {5: [job()]})[0])
        self.assertFalse(decide(event(), {5: [job()]}, switch="0")[0])
        self.assertFalse(decide(event(fork=True), {5: [job()]})[0])

    def test_unread_runs_or_jobs_run(self):
        self.assertFalse(decide(event(), {}, runs=[])[0])
        self.assertFalse(same_head_job.decide(event(), JOB, WF, "99", "manaflow-ai/cmux", "tok",
                                              runs_reader=lambda *a: None, jobs_reader=lambda *a: None,
                                              moved=lambda *a: False)[0])
        self.assertFalse(decide(event(), {5: None})[0])

    def test_current_run_and_other_workflows_ignored(self):
        self.assertFalse(decide(event(), {99: [job()]})[0])
        other = [{"id": 5, "path": ".github/workflows/ci.yml@x", "created_at": "2026-11-28T00:00:00Z"}]
        self.assertFalse(decide(event(), {5: [job()]}, runs=other)[0])



class JobsReceiptTests(unittest.TestCase):
    """A bounded jobs read proves reuse only when every distinct job was read."""

    @staticmethod
    def receipt(count, first=1, size=None):
        size = min(count, 100) if size is None else size
        return {"total_count": count, "jobs": [{"id": i} for i in range(first, first + size)]}

    def read(self, *responses):
        with patch.object(pr_router.head_tier, "read_with_spares",
                          side_effect=[(200, json.dumps(body), {}) for body in responses]) as request:
            jobs = pr_router.run_jobs({"id": 123}, "manaflow-ai/cmux", "tok")
            return jobs, request.call_count

    def test_complete_receipts_stop_at_the_exact_page(self):
        for count in (0, 1, 100, 101, 200, 300):
            with self.subTest(count=count):
                pages = [self.receipt(count, offset + 1, min(100, count - offset))
                         for offset in range(0, max(count, 1), 100)]
                jobs, calls = self.read(*pages)
                self.assertEqual(jobs, [row for page in pages for row in page["jobs"]])
                self.assertEqual(calls, len(pages))

    def test_over_budget_receipt_stops_after_one_read(self):
        self.assertEqual(self.read(self.receipt(301)), (None, 1))

    def test_missing_or_invalid_count_does_not_prove_any_jobs(self):
        for body in ({"jobs": [{"id": 1}]}, {"total_count": None, "jobs": []},
                     {"total_count": "1", "jobs": [{"id": 1}]},
                     {"total_count": True, "jobs": [{"id": 1}]},
                     {"total_count": -1, "jobs": []}):
            with self.subTest(body=body):
                self.assertEqual(self.read(body), (None, 1))

    def test_inconsistent_pages_cannot_prove_a_receipt(self):
        first = self.receipt(101)
        for second in (self.receipt(100, 101, 0), self.receipt(102, 101, 2),
                       self.receipt(101, 101, 0), self.receipt(101, 101, 2),
                       self.receipt(101, 100, 1)):
            with self.subTest(second=second):
                self.assertEqual(self.read(first, second), (None, 2))
        self.assertEqual(self.read(self.receipt(101, size=99)), (None, 1))

    def test_malformed_or_duplicate_rows_cannot_prove_a_receipt(self):
        for jobs in ([{"id": 1}, {"id": 1}], [{"id": 1}, {}],
                     [{"id": 1}, {"id": "2"}], [{"id": 1}, None]):
            with self.subTest(jobs=jobs):
                self.assertEqual(self.read({"total_count": 2, "jobs": jobs}), (None, 1))

if __name__ == "__main__":
    unittest.main()
