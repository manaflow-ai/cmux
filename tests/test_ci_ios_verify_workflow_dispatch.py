"""Explicit workflow_dispatch of cmux-next-ios-verify-auto.yml runs even when CI_IOS_VERIFY_AUTO=0.

vars.CI_IOS_VERIFY_AUTO=0 pauses automatic pull_request/schedule/catch-up runs. Before this fix,
verify-fleet also gated workflow_dispatch on CI_IOS_VERIFY_AUTO != '0', so manual dispatches
(e.g. run 52126485668 on PR #87970) silently skipped in 3s while land-judge still required Visual-diff.
Detached steps from an explicit dispatch also need resume (check_run) to run when CI_IOS_VERIFY_AUTO=0.
"""

from __future__ import annotations

import sys
import unittest
from pathlib import Path

import yaml

sys.path.insert(0, str(Path(__file__).resolve().parent))
import test_ci_edit_events_start_no_runner as gh  # noqa: E402

WORKFLOW = Path(__file__).resolve().parents[1] / ".github/workflows/cmux-next-ios-verify-auto.yml"
DOC = yaml.safe_load(WORKFLOW.read_text())
LIVE_VARS = {"CI_EVAL_STEP_GATEWAY": "mac-gateway"}


def ctx(event_name: str, event: dict, ref: str = "refs/heads/feat-cmux-next", **variables: str) -> dict:
    c = gh.github_context(event_name, gh.pr_event("opened", "feat-cmux-next"))
    c["github"]["event"] = event
    c["github"]["ref"] = ref
    c["vars"] = {**LIVE_VARS, **variables}
    return c


class IosVerifyWorkflowDispatchTest(unittest.TestCase):
    def test_explicit_workflow_dispatch_runs_when_auto_is_paused(self) -> None:
        verify_if = gh.condition(DOC["jobs"]["verify-fleet"]["if"])
        catch_up_if = gh.condition(DOC["jobs"]["catch-up"]["if"])
        requeue_if = gh.condition(DOC["jobs"]["requeue"]["if"])

        dispatch_ctx = ctx("workflow_dispatch", {}, CI_IOS_VERIFY_AUTO="0")
        self.assertTrue(bool(gh.evaluate(verify_if, dispatch_ctx)))
        # catch-up and requeue remain paused when AUTO=0.
        self.assertFalse(bool(gh.evaluate(catch_up_if, dispatch_ctx)))
        self.assertFalse(bool(gh.evaluate(requeue_if, dispatch_ctx)))

        # Still guarded by gateway var and feat-cmux-next ref.
        self.assertFalse(bool(gh.evaluate(verify_if, ctx("workflow_dispatch", {}, CI_EVAL_STEP_GATEWAY="", CI_IOS_VERIFY_AUTO="0"))))
        self.assertFalse(bool(gh.evaluate(verify_if, ctx("workflow_dispatch", {}, ref="refs/heads/main", CI_IOS_VERIFY_AUTO="0"))))

    def test_resume_runs_for_detached_steps_when_auto_is_paused(self) -> None:
        resume_if = gh.condition(DOC["jobs"]["resume"]["if"])
        resume_event = {"check_run": {"name": "cmux ios verify step sim 1/2", "pull_requests": [{"number": 87970}]}}
        self.assertTrue(bool(gh.evaluate(resume_if, ctx("check_run", resume_event, CI_IOS_VERIFY_AUTO="0"))))
        other_event = {"check_run": {"name": "some other check", "pull_requests": [{"number": 87970}]}}
        self.assertFalse(bool(gh.evaluate(resume_if, ctx("check_run", other_event, CI_IOS_VERIFY_AUTO="0"))))

    def test_automatic_pr_and_schedule_stay_paused_when_auto_is_zero(self) -> None:
        request_if = gh.condition(DOC["jobs"]["request"]["if"])
        requeue_if = gh.condition(DOC["jobs"]["requeue"]["if"])
        pr_event = gh.pr_event("labeled", "feat-cmux-next")
        pr_event["label"] = {"name": "ready-to-land"}
        pr_ctx = gh.github_context("pull_request", pr_event)
        pr_ctx["vars"] = {**LIVE_VARS, "CI_IOS_VERIFY_AUTO": "0"}
        self.assertFalse(bool(gh.evaluate(request_if, pr_ctx)))
        self.assertFalse(bool(gh.evaluate(requeue_if, ctx("schedule", {}, CI_IOS_VERIFY_AUTO="0"))))


if __name__ == "__main__":
    unittest.main()
