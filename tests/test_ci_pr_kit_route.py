#!/usr/bin/env python3
"""A landing pull request that touches the CmuxMobileKit tests' inputs runs the kit jobs (pr-pipeline.yml `ios` and
`ios macos`, ci/steps.toml ios-kit and ios-kit-macos) before the merge.

cmux#72470 (2026-12-01) took every pull request off the `ios` and `ios macos` jobs, and the affected landing tier
never routed them, so kit reds landed unseen and turned feat-cmux-next red afterwards (StressCodex, ChatJumpToTop,
WorkspacesMinuteTick and DevSwitches all landed that way). The router (cmux-infra `cmux/scripts/ci/pr_router.py`,
laid over scripts/ci at run time) writes a `kit` output for a landing head whose change routes ios-kit; pr-router.yml
passes it to pr-pipeline.yml, whose `ios` (cut to ios-kit: no app build, no phone cells) and `ios macos` jobs then
run on the pull request. This file guards the workflow half.
"""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tests"))
import test_ci_edit_events_start_no_runner as gh_expr  # noqa: E402  (its GitHub expression evaluator)


def landing_event(fork: bool = False) -> dict:
    event = gh_expr.pr_event("synchronize", "feat-cmux-next")
    event["pull_request"]["labels"] = [{"name": "ready-to-land"}]
    if fork:
        event["pull_request"]["head"]["repo"] = {"full_name": "someone/fork"}
    return event


def job_runs(workflow: dict, job: str, event: dict, inputs: dict, event_name: str = "pull_request") -> bool:
    context = gh_expr.github_context("pull_request", event)
    context["github"]["event_name"] = event_name
    context["inputs"] = inputs
    cond = gh_expr.condition(workflow["jobs"][job].get("if", "true"))
    return gh_expr.truthy(gh_expr.evaluate(cond, context, {"cancelled": False, "success": True}))


# What pr-router.yml hands pr-pipeline.yml on an affected-tier landing head: no table job (the tier routes none).
AFFECTED_INPUTS = {"jobs": "[]", "only": "", "web_browser_only": False, "ios_fast_skip": False}


class KitGateTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.pipeline = yaml.safe_load((ROOT / ".github/workflows/pr-pipeline.yml").read_text())
        cls.router_wf = yaml.safe_load((ROOT / ".github/workflows/pr-router.yml").read_text())

    def test_a_kit_landing_pull_request_runs_the_kit_jobs(self) -> None:
        # Red before the fix: the `ios` and `ios macos` jobs began with `github.event_name != 'pull_request' &&`,
        # so no input could run the kit before a merge.
        inputs = dict(AFFECTED_INPUTS, kit=True)
        for job in ("ios", "ios-macos"):
            with self.subTest(job=job):
                self.assertTrue(job_runs(self.pipeline, job, landing_event(), inputs),
                                f"a kit-touching landing PR (kit=true) must run pr pipeline / {job}")

    def test_without_the_kit_input_the_pull_request_skips_the_kit(self) -> None:
        for inputs in (dict(AFFECTED_INPUTS, kit=False), AFFECTED_INPUTS):
            for job in ("ios", "ios-macos"):
                with self.subTest(job=job, kit=inputs.get("kit")):
                    self.assertFalse(job_runs(self.pipeline, job, landing_event(), inputs))

    def test_a_fork_never_runs_the_kit(self) -> None:
        for job in ("ios", "ios-macos"):
            self.assertFalse(job_runs(self.pipeline, job, landing_event(fork=True), dict(AFFECTED_INPUTS, kit=True)),
                             f"a fork has no owned simulator: {job}")

    def test_a_push_still_runs_the_ios_jobs_as_before(self) -> None:
        inputs = {"jobs": '["ios"]', "only": "", "kit": False}
        for job in ("ios", "ios-macos"):
            self.assertTrue(job_runs(self.pipeline, job, landing_event(), inputs, event_name="push"), job)

    def test_a_pull_request_runs_only_the_kit_steps(self) -> None:
        # No app build and no phone cells on a pull request: the routed ios steps are cut to ios-kit.
        run = next(s for s in self.pipeline["jobs"]["ios"]["steps"]
                   if s.get("name") == "Run the routed ios steps (ci/steps.toml)")
        self.assertIn("PR_KIT_ONLY", run["env"])
        self.assertIn('n == "ios-kit"', run["run"])

    def test_the_router_passes_its_kit_output(self) -> None:
        self.assertEqual(self.router_wf["jobs"]["pipeline"]["with"]["kit"], "${{ needs.route.outputs.kit == 'true' }}")
        self.assertEqual(self.router_wf["jobs"]["route"]["outputs"]["kit"], "${{ steps.route.outputs.kit }}")
        self.assertEqual((self.pipeline.get("on") or self.pipeline[True])["workflow_call"]["inputs"]["kit"]["type"],
                         "boolean")


if __name__ == "__main__":
    unittest.main()
