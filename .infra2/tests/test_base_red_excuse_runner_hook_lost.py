#!/usr/bin/env python3
"""base_red_excuse: a red whose runner hook lost its pool machine is rerun, never the PR's own red.

hq#52781 at 07e0c576 (2026-12-09): 'Workflow file size' (job 148642627461) and 'Unbounded calls' (job 148642628452)
failed when box-hv-2 stopped answering; the classifier refused them as "not red on main" and the land stopped
own_red twice. The log lines below are those jobs' own."""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import base_red_excuse as bre  # noqa: E402

LOG = "\n".join([
    "2026-12-09T20:32:58.0999638Z cmux runner-hook: machine box-hv-2 holds the job's lease after 16 s",
    "2026-12-09T20:32:58.1483776Z ##[group]Run actions/checkout@11d5960a326750d5838078e36cf38b85af677262",
    "2026-12-09T20:32:58.1646911Z ##[group]Run '/opt/cmux-runner-slots-ctl-linux/bin/runner-hook.sh'",
    "2026-12-09T20:33:52.8468808Z ##[error]cmux runner-hook: worker lost: box-hv-2 stopped answering mid-step "
    "(silent for 51 s); the controller says job c61cd2bbe1a1d2cec503965d is running. The step's result is unknown, the "
    "job fails, and its lease is released.",
    "2026-12-09T20:33:52.8484915Z ##[error]Process completed with exit code 1.",
    "2026-12-09T20:33:53.3150072Z ##[error]cmux runner-hook: the job's machine box-hv-2 is gone (its session ended "
    "earlier in this job); this step did not run",
])
GONE_ONLY = ("2026-12-09T20:33:53.3150072Z ##[error]cmux runner-hook: the job's machine box-hv-2 is gone (its "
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
        self.assertIn("worker lost: box-hv-2 stopped answering mid-step", said)
        self.assertNotIsInstance(got.exception, bre.Infra)  # Infra's words stop the land own_red

    def test_a_step_that_did_not_run_is_rerun_too(self):
        with self.assertRaises(bre.Refused) as got:
            bre.lost_runner_log("manaflow-ai/cmuxterm-hq", "Unbounded calls", JOB, Github(GONE_ONLY))
        self.assertIn("this step did not run", str(got.exception))
        self.assertIn("was refused at setup by its runner", str(got.exception))

    def test_an_echoed_line_or_a_test_red_keeps_its_verdict(self):
        echoed = "2026-12-09T20:33:52Z echo 'cmux runner-hook: worker lost: x'\nFAIL: test_x (m.T.test_x)"
        self.assertEqual(bre.lost_runner_log("manaflow-ai/cmuxterm-hq", "tests", JOB, Github(echoed)), echoed)



# hq#53012 at 7deeeaa1 (run 48443900212, job 148802399556, 2026-12-10 00:56Z): the hook's prepare_job, GitHub's
# "Initialize containers" step, found no machine, so every step of the job's own was skipped. The lines are its own.
PREPARE_LOG = "\n".join([
    "2026-12-10T00:54:58.3386029Z Complete job name: Unbounded calls",
    "2026-12-10T00:54:59.7772139Z ##[group]Run '/opt/cmux-runner-slots-ctl-linux/bin/runner-hook.sh'",
    "2026-12-10T00:54:59.7795083Z shell: /usr/bin/bash --noprofile --norc -e -o pipefail {0}",
    "2026-12-10T00:54:59.7796720Z ##[endgroup]",
    "2026-12-10T00:55:00.3567703Z cmux runner-hook: asked the controller for a machine (job c6f89c7d39a30988ce95ad58)",
    "2026-12-10T00:56:01.7974139Z cmux runner-hook: waiting for a machine: job c6f89c7d39a30988ce95ad58 is queued (61 s)",
    "2026-12-10T00:56:03.3494648Z ##[error]cmux runner-hook: no machine took the job within 60 s; the lease request "
    "c6f89c7d39a30988ce95ad58 is cancelled and the job is re-run as infra",
    "2026-12-10T00:56:03.3509867Z ##[error]Process completed with exit code 1.",
    "2026-12-10T00:56:03.3636994Z ##[error]Executing the custom container implementation failed. Please contact your "
    "self hosted runner administrator.",
    "2026-12-10T00:56:03.5528259Z ##[group]Run '/opt/cmux-runner-slots-ctl-linux/bin/runner-hook.sh'",
    "2026-12-10T00:56:03.5547676Z ##[endgroup]",
    "2026-12-10T00:56:03.5743379Z Cleaning up orphan processes",
])
PREPARE_JOB = {"id": 148802399556, "conclusion": "failure", "steps": [
    {"number": 1, "name": "Set up job", "conclusion": "success", "status": "completed"},
    {"number": 2, "name": "Initialize containers", "conclusion": "failure", "status": "completed"},
    {"number": 3, "name": "Run actions/checkout@11d5960a326750d5838078e36cf38b85af677262", "conclusion": "skipped",
     "status": "completed"},
    {"number": 4, "name": "No new call that can block forever (ratchet)", "conclusion": "skipped",
     "status": "completed"},
    {"number": 8, "name": "Stop containers", "conclusion": "success", "status": "completed"},
    {"number": 9, "name": "Complete job", "conclusion": "success", "status": "completed"}]}


class PrepareJobRefused(unittest.TestCase):
    def test_no_machine_for_prepare_job_is_rerun_not_the_prs_red(self):
        with self.assertRaises(bre.Refused) as got:
            bre.lost_runner_log("manaflow-ai/cmuxterm-hq", "Unbounded calls", PREPARE_JOB, Github(PREPARE_LOG))
        said = str(got.exception)
        self.assertIn("was refused at setup by its runner", said)
        self.assertIn("no machine took the job within 60 s", said)
        self.assertNotIsInstance(got.exception, bre.Infra)

    def test_no_session_state_is_rerun_too(self):
        line = ("2026-12-10T01:40:00.0000000Z ##[error]cmux runner-hook: the runner sent no session state: prepare_job "
                "did not finish, so there is no machine to run this step on")
        with self.assertRaises(bre.Refused) as got:
            bre.lost_runner_log("manaflow-ai/cmuxterm-hq", "Polling guard", PREPARE_JOB, Github(line))
        self.assertIn("the runner sent no session state", str(got.exception))

    def test_a_refused_lease_and_an_ended_lease_step_are_rerun_too(self):
        # test_reds names both infra (RUNNER_HOOK_START, RUNNER_HOOK_INFRA); the land reruns only the setup words.
        for line in ("##[error]cmux runner-hook: the controller refused the job's lease: controller answered 503; "
                     "try again",
                     "##[error]cmux runner-hook: the lease-holding step 1 ended before this step"):
            with self.subTest(line=line), self.assertRaises(bre.Refused) as got:
                bre.lost_runner_log("manaflow-ai/cmuxterm-hq", "Polling guard", PREPARE_JOB,
                                    Github("2026-12-10T01:40:00.0000000Z " + line))
            self.assertIn("was refused at setup by its runner", str(got.exception))
            self.assertNotIsInstance(got.exception, bre.Infra)

    def test_a_failed_initialize_containers_step_is_a_refusal_at_setup_whatever_its_log_says(self):
        self.assertTrue(bre.refused_at_setup(PREPARE_JOB, PREPARE_LOG))
        self.assertTrue(bre.refused_at_setup(PREPARE_JOB))  # a base run read without its log is no verdict either

    def test_a_job_whose_containers_started_keeps_the_verdict_of_its_failed_step(self):
        steps = [dict(step, conclusion="success") for step in PREPARE_JOB["steps"]]
        steps[3]["conclusion"] = "failure"
        ran = ("2026-12-10T00:55:10.0000000Z ##[group]Run python3 tools/unbounded_calls.py --ratchet\n"
               "2026-12-10T00:55:12.0000000Z ##[error]Process completed with exit code 1.\n")
        self.assertFalse(bre.refused_at_setup(dict(PREPARE_JOB, steps=steps), ran))
        self.assertIsNone(bre.runner_hook_lost(ran))
        # A script that echoes the hook's words prints them bare, never as the runner's `##[error]`.
        self.assertIsNone(bre.runner_hook_lost("cmux runner-hook: no machine took the job within 60 s"))


if __name__ == "__main__":
    unittest.main()
