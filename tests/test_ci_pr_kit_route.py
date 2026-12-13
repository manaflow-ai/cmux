#!/usr/bin/env python3
"""A landing pull request that touches the CmuxMobileKit tests' inputs runs the kit job (pr-pipeline.yml `ios` and
`ios macos`, ci/steps.toml ios-kit and ios-kit-macos) before the merge.

cmux#72470 (2026-12-01) took every pull request off the `ios` and `ios macos` jobs, and the affected landing tier
never routed them, so kit reds landed unseen and turned feat-cmux-next red afterwards (StressCodex, ChatJumpToTop,
WorkspacesMinuteTick and DevSwitches all landed that way). The router's kit gate (pr_router.py kit_gate) starts the
kit on a landing head whose change routes ios-kit, and only the kit steps: no app build, no phone cells.
"""
from __future__ import annotations

import copy
import os
import sys
import unittest
from pathlib import Path
from unittest import mock

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
sys.path.insert(0, str(ROOT / "tests"))
import head_tier  # noqa: E402
import pr_router  # noqa: E402
import test_ci_edit_events_start_no_runner as gh_expr  # noqa: E402  (its GitHub expression evaluator)

KIT_FILE = "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileAgentChat/ChatTranscriptList.swift"
AFFECTED = ("cheap", head_tier.LAND_AFFECTED_REASON + ": the full tier runs once an hour")
ASKED = ("cheap", head_tier.LAND_ASK_REASON + ": a later push of a ready-to-land pull request runs the cheap tier")
FULL = ("full", "ready-to-land added")
DRAFT = ("cheap", "draft")


def landing_event(labels: tuple[str, ...] = ("ready-to-land",), fork: bool = False) -> dict:
    event = gh_expr.pr_event("synchronize", "feat-cmux-next")
    event["pull_request"]["labels"] = [{"name": name} for name in labels]
    if fork:
        event["pull_request"]["head"]["repo"] = {"full_name": "someone/fork"}
    return event


def kit_gate(event: dict, files: list[str] | None, decided: tuple[str, str]) -> bool:
    gate = getattr(pr_router, "kit_gate", None)
    if gate is None:  # before the kit gate the router had no way to start the kit on a pull request
        return False
    return gate(event, files, decided)[0]


def job_runs(workflow: dict, job: str, event: dict, inputs: dict) -> bool:
    context = gh_expr.github_context("pull_request", event)
    context["inputs"] = inputs
    cond = gh_expr.condition(workflow["jobs"][job].get("if", "true"))
    return gh_expr.truthy(gh_expr.evaluate(cond, context, {"cancelled": False, "success": True}))


class KitGateTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.pipeline = yaml.safe_load((ROOT / ".github/workflows/pr-pipeline.yml").read_text())
        cls.router_wf = yaml.safe_load((ROOT / ".github/workflows/pr-router.yml").read_text())

    def pipeline_inputs(self, event: dict, files: list[str], decided: tuple[str, str]) -> dict:
        """What pr-router.yml hands pr-pipeline.yml for this head: the affected tier routes no table job."""
        table = pr_router.table_jobs_routed(pr_router.load_manifest(), files, full=decided[0] == "full")
        with_ = self.router_wf["jobs"]["pipeline"]["with"]
        inputs = {"jobs": str(table).replace("'", '"'), "only": "", "web_browser_only": False,
                  "ios_fast_skip": False}
        if "kit" in with_:
            inputs["kit"] = kit_gate(event, files, decided)
        return inputs

    def test_a_kit_touching_landing_pull_request_runs_the_kit_jobs(self) -> None:
        # Red before the fix: the affected and land-ask tiers route no table job, and the `ios` and `ios macos`
        # jobs began with `github.event_name != 'pull_request' &&`, so the kit never ran before a merge.
        for decided in (AFFECTED, ASKED, FULL):
            with self.subTest(decided=decided[1]):
                event = landing_event()
                inputs = self.pipeline_inputs(event, [KIT_FILE], decided)
                self.assertTrue(job_runs(self.pipeline, "ios", event, inputs),
                                "a kit-touching landing PR must run pr pipeline / ios (the kit's simulator tests)")
                self.assertTrue(job_runs(self.pipeline, "ios-macos", event, inputs),
                                "a kit-touching landing PR must run pr pipeline / ios macos (the kit's swift test)")

    def test_the_router_starts_the_pipeline_for_the_kit(self) -> None:
        self.assertTrue(kit_gate(landing_event(), [KIT_FILE], AFFECTED))
        self.assertTrue(kit_gate(landing_event(), None, AFFECTED), "unknown files route more, never less")
        start, why = ["cmux-next-fast-gates.yml"], {}
        self.assertTrue(pr_router.kit_start(landing_event(), [KIT_FILE], AFFECTED, start, why))
        self.assertIn("pr-pipeline.yml", start)
        self.assertIn("kit", why["pr-pipeline.yml"])

    def test_other_heads_keep_the_kit_off(self) -> None:
        event = landing_event()
        self.assertFalse(kit_gate(event, ["docs/a.md"], AFFECTED), "a change off the kit's inputs")
        self.assertFalse(kit_gate(event, ["web/app/page.tsx"], FULL), "a change off the kit's inputs")
        self.assertFalse(kit_gate(landing_event(labels=()), [KIT_FILE], DRAFT), "a cheap head before land asks")
        self.assertFalse(kit_gate(landing_event(fork=True), [KIT_FILE], FULL), "a fork has no owned simulator")
        with mock.patch.dict(os.environ, {"CI_KIT_ON_PR": "0"}):
            self.assertFalse(kit_gate(event, [KIT_FILE], AFFECTED), "vars.CI_KIT_ON_PR=0 turns the gate off")

    def test_without_the_gate_the_pull_request_still_skips_the_kit(self) -> None:
        event = landing_event()
        inputs = self.pipeline_inputs(event, ["docs/a.md"], AFFECTED)
        self.assertFalse(job_runs(self.pipeline, "ios", event, inputs))
        self.assertFalse(job_runs(self.pipeline, "ios-macos", event, inputs))
        fork = landing_event(fork=True)
        self.assertFalse(job_runs(self.pipeline, "ios", fork, dict(inputs, kit=True)))

    def test_a_push_still_runs_the_ios_job_as_before(self) -> None:
        push = copy.deepcopy(landing_event())
        context = gh_expr.github_context("pull_request", push)
        context["github"]["event_name"] = "push"
        context["inputs"] = {"jobs": '["ios"]', "only": "", "kit": False}
        for job in ("ios", "ios-macos"):
            cond = gh_expr.condition(self.pipeline["jobs"][job]["if"])
            self.assertTrue(gh_expr.truthy(gh_expr.evaluate(cond, context, {"cancelled": False})), job)

    def test_a_pull_request_runs_only_the_kit_steps(self) -> None:
        # No app build and no phone cells on a pull request: the routed ios steps are cut to ios-kit.
        run = next(s for s in self.pipeline["jobs"]["ios"]["steps"]
                   if s.get("name") == "Run the routed ios steps (ci/steps.toml)")
        self.assertIn("PR_KIT_ONLY", run["env"])
        self.assertIn("ios-kit", run["run"])

    def test_the_router_passes_the_gate(self) -> None:
        self.assertEqual(self.router_wf["jobs"]["pipeline"]["with"]["kit"], "${{ needs.route.outputs.kit == 'true' }}")
        self.assertEqual(self.router_wf["jobs"]["route"]["outputs"]["kit"], "${{ steps.route.outputs.kit }}")
        self.assertEqual((self.pipeline.get("on") or self.pipeline[True])["workflow_call"]["inputs"]["kit"]["type"], "boolean")


if __name__ == "__main__":
    unittest.main()
