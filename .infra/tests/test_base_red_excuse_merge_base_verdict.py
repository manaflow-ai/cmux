#!/usr/bin/env python3
"""base_red_excuse: a lost base job is no verdict, and the base's run at the merge-base commit is read before a red is
refused for having no base verdict.

cmux#78673 at 70789d6c (2026-12-09): main's run 48360744924 (cancelled) had job 148521543339 failed with no failed step
and no stored log; base_verdicts yielded it, its log read 404'd, and every judgement exited 3 for over an hour.
cmux#78613 and #78717 (2026-12-09) were refused "no feat-cmux-next run of its workflow has a verdict for it to compare
with": 165 PRs got that refusal in the 24 h before this change (land queue notices)."""
from __future__ import annotations

import sys
import unittest
import unittest.mock
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import base_red_excuse as bre  # noqa: E402

REPO, NAME = "manaflow-ai/cmux", "Changed test files run"
MERGE_BASE, HEAD = "b" * 40, "a" * 40


def job(job_id, run_id, conclusion="failure", last_step="failure"):
    steps = [{"name": "Set up job", "status": "completed", "conclusion": "success"},
             {"name": "Run package tests", "status": "completed",
              "conclusion": "success" if conclusion == "success" else last_step}]
    return {"id": job_id, "run_id": run_id, "name": NAME, "status": "completed", "conclusion": conclusion,
            "steps": steps}


def run(run_id, event="push", sha=MERGE_BASE, created="2026-12-01T10:00:00Z"):
    return {"id": run_id, "event": event, "head_branch": "feat-cmux-next", "status": "completed",
            "conclusion": "failure", "head_sha": sha, "created_at": created}


class Evidence:
    """The judgement's base: no stacked parent; QUERIED answers a head_sha query of the base's runs."""

    def __init__(self, runs, merge_base=MERGE_BASE):
        self.parent, self.verdict_repo, self.runs_at, self.mb, self.queries = None, REPO, runs, merge_base, []

    def merge_base(self, sha):
        return self.mb

    def runs(self, workflow):
        return []  # the base window, read before and with no verdict: none of the merge-base's runs here

    def queried(self, workflow, query, per_page):
        self.queries.append(query)
        sha = query.removeprefix("head_sha=")
        return [found for found in self.runs_at if found["head_sha"] == sha]


class NoJobReads:
    def json(self, route, **_):
        raise AssertionError(f"no job list is read when every list is kept: {route}")


class LostRunnerIsNoBaseVerdict(unittest.TestCase):
    def test_a_failed_job_with_no_failed_step_is_a_lost_runner(self):
        self.assertTrue(bre.runner_lost(job(1, 21, last_step=None)))
        # A step that ended cancelled or timed out is the job's own end: a verdict (OneVerdictCoversTheHeadsIdentity).
        self.assertFalse(bre.runner_lost(job(1, 21, last_step="cancelled")))
        self.assertFalse(bre.runner_lost(job(1, 21)))
        self.assertFalse(bre.runner_lost(job(1, 21, conclusion="success")))
        self.assertFalse(bre.runner_lost({"conclusion": "failure", "steps": []}))  # refused_at_setup's case

    def test_base_verdicts_pass_over_a_lost_job_for_the_older_verdict(self):
        evidence = bre.Evidence(REPO, "feat-cmux-next", NoJobReads())
        evidence.listed[7] = [run(21, event="workflow_dispatch"), run(20)]
        kept = {21: [job(3, 21, last_step=None)], 20: [job(2, 20)]}
        with unittest.mock.patch.object(bre, "kept_run_jobs", lambda repo, found: kept.get(found["id"])), \
                unittest.mock.patch.object(bre, "may_hold", lambda *a, **k: True), \
                unittest.mock.patch.object(bre, "cancelled_tier_without_verdict", lambda *a, **k: False):
            found = list(bre.base_verdicts(REPO, 7, NAME, NoJobReads(), evidence, {}, {}))
        self.assertEqual([(r["id"], j["id"]) for r, j in found], [(20, 2)])


class MergeBaseCommitVerdict(unittest.TestCase):
    def verdict(self, runs, jobs, merge_base=MERGE_BASE):
        evidence = Evidence(runs, merge_base)
        found = bre.merge_base_commit_verdict(HEAD, NAME, 7, NoJobReads(), evidence, dict(jobs), {})
        return found, evidence.queries

    def test_the_base_run_at_the_merge_base_commit_is_the_verdict(self):
        (found_run, found_job), queries = self.verdict([run(30)], {30: [job(2, 30)]})
        self.assertEqual((found_run["id"], found_job["id"]), (30, 2))
        self.assertEqual(queries, [f"head_sha={MERGE_BASE}"])

    def test_a_pass_there_is_a_verdict_too_so_the_red_stays_the_heads(self):
        (found_run, found_job), _ = self.verdict([run(30)], {30: [job(2, 30, conclusion="success")]})
        self.assertEqual(found_job["conclusion"], "success")  # compared below like any base pass: never excused

    def test_a_pull_request_run_at_that_commit_is_no_base_verdict(self):
        for event in bre.PR_EVENTS:
            with self.subTest(event=event):
                self.assertEqual(self.verdict([run(30, event=event)], {30: [job(2, 30)]})[0], (None, None))

    def test_a_lost_or_setup_refused_job_there_is_no_verdict(self):
        self.assertEqual(self.verdict([run(30)], {30: [job(2, 30, last_step=None)]})[0], (None, None))
        self.assertEqual(self.verdict([run(30)], {30: [{**job(2, 30), "steps": []}]})[0], (None, None))

    def test_a_run_at_another_commit_or_an_unread_merge_base_is_none(self):
        self.assertEqual(self.verdict([run(30, sha="c" * 40)], {30: [job(2, 30)]})[0], (None, None))
        found, queries = self.verdict([run(30)], {30: [job(2, 30)]}, merge_base="")
        self.assertEqual((found, queries), ((None, None), []))

    def test_at_most_merge_base_run_reads_runs_are_read(self):
        runs = [run(30 + n, created=f"2026-12-01T1{n}:00:00Z") for n in range(bre.MERGE_BASE_RUN_READS + 2)]
        oldest = runs[0]["id"]
        jobs = {found["id"]: [job(2, found["id"], last_step=None)] for found in runs}
        jobs[oldest] = [job(2, oldest)]  # the only verdict is past the read bound
        self.assertEqual(self.verdict(runs, jobs)[0], (None, None))


if __name__ == "__main__":
    unittest.main()
