#!/usr/bin/env python3
"""base_red_excuse: a red whose runner hook lost its pool machine is rerun, never the PR's own red.

hq#52781 at 07e0c576 (2026-12-09): 'Workflow file size' (job 148642627461) and 'Unbounded calls' (job 148642628452)
failed when owned-ovh-2 stopped answering; the classifier refused them as "not red on main" and the land stopped
own_red twice. The log lines below are those jobs' own."""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import base_red_excuse as bre  # noqa: E402

LOG = "\n".join([
    "2026-12-09T20:32:58.0999638Z cmux runner-hook: machine owned-ovh-2 holds the job's lease after 16 s",
    "2026-12-09T20:32:58.1483776Z ##[group]Run actions/checkout@11d5960a326750d5838078e36cf38b85af677262",
    "2026-12-09T20:32:58.1646911Z ##[group]Run '/opt/cmux-runner-slots-ctl-linux/bin/runner-hook.sh'",
    "2026-12-09T20:33:52.8468808Z ##[error]cmux runner-hook: worker lost: owned-ovh-2 stopped answering mid-step "
    "(silent for 51 s); the controller says job c61cd2bbe1a1d2cec503965d is running. The step's result is unknown, the "
    "job fails, and its lease is released.",
    "2026-12-09T20:33:52.8484915Z ##[error]Process completed with exit code 1.",
    "2026-12-09T20:33:53.3150072Z ##[error]cmux runner-hook: the job's machine owned-ovh-2 is gone (its session ended "
    "earlier in this job); this step did not run",
])
GONE_ONLY = ("2026-12-09T20:33:53.3150072Z ##[error]cmux runner-hook: the job's machine owned-ovh-2 is gone (its "
             "session ended earlier in this job); this step did not run")
JOB = {"id": 148642627461, "conclusion": "failure", "steps": [
    {"name": "Set up job", "conclusion": "success", "status": "completed"},
    {"name": "Run actions/checkout@11d5960a326750d5838078e36cf38b85af677262", "conclusion": "failure",
     "status": "completed"},
    {"name": "Post Run actions/checkout@11d5960a326750d5838078e36cf38b85af677262", "conclusion": "failure",
     "status": "completed"}]}


class Github:
    def __init__(self, log: str) -> None:
        self.text = log

    def log(self, repo, job):
        return self.text

    def json(self, path):
        return []


class RunnerHookLost(unittest.TestCase):
    def test_a_lost_pool_machine_is_rerun_not_the_prs_red(self):
        with self.assertRaises(bre.Refused) as got:
            bre.lost_runner_log("manaflow-ai/cmuxterm-hq", "Workflow file size", JOB, Github(LOG))
        said = str(got.exception)
        self.assertIn("was refused at setup by its runner", said)  # the land queue's LAND_SETUP_REFUSED: rerun once
        self.assertIn("worker lost: owned-ovh-2 stopped answering mid-step", said)
        self.assertNotIsInstance(got.exception, bre.Infra)  # Infra's words stop the land own_red

    def test_a_step_that_did_not_run_is_rerun_too(self):
        with self.assertRaises(bre.Refused) as got:
            bre.lost_runner_log("manaflow-ai/cmuxterm-hq", "Unbounded calls", JOB, Github(GONE_ONLY))
        self.assertIn("this step did not run", str(got.exception))
        self.assertIn("was refused at setup by its runner", str(got.exception))

    def test_an_echoed_line_or_a_test_red_keeps_its_verdict(self):
        echoed = "2026-12-09T20:33:52Z echo 'cmux runner-hook: worker lost: x'\nFAIL: test_x (m.T.test_x)"
        self.assertEqual(bre.lost_runner_log("manaflow-ai/cmuxterm-hq", "tests", JOB, Github(echoed)), echoed)


if __name__ == "__main__":
    unittest.main()
