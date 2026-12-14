#!/usr/bin/env python3
"""ci-infra-overlay skips pull_request runs whose downstream overlay-dependent jobs all skip.

Every workflow that calls ci-infra-overlay.yml allocates a Linux runner to fetch ci-infra/stable
and upload an artifact for its downstream jobs. On a plain pull_request push into feat-cmux-next
(without full-ci / ready-to-land), land-tier and event-gated workflows skip all of their real
jobs; gating ci-infra-overlay on the union of its dependents' event-only conditions avoids
spinning up ~30+ idle overlay runners on every PR push.

Run: python3 tests/test_ci_infra_overlay_skips_idle_runs.py
"""

from __future__ import annotations

import sys
import unittest
from pathlib import Path

import yaml

sys.path.insert(0, str(Path(__file__).resolve().parent))
import test_ci_edit_events_start_no_runner as gh  # noqa: E402

WORKFLOWS = Path(__file__).resolve().parents[1] / ".github" / "workflows"

# Land-tier workflows where every overlay-dependent job skips plain feat-cmux-next PR pushes.
LAND_GATED_OVERLAYS = (
    "backend.yml",
    "billing.yml",
    "chat-open-perf-report.yml",
    "cloud-chief-machine.yml",
    "cloud-journey-pr.yml",
    "cloud-vm-guest-install.yml",
    "cloudflare-relay.yml",
    "cmux-cloud-cli.yml",
    "cmux-next-car-guards.yml",
    "cmux-next-hot-verify.yml",
    "cmux-next-pr-autofix.yml",
    "cmux-tui-spec.yml",
    "cmux-vm-clients.yml",
    "cmux-vm-cloud.yml",
    "cmux-vm.yml",
    "ios-e2e.yml",
    "iroh-v2.yml",
    "release-rails.yml",
    "session-move-tests.yml",
    "terminal-hang-diagnostics.yml",
    "test-ios.yml",
)

# Non-land-gated PR workflows whose overlay dependents skip plain feat-cmux-next PR pushes.
OTHER_IDLE_PR_OVERLAYS = (
    "cmux-next-batch.yml",
    "cmux-next-closes-issues.yml",
    "cmux-next-crash-class.yml",
    "cmux-next-ios-gestures.yml",
    "cmux-next-ios-pagedlist-stress.yml",
    "cmux-next-ios-verify-auto.yml",
    "cmux-next-merged-before-compile.yml",
    "cmux-tui-windows-check.yml",
    "docs-only-fallback.yml",
    "fleet-test-compile.yml",
    "web-validation.yml",
)


def has_overlay(workflow: str) -> bool:
    doc = yaml.safe_load((WORKFLOWS / workflow).read_text(encoding="utf-8"))
    return "ci-infra-overlay" in (doc.get("jobs") or {})


def overlay_if(workflow: str) -> str:
    doc = yaml.safe_load((WORKFLOWS / workflow).read_text(encoding="utf-8"))
    raw = doc["jobs"]["ci-infra-overlay"].get("if")
    assert raw is not None, f"{workflow}: ci-infra-overlay has no if:"
    return gh.condition(raw)


def eval_overlay(
    workflow: str,
    event_name: str = "pull_request",
    action: str = "synchronize",
    base: str = "feat-cmux-next",
    labels: tuple[str, ...] = (),
    added_label: str | None = None,
    draft: bool = False,
    merged: bool = False,
    changed_files: int = 5,
    head_repo: str = "manaflow-ai/cmux",
    ref: str = "refs/heads/feat-cmux-next",
    run_attempt: int = 1,
    variables: dict[str, str] | None = None,
) -> bool:
    if not has_overlay(workflow):
        # The workflow lays ci-stable in each job itself (.github/actions/ci-infra-lay, RFD 0284): no overlay job
        # takes a runner, idle or not.
        raise unittest.SkipTest(f"{workflow} has no ci-infra-overlay job")
    if event_name == "pull_request":
        event = gh.pr_event(action, base)
        event["pull_request"]["draft"] = draft
        event["pull_request"]["merged"] = merged
        event["pull_request"]["changed_files"] = changed_files
        event["pull_request"]["labels"] = [{"name": label} for label in labels]
        event["pull_request"]["head"]["repo"] = {"full_name": head_repo}
        event["pull_request"]["head"]["ref"] = "leo/feature"
        event["pull_request"]["user"] = {"type": "User", "login": "contributor"}
        if added_label is not None:
            event["label"] = {"name": added_label}
        context = gh.github_context(event_name, event)
    else:
        context = {
            "github": {
                "event_name": event_name,
                "event": {},
                "repository": "manaflow-ai/cmux",
                "repository_owner": "manaflow-ai",
                "base_ref": base,
                "ref": ref,
                "run_attempt": run_attempt,
            },
            "vars": {},
            "inputs": {},
        }
    context["github"]["repository_owner"] = "manaflow-ai"
    context["github"]["base_ref"] = base
    context["github"]["ref"] = ref
    context["github"]["run_attempt"] = run_attempt
    context["vars"] = dict(variables or {})
    return bool(gh.evaluate(overlay_if(workflow), context))


class CiInfraOverlayIdleSkipTests(unittest.TestCase):
    def test_land_gated_overlays_skip_plain_feat_cmux_next_pushes(self) -> None:
        for wf in LAND_GATED_OVERLAYS:
            for action in ("opened", "synchronize"):
                with self.subTest(workflow=wf, action=action):
                    self.assertFalse(eval_overlay(wf, action=action))
                    self.assertFalse(eval_overlay(wf, action=action, draft=True))

    def test_land_gated_overlays_run_when_dependents_can_run(self) -> None:
        for wf in LAND_GATED_OVERLAYS:
            with self.subTest(workflow=wf):
                self.assertTrue(
                    eval_overlay(wf, action="labeled", labels=("full-ci",), added_label="full-ci"),
                    f"{wf}: should run on full-ci labeled",
                )
                self.assertTrue(
                    eval_overlay(wf, base="main"),
                    f"{wf}: should run on PR into main",
                )
                self.assertTrue(
                    eval_overlay(wf, variables={"CI_LAND_TIER": "0"}),
                    f"{wf}: should run when CI_LAND_TIER=0",
                )
                self.assertTrue(
                    eval_overlay(wf, event_name="push"),
                    f"{wf}: should run on push",
                )

    def test_special_land_gated_events_keep_overlay_active(self) -> None:
        self.assertTrue(eval_overlay("cmux-next-hot-verify.yml", action="closed"))
        self.assertTrue(eval_overlay("cmux-next-hot-verify.yml", labels=("ready-to-land",)))
        self.assertTrue(eval_overlay("cmux-next-pr-autofix.yml", run_attempt=2))
        self.assertTrue(
            eval_overlay(
                "session-move-tests.yml",
                action="labeled",
                labels=("ready-to-land",),
                added_label="ready-to-land",
            )
        )
        self.assertFalse(eval_overlay("session-move-tests.yml", labels=("ready-to-land",)))

    def test_other_idle_pr_overlays_skip_plain_feat_cmux_next_pushes(self) -> None:
        prod_vars = {"CI_CONTROLLER_DOCS_FALLBACK_GATE": "1"}
        for wf in OTHER_IDLE_PR_OVERLAYS:
            with self.subTest(workflow=wf):
                self.assertFalse(eval_overlay(wf, action="synchronize", variables=prod_vars))

    def test_pagedlist_overlay_matches_stress_event_gate(self) -> None:
        if not has_overlay("cmux-next-ios-pagedlist-stress.yml"):
            self.skipTest("cmux-next-ios-pagedlist-stress.yml lays ci-stable in its jobs (RFD 0284)")
        doc = yaml.safe_load(
            (WORKFLOWS / "cmux-next-ios-pagedlist-stress.yml").read_text(encoding="utf-8")
        )
        overlay_if_expr = gh.condition(doc["jobs"]["ci-infra-overlay"]["if"])
        stress_if_expr = gh.condition(doc["jobs"]["stress"]["if"])
        self.assertEqual(overlay_if_expr, stress_if_expr)
        self.assertTrue(eval_overlay("cmux-next-ios-pagedlist-stress.yml", event_name="push"))
        self.assertTrue(
            eval_overlay("cmux-next-ios-pagedlist-stress.yml", event_name="workflow_dispatch")
        )
        self.assertFalse(
            eval_overlay("cmux-next-ios-pagedlist-stress.yml", event_name="pull_request")
        )
        self.assertFalse(eval_overlay("cmux-next-ios-pagedlist-stress.yml", event_name="schedule"))

    def test_other_overlays_run_on_their_active_events(self) -> None:
        self.assertTrue(eval_overlay("cmux-next-batch.yml", event_name="workflow_dispatch"))
        self.assertTrue(
            eval_overlay("cmux-next-batch.yml", variables={"CMUX_NEXT_BATCH_ENABLED": "1"})
        )
        self.assertTrue(
            eval_overlay(
                "cmux-next-ios-verify-auto.yml",
                event_name="workflow_dispatch",
                variables={"CI_EVAL_STEP_GATEWAY": "mac-gateway"},
            )
        )
        self.assertTrue(
            eval_overlay(
                "cmux-next-ios-verify-auto.yml",
                event_name="schedule",
                variables={"CI_EVAL_STEP_GATEWAY": "mac-gateway"},
            )
        )
        self.assertTrue(eval_overlay("docs-only-fallback.yml", changed_files=301, variables={"CI_CONTROLLER_DOCS_FALLBACK_GATE": "1"}))
        self.assertTrue(eval_overlay("docs-only-fallback.yml", variables={}))
        self.assertTrue(eval_overlay("cmux-next-closes-issues.yml", action="closed", merged=True))
        self.assertFalse(eval_overlay("cmux-next-closes-issues.yml", action="closed", merged=False))
        self.assertTrue(eval_overlay("cmux-next-merged-before-compile.yml", action="closed", merged=True))
        self.assertFalse(eval_overlay("cmux-next-merged-before-compile.yml", action="closed", merged=False))
        self.assertTrue(eval_overlay("web-validation.yml", event_name="push"))
        self.assertTrue(eval_overlay("cmux-next-ios-pagedlist-stress.yml", event_name="workflow_dispatch"))
        self.assertTrue(
            eval_overlay(
                "cmux-tui-windows-check.yml",
                action="labeled",
                labels=("full-ci",),
                added_label="full-ci",
            )
        )
        self.assertTrue(eval_overlay("cmux-next-crash-class.yml", base="main", event_name="push"))


if __name__ == "__main__":
    unittest.main()
