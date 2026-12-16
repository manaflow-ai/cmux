#!/usr/bin/env python3
"""A workflow that only a dispatch starts can be dispatched: GitHub knows it.

GitHub registers a workflow file once it is on the default branch (main) or once an event has started a run of it.
A file only on feat-cmux-next whose triggers are workflow_dispatch (and workflow_call) never starts a run, so
GET .../actions/workflows/NAME/runs and POST .../dispatches answer 404: cmux-next-hourly-full-tier.yml never ran
from #58074 (2026-11-26) on, every post-merge tick logged "hourly full tier kick skipped: ... Not Found (HTTP 404)"
(job 140039772251) and passed, and relay-tls, ci.yml and the other hourly workflows got no full tier at all.

Such a workflow gets a push trigger on feat-cmux-next limited to its own path (the push that adds it registers
it). REGISTERED: dispatch-only workflows GitHub already listed on 2026-11-26 (GET /actions/workflows), frozen.
UNREGISTERED: dispatch-only workflows it did not list then; each dispatch 404s until it gains that push. Both
lists only shrink: an UNREGISTERED one that gained a push fails until removed. An entry whose file is gone needs no
edit (a deleted workflow is never dispatched, so it cannot 404): it is printed so the next edit can drop it. A cmux
PR that deletes a listed workflow would otherwise need this copy (cmux-infra) edited and synced first, and that
edit fails cmux's base until the PR merges (cmux#76002 deleting cmux-api-prod-logs.yml, 2026-12-08).
"""

from __future__ import annotations

import sys
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"
DISPATCH_ONLY = {"workflow_dispatch", "workflow_call"}

REGISTERED = frozenset({
    "accounts-nightly-probe.yml", "acpmux-sim-sweep.yml", "billing-nightly.yml",
    "build-ghosttykit.yml", "cloud-capture-provision.yml", "cloud-chat-proof.yml",
    "chat-size-ladder.yml", "cloud-vm-dogfood.yml", "cloud-vm-image-bake.yml",
    "cloud-vm-image-promote.yml", "cloud-vm-migrate.yml", "cmux-actions.yml",
    "cmux-api-prod-logs.yml", "cmux-next-agent-conn-chaos.yml", "cmux-next-dev-daily.yml",
    "cmux-next-fast-gates.yml", "cmux-next-frame-pacing.yml", "cmux-next-notices.yml", "cmux-next-perf-bench.yml",
    "cmux-next-perf-budgets.yml", "cmux-next-tip-test-compile.yml", "cmux-next-web-bundles.yml",
    "cmux-next-web-pieces.yml", "cmux-next-web.yml", "cmux-platform-prod-logs.yml", "cmux-tui-release-cut.yml",
    "cmux-tui-testbox-warmup.yml", "cmux-tui.yml", "fast-checks.yml",
    # GitHub lists it (GET /actions/workflows/cmux-tui-linux-bench.yml: id 449461478, active, 2026-12-11), so its dispatch cannot 404.
    "cmux-tui-linux-bench.yml",
    # cmux#81340 left it workflow_call + workflow_dispatch; GitHub lists it (GET /actions/workflows/nightly-sim.yml:
    # id 447975682, active, 2026-12-12), registered by its earlier pull_request runs, so its dispatch cannot 404.
    "nightly-sim.yml",
    "first-user-journey-ios.yml", "first-user-journey-web.yml", "fixit-handoff.yml", "fleet-compile-check.yml",
    "fleet-test-compile.yml", "gallery-health.yml", "ios-app-store.yml", "ios-appstore-upload.yml",
    "ios-screenshots.yml", "ios-streamed-validate.yml", "iroh-release-gate.yml",
    "machine-vault-e2e.yml", "macos-cross-parity.yml", "main-compile-probe.yml", "nightly-next-rollback.yml",
    # Its cron went (one dispatcher: the hq probe); GitHub lists it already, registered by its earlier cron runs.
    "nightly-next-rollback-drill.yml",
    "nightly-next-train.yml", "nightly-next-verdict.yml", "nightly-tag-permission-probe.yml", "pr-status.yml",
    "presence.yml", "reload-build.yml", "repair-nightly-appcast-content-types.yml",
    "resume-nightly-notarization.yml", "screen-stream-eval.yml", "sdk-publish-crates.yml", "sdk-publish-go.yml",
    "sdk-publish-java.yml", "sdk-publish-npm.yml", "sdk-publish-python.yml", "stable-next-rollback.yml",
    "swift-acpmux-protocol.yml", "tui-publish-npm.yml", "tui-publish-pypi.yml",
})

UNREGISTERED = frozenset({
    "cmux-next-fast-tier-batch.yml",
    "cmux-next-pr-pipeline-ios-batch.yml", "cmux-next-pr-pipeline-linux-batch.yml",
    "cmux-next-pr-pipeline-mac-batch.yml", "cmux-next-tooling-tests-batch.yml",
    "cmux-web-layer-fork.yml", 
    "ios-asc-subscription-records.yml", "ios-testflight.yml",
    # #74735 one-shot key handoff; test_ci_signing_owned_mac.py requires workflow_dispatch only.
    "signer-key-handoff.yml",
})


def triggers(path: Path) -> dict:
    workflow = yaml.safe_load(path.read_text()) or {}
    on = workflow.get("on", workflow.get(True))
    if isinstance(on, str):
        return {on: None}
    if isinstance(on, list):
        return {name: None for name in on}
    return dict(on or {})


def registers_itself(path: Path, on: dict) -> bool:
    push = on.get("push") or {}
    own = f".github/workflows/{path.name}"
    return "feat-cmux-next" in (push.get("branches") or []) and own in (push.get("paths") or [own])


class WorkflowsRegisteredTests(unittest.TestCase):
    def test_a_dispatch_only_workflow_registers_itself_with_a_push_on_its_own_path(self) -> None:
        for path in sorted(WORKFLOWS.glob("*.y*ml")):
            on = triggers(path)
            if "workflow_dispatch" not in on or set(on) - DISPATCH_ONLY or path.name in REGISTERED | UNREGISTERED:
                continue  # Any other trigger (push, schedule, pull_request) starts a run, which registers it.
            with self.subTest(workflow=path.name):
                self.fail(f"{path.name}: add on.push.branches [feat-cmux-next] and paths "
                          f"[.github/workflows/{path.name}], or a dispatch of it answers 404")

    def test_the_lists_only_shrink(self) -> None:
        self.assertFalse(REGISTERED & UNREGISTERED)
        gone = sorted(name for name in REGISTERED | UNREGISTERED if not (WORKFLOWS / name).exists())
        if gone:
            print(f"listed workflows that are gone (drop them at the next edit): {gone}", file=sys.stderr)
        for name in sorted(UNREGISTERED):
            if not (WORKFLOWS / name).exists():
                continue
            with self.subTest(workflow=name):
                on = triggers(WORKFLOWS / name)
                self.assertFalse(registers_itself(WORKFLOWS / name, on),
                                 f"{name} registers itself now: drop it from UNREGISTERED")

    def test_the_hourly_full_tier_registers_itself(self) -> None:
        path = WORKFLOWS / "cmux-next-hourly-full-tier.yml"
        on = triggers(path)
        self.assertIn("workflow_dispatch", on)
        self.assertTrue(registers_itself(path, on))
        self.assertNotIn(path.name, REGISTERED | UNREGISTERED)


if __name__ == "__main__":
    unittest.main()
