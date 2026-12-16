#!/usr/bin/env python3
"""A red whose run is being rerun is no verdict yet: judge() says "still running" (exit 3), never "not excused".

hq#56109 at 58d69e85 (2026-12-13): run 49073128893's attempt 1 failed 'polling-guard' at 05:46Z; attempt 2 started at
06:06Z. Each job name keeps its newest attempt (last_real_jobs), so the failed job was replaced by the running one,
no failed job was left, and the land stopped as "not excused: no failed job found on the head to compare with the
base", which the land queue records as the PR's own red.
"""
from __future__ import annotations

import io
import sys
import unittest
from contextlib import redirect_stderr
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
sys.path.insert(0, str(ROOT / "tests"))

import base_red_excuse as excuse  # noqa: E402
from test_base_red_excuse import HEAD, REPO, SupersededRunGitHub, failed_job, head_run  # noqa: E402


def attempt(api_record: dict, number: int, **changed) -> dict:
    """A GitHub REST job record (`failed_job`) at run attempt `number`: an API response, not a workflow job."""
    return {**api_record, "run_attempt": number, **changed}


class RerunStillRunning(unittest.TestCase):
    def setUp(self):
        self.gh = SupersededRunGitHub()
        first = attempt(failed_job(1, 30, HEAD, name="polling-guard"), 1)
        rerun = attempt(failed_job(2, 30, HEAD, name="polling-guard"), 2, status="in_progress", conclusion=None,
                        steps=[])
        self.gh.jobs = {1: first, 2: rerun}
        self.gh.listed = [head_run(30, None, 1, name="Polling guard", status="in_progress", run_attempt=2)]

    def judge(self):
        return excuse.judge(REPO, "feat-cmux-next", HEAD, [30], self.gh)

    def test_56109_a_red_under_a_running_rerun_is_no_verdict_yet(self):
        with self.assertRaises(excuse.StillRunning) as caught:
            self.judge()
        self.assertNotIsInstance(caught.exception, excuse.Refused)  # never "not excused"
        self.assertIn("run 30", str(caught.exception))
        self.assertIn("polling-guard", str(caught.exception))

    def test_main_exits_3_not_judged(self):
        err = io.StringIO()
        with mock.patch.object(excuse, "GitHub", lambda: self.gh), redirect_stderr(err):
            code = excuse.main(["--repo", REPO, "--base", "feat-cmux-next", "--sha", HEAD, "--run", "30"])
        self.assertEqual(code, 3, err.getvalue())
        self.assertTrue(err.getvalue().startswith("not judged: still running:"), err.getvalue())

    def test_a_rerun_that_failed_again_is_judged_as_before(self):
        self.gh.jobs[2] = attempt(failed_job(2, 30, HEAD, name="polling-guard"), 2)
        try:
            self.judge()
        except excuse.StillRunning as error:  # pragma: no cover - the failure being guarded against
            self.fail(f"a completed rerun read as still running: {error}")
        except excuse.Refused:
            pass  # judged: refused or excused on its log, as any failure

    def test_a_run_with_nothing_running_and_no_failure_still_refuses(self):
        self.gh.jobs = {1: attempt(failed_job(1, 30, HEAD, name="polling-guard"), 1, conclusion="success")}
        with self.assertRaisesRegex(excuse.Refused, "no failed job found"):
            self.judge()


if __name__ == "__main__":
    unittest.main()
