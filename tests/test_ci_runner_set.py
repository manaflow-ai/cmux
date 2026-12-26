#!/usr/bin/env python3
"""No job's runner comes only from labels written in its workflow (.github/runners.json pools).

Leo, 2026-10-28: "I hate pins. Like, just pin the set of the shit that isn't hilariously slow."
The rule: no job names one runner size or label directly; every job resolves its runner from the
declared set, so a stalled size is left for a live one. `.github/runners.json` declares that set
(`pools`) and scripts/ci/runner_pools.py keeps the RUNNER_POOLS variable on each pool's live member.

A job's `runs-on` passes when, once the fork branches (`github.repository_owner != 'manaflow-ai'`,
a fork pull request) are set aside, some alternative takes its label from a live source: a
variable (`vars.X`, `fromJSON(vars.RUNNER_POOLS).<pool>`), a picker job's output (`needs.*`) or a
matrix value. A label picked by a condition (`vars.CI_CLOUD_OVERFLOW_SAVED && 'a' || 'b'`) or
passed in as a dispatch input is still a label written down: on 2026-10-30 Fast checks named
`blacksmith-32vcpu-ubuntu-2404` that way and only a re-dispatch could move it.

PINNED lists jobs with a documented reason to use a literal label. Signing jobs that require an
ephemeral label keep an explicit pin. Stale entries fail the test and must be removed as jobs move
to a pool.
"""

from __future__ import annotations

import json
import re
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"
RUNNERS = ROOT / ".github" / "runners.json"

FORK = re.compile(r"github\.repository_owner != 'manaflow-ai'|head\.repo\.full_name != github\.repository")
LIVE = re.compile(r"^(?:vars|needs|matrix)\.|^fromJSON\(.*\b(?:vars|needs|matrix)\.")
# A workflow_call or dispatch input is the caller's choice only when nothing follows it; with a
# literal after it (Fast checks' `runner`), an empty input means the literal.
INPUT = re.compile(r"^inputs\.[A-Za-z0-9_-]+$")
# The persistent Linux pool's label (cmux-linux): a runner group, not one size, so naming it
# literally is reading the pool. Only this exact label; any other literal still fails.
# The cmux-lane-host-* labels are retired (cmux#82883; the broker mints only cmux-agent-host-* since 2026-12-14), so
# a literal one is no pool any more: ci-status and macos-status waited hours on cmux-lane-host-rollup with no carrier.
# Leo, 2026-12-12: "jobs only to labels with live runners".
# cmux-mac is the owned Mac runner set (every fleet Mac at the Xcode pin, scripts/ci/xcode-pins.txt), also a group.
# An Xcode-pinned job ends on it and reads no overflow variable: vars.CI_OVERFLOW_MAC names a Blacksmith macOS image
# below the pin (tests/test_ci_overflow_mac_xcode_pin.py).
POOL_LABELS = frozenset({"'cmux-linux'", "'cmux-mac'"})
# Labels no runner carries any more; no workflow may ask for one.
RETIRED_LABELS = re.compile(r"\bcmux-lane-host-(?:linux|rollup)\b")
# fromJSON(vars.RUNNER_POOLS).pool, or a cmux-need-* trait label read by name: fromJSON(vars.RUNNER_POOLS || '{}')['cmux-need-4c'].
# `_dead`, `_updated` and the other underscore keys are the writer's records, not pools.
POOL_READ = re.compile(r"fromJSON\(\s*vars\.RUNNER_POOLS\s*(?:\|\|\s*'\{\}'\s*)?\)(?:\.([A-Za-z0-9][A-Za-z0-9_]*)|\['(cmux-need-[a-z0-9-]+)'\])")

# workflow file -> (why it is not on a pool yet, its jobs that still name only literals)
PINNED: dict[str, tuple[str, set[str]]] = {
    'cloud-vm-image-contract.yml': ('needs /var/run/docker.sock for docker build: owned host runners never get Docker, so attempt 1 asks for cmux-has-docker alone (the owned jailed one-job Docker VM, whose JIT registration carries that label alone) and a re-run a Namespace shape',
     {'contract'}),
    'rfd0135-gates.yml': ('one acpmux lib rustc outgrows a shared Linux slot, so each gate takes the one-job high-memory VM label (owned-pool-unfit, #73949; linux-pickers-gone)',
     {'gates'}),
    'classic-pr-build.yml': ('the build-fleet gateway written out as its unified label, mac-gateway (frozen-label, cmux#54437; linux-pickers-gone)',
     {'app-compile-fleet'}),
    'fleet-compile-check.yml': ('the build-fleet gateway written out as its unified label, mac-gateway (frozen-label, cmux#54437; linux-pickers-gone)',
     {'compile-check'}),
    'rfd0135-gates.yml': ('one acpmux rustc outgrows a shared Linux slot even at CARGO_BUILD_JOBS=1 (owned-pool-unfit, #73949): each gate takes a one-job high-memory VM',
     {'gates'}),
    'cla.yml': ('pull_request_target CLA jobs on the required gates\' one-job JIT label: the validator pins these bytes, so no variable may move the runner (linux-pickers-gone)',
     {'CLAAssistant'}),
    'cla-policy-guard.yml': ('pull_request_target CLA jobs on the required gates\' one-job JIT label: the validator pins these bytes, so no variable may move the runner (linux-pickers-gone)',
     {'validate'}),
    'cdn-bills-read.yml': ('secret-bearing jobs on the one-job secret JIT label: the fork-routing secret rule forbids a variable-movable runner (linux-pickers-gone)',
     {'read'}),
    'cloud-probe-team-grant.yml': ('secret-bearing jobs on the one-job secret JIT label: the fork-routing secret rule forbids a variable-movable runner (linux-pickers-gone)',
     {'grant'}),
    'phone-sim-rig-grant.yml': ('secret-bearing jobs on the one-job secret JIT label: the fork-routing secret rule forbids a variable-movable runner (linux-pickers-gone)',
     {'grant'}),
    'rc-intel-dry-run.yml': ('secret-bearing jobs on the one-job secret JIT label: the fork-routing secret rule forbids a variable-movable runner (linux-pickers-gone)',
     {'build', 'dispatch', 'verdict'}),
    'cmux-next-chromium-currency.yml': ('secret-bearing jobs on the one-job secret JIT label: the fork-routing secret rule forbids a variable-movable runner (linux-pickers-gone)',
     {'start'}),
    'cmux-next-chromium-staleness.yml': ('secret-bearing jobs on the one-job secret JIT label: the fork-routing secret rule forbids a variable-movable runner (linux-pickers-gone)',
     {'start'}),
    'cmux-next-pair-e2e-reconnect-nightly.yml': ('secret-bearing jobs on the one-job secret JIT label: the fork-routing secret rule forbids a variable-movable runner (linux-pickers-gone)',
     {'reconnect'}),
    'cmux-next-ios-verify-auto.yml': ('secret-bearing jobs on the one-job secret JIT label: the fork-routing secret rule forbids a variable-movable runner (linux-pickers-gone)',
     {'resume'}),
    'machine-join-e2e.yml': ('secret-bearing jobs on the one-job secret JIT label: the fork-routing secret rule forbids a variable-movable runner (linux-pickers-gone)',
     {'share'}),
    'pr-media-privacy.yml': ('secret-bearing jobs on the one-job secret JIT label: the fork-routing secret rule forbids a variable-movable runner (linux-pickers-gone)',
     {'scan'}),
    'base-red-fix-approve.yml': ('secret-bearing jobs on the one-job secret JIT label: the fork-routing secret rule forbids a variable-movable runner (linux-pickers-gone)',
     {'approve'}),
    'red-autofix.yml': ('secret-bearing jobs on the one-job secret or repair JIT label: the fork-routing secret rule forbids a variable-movable runner (linux-pickers-gone)',
     {'fix', 'land-fix', 'land-revert', 'open-fix', 'revert', 'tell-culprit', 'triage'}),
    'ci.yml': ('credentialed PR-gate and repair jobs on the warm Blacksmith 4 vCPU literal: secret jobs may not read a variable-movable runner, and a one-job JIT VM would add 1-2 min to every PR gate (test_ci_secret_jobs_secret_jit PR_GATE_JOBS; linux-pickers-gone)',
     {'changes'}),
    'ci-macos.yml': ('credentialed PR-gate and repair jobs on the warm Blacksmith 4 vCPU literal: secret jobs may not read a variable-movable runner, and a one-job JIT VM would add 1-2 min to every PR gate (test_ci_secret_jobs_secret_jit PR_GATE_JOBS; linux-pickers-gone)',
     {'admission-placement', 'late-placement'}),
    'cmux-next-post-merge-dispatch.yml': ('repair jobs on the one-job repair JIT label: the fork-routing secret rule forbids a variable-movable runner (linux-pickers-gone)',
     {'tick'}),
    'cmux-next-tip-swift-suite-dispatch.yml': ('tip suite dispatcher holds the cmux-bot App key: the fork-routing secret rule forbids a variable-movable runner (linux-pickers-gone)',
     {'dispatch'}),
    'cmux-tui-channel-heal.yml': ('repair jobs on the one-job repair JIT label: the fork-routing secret rule forbids a variable-movable runner (linux-pickers-gone)',
     {'heal'}),
    'publish-prepared-release.yml': ('holds CMUX_RELEASE_APP_KEY on the ephemeral release VM label: the fork-routing secret rule forbids a variable-movable runner',
     {'finalize'}),
    'ci-main-full-suite.yml': ('trusted nightly jobs on the one-job nightly JIT label: the fork-routing secret rule forbids a variable-movable runner (linux-pickers-gone)',
     {'dispatch'}),
    'cmux-next-ios-kit.yml': ('trusted nightly jobs on the one-job nightly JIT label: the fork-routing secret rule forbids a variable-movable runner (linux-pickers-gone)',
     {'start'}),
    'first-user-journey-ios.yml': ('trusted nightly jobs on the one-job nightly JIT label: the fork-routing secret rule forbids a variable-movable runner (linux-pickers-gone)',
     {'start'}),
    'ios-reliability-matrix.yml': ('trusted nightly jobs on the one-job nightly JIT label: the fork-routing secret rule forbids a variable-movable runner (linux-pickers-gone)',
     {'start'}),
    'nightly-next-canary.yml': ('trusted nightly jobs on the one-job nightly JIT label: the fork-routing secret rule forbids a variable-movable runner (linux-pickers-gone)',
     {'failed'}),
    'nightly-next-health.yml': ('trusted nightly jobs on the one-job nightly JIT label: the fork-routing secret rule forbids a variable-movable runner (linux-pickers-gone)',
     {'start'}),
    'nightly-next-launch-smoke.yml': ('trusted nightly jobs on the one-job nightly JIT label: the fork-routing secret rule forbids a variable-movable runner (linux-pickers-gone)',
     {'crashed'}),
    'stable-next.yml': ('trusted nightly jobs on the one-job nightly JIT label: the fork-routing secret rule forbids a variable-movable runner (linux-pickers-gone)',
     {'tick'}),
    'fast-checks.yml': ('the admission picker is a light read-only job on Blacksmith 2 vCPU; checks use its live fleet output',
     {'admit'}),
    'web-complexity-trusted.yml': ('reads untrusted pull request source: only the one-job cmux-need-gate-control, never a pool a variable can move',
     {'complexity'}),
    'auto-resume-nightly-notarization.yml': ('nightly signing and notarization: an ephemeral label the signing rule checks literally',
     {'preflight', 'poll', 'wait-and-staple', 'poll-outer', 'staple-outer', 'poll-stapled', 'staple-stapled', 'verify-stapled', 'publish', 'generate-deltas', 'republish-deltas'}),
    'cmux-next-pr-autofix-push.yml': ('holds the PR autofix App key (contents write): the fork-routing App-key rule forbids a variable-movable runner',
     {'push'}),
    'feature-flag-review-drift.yml': ('report holds App keys (spare issue tokens, cmux#55872): the fork-routing secret rule forbids a variable-movable runner',
     {'report'}),
    'ui-proof-stale-sweep.yml': ('posts cmux/ui-proof with the CI pool tokens (secrets): the fork-routing secret rule forbids a variable-movable runner',
     {'sweep'}),
    'billing-nightly.yml': ('holds the App Store In-App Purchase key and health token: the fork-routing secret rule forbids a variable-movable runner',
     {'alert', 'apple-api', 'apple-delivery', 'apple-post-release'}),
    'ci-queue-janitor.yml': ('the queue repair job must not depend on the pools it repairs: the one-job cmux-need-secret-repair, '
                             'or cmux-fleet-linux-x64 for a dispatch with on_fleet (check_queue_janitor_runs_off_the_pools_it_judges)',
     {'sweep'}),
    'ci-queue-janitor-watchdog.yml': ("watches the sweep's label from off it: cmux-fleet-linux-x64 while the sweep is on "
                                      'cmux-need-secret-repair, and dispatches the fleet sweep when it is stale (test_ci_janitor_watchdog_route)',
     {'watch'}),
    'cmux-next-cua-helper-dev-sign.yml': ('DEV Computer Use helper signing: an ephemeral label the signing rule checks literally',
     {'sign'}),
    'cmux-next-dev-daily.yml': ('DEV signing and publish: an ephemeral label the signing rule checks literally',
     {'sign', 'publish', 'tip-dmg'}),
    'cmux-tui-build-package.yml': ('GitHub OIDC provenance: moves to fromJSON(vars.RUNNER_POOLS).provenance',
     {'attest-npm-packages'}),
    'cmux-tui-testbox-warmup.yml': ("Blacksmith Testbox broker bound to its environment's approver App",
     {'cmux-tui-rust'}),
    'coderouter-publish-npm.yml': ('GitHub OIDC provenance: moves to fromJSON(vars.RUNNER_POOLS).provenance',
     {'publish'}),
    'coderouter-publish-pypi.yml': ('GitHub OIDC provenance: moves to fromJSON(vars.RUNNER_POOLS).provenance',
     {'publish'}),
    'ios-appstore-upload.yml': ('App Store upload with signing keys',
     {'upload', 'set-testflight-notes', 'assign-internal'}),
    'ios-app-review-readiness.yml': ('app-store-connect and store-declarations hold the App Store Connect API key (release environment), as ios-asc-ops.yml op does, and review-gate mints the bot App token: the fork-routing secret rule forbids a variable-movable runner',
     {'app-store-connect', 'store-declarations', 'review-gate'}),
    'cloud-mvp-nightly-readback.yml': ('holds the production agent Stack sign-in pair: the fork-routing secret rule forbids a variable-movable runner',
     {'readback'}),
    'ios-asc-subscription-records.yml': ('holds the App Store Connect API key (release environment), as ios-asc-ops.yml op does: the fork-routing secret rule forbids a variable-movable runner',
     {'records'}),
    'ios-asc-ops.yml': ('holds the App Store Connect API key (release environment): the fork-routing secret rule forbids a variable-movable runner',
     {'op'}),
    'ios-app-store-promote.yml': ('holds the App Store Connect API key (release environment) for submit/release promotion: the fork-routing secret rule requires the one-job secret JIT label',
     {'promote'}),
    'ios-screenshots.yml': ('App Store upload with signing keys',
     {'app-store-upload'}),
    'stable-next-rollback.yml': ('holds the stable feed R2 token: an ephemeral label the secret-runner rule (test_ci_fork_runner_routing) checks literally',
     {'rollback'}),
    'cloud-mvp-nightly-readback.yml': ('signs the production agent Stack account in: an ephemeral Mac the paid-queue pin (PAID_ONLY_JOBS) checks literally',
     {'readback'}),
    'nightly-next-rollback.yml': ('not yet on a pool; moves in its own PR',
     {'rollback'}),
    'nightly-next-rollback-drill.yml': ('publish and receipt hold the feed\'s R2 token: an ephemeral label the secret rule checks literally',
     {'publish', 'receipt'}),
    'nightly-next-train.yml': ('not yet on a pool; moves in its own PR',
     {'drive'}),
    'nightly-next-verdict.yml': ('not yet on a pool; moves in its own PR',
     {'write'}),
    'web-complexity-trusted.yml': ('reads untrusted pull_request_target source: hosted ubuntu-24.04 is the one ephemeral Linux label outside the persistent pool',
     {'complexity'}),
    'nightly.yml': ('NEXT nightly: never moved mid-train here; its runner change is its own PR. decide-main holds the '
                    'read App key: the fork-routing secret rule forbids a variable-movable runner',
     {'promote-nightly-next', 'publish-nightly', 'promote-nightly-next-acked', 'decide-main'}),
    'rcodesign-parity-proof.yml': ('signing parity proof: an ephemeral label the signing rule checks literally',
     {'notarize-dmg', 'notarize-app', 'sparkle', 'prep', 'sign-rcodesign', 'sign-codesign'}),
    'relay-publish-npm.yml': ('GitHub OIDC provenance: moves to fromJSON(vars.RUNNER_POOLS).provenance',
     {'publish'}),
    'release.yml': ('release signing: an ephemeral label the signing rule checks literally',
     {'build-sign-notarize'}),
    'repair-nightly-appcast-content-types.yml': ('not yet on a pool; moves in its own PR',
     {'repair'}),
    'repair-v0-64-25-helper-rpaths.yml': ('release repair that re-signs: an ephemeral label the signing rule checks literally',
     {'repair'}),
    'restore-stable-appcast.yml': ('holds the release storage key: the same ephemeral label as release publication',
     {'restore'}),
    'resume-nightly-notarization.yml': ('nightly signing and notarization: an ephemeral label the signing rule checks literally',
     {'resume', 'verify-stapled'}),
    'sdk-bootstrap-npm.yml': ('GitHub OIDC provenance: moves to fromJSON(vars.RUNNER_POOLS).provenance',
     {'publish'}),
    'sdk-bootstrap-pypi.yml': ('GitHub OIDC trusted publishing: moves to fromJSON(vars.RUNNER_POOLS).provenance',
     {'publish'}),
    'sdk-release-cut.yml': ('tag revalidation and creation use the one-job secret JIT label for the protected SDK release environment; '
                            'GitHub OIDC provenance jobs move to fromJSON(vars.RUNNER_POOLS).provenance',
     {'revalidate-tags', 'cut-tags', 'publish-npm', 'verify-stable-provenance', 'publish-crate-sdk', 'publish-crate-sidebar',
      'publish-python-wheel', 'publish-python-sdist'}),
    'tui-publish-pypi.yml': ('GitHub OIDC trusted publishing: moves to fromJSON(vars.RUNNER_POOLS).provenance',
     {'publish'}),
    'tui-publish-npm.yml': ('GitHub OIDC provenance: moves to fromJSON(vars.RUNNER_POOLS).provenance',
     {'publish'}),
    'iroh-release-gate.yml': ('not yet on a pool; moves in its own PR',
     {'simulator-e2e'}),
    'nightly-sign.yml': ('nightly signing admission: an ephemeral label the signing rule checks literally',
     {'admit'}),
    'nightly-next-release-follow.yml': ('nightly release follow-up uses the first-attempt nightly secret JIT label and the retry secret JIT label literally so a stuck first VM can be retried on the general secret VM',
     {'follow'}),
}


# Jobs whose picker was written out as the label it resolved to (2026-11-24, Leo: "one label (`runs-on: cmux-linux`)
# for every own-branch Linux job, with the pickers (...) deleted now, not after a soak"). Each is a credentialed
# job (a write token, an App key, a secret), a reserved one-job JIT label's or a nightly pin, so it names that
# ephemeral label literally, not cmux-linux or a variable (cmux#49325's convention). Merged into PINNED below.
WRITTEN_OUT_WHY = ("its picker was written out as the ephemeral label it resolved to on 2026-11-24: a credentialed, "
                   "reserved or nightly job (cmux#49325's convention)")
WRITTEN_OUT: dict[str, set[str]] = {
    'app-quota-reading.yml': {'read'},
    'auto-triage.yml': {'backfill', 'triage'},
    'backend-migrations.yml': {'apply-production', 'apply-staging', 'gate', 'plan'},
    'ci-artifact-canary.yml': {'canary'},
    'ci-cla-quota-rerun.yml': {'cla-quota-rerun'},
    'ci-cloud-overflow-probe.yml': {'watch'},
    'ci-compile-attribution.yml': {'analyze', 'fix', 'report'},
    'ci-failure-attribution.yml': {'attribute'},
    'ci-guard-attribution.yml': {'analyze', 'report'},
    'ci-health-report.yml': {'report'},
    'ci-hosted-backlog-rescue.yml': {'backlog'},
    'ci-hosted-light-rescue.yml': {'rescue'},
    'ci-hosted-queue-rescue.yml': {'rescue'},
    'ci-infra-overlay.yml': {'fetch'},  # RFD 0284: holds the cmux-infra read token
    'ci-main-full-suite.yml': {'report'},
    'ci-manual-dispatch-guard.yml': {'guard'},
    'ci-owned-pool-rescue.yml': {'rescue'},
    'ci-shed-superseded-runs.yml': {'shed'},
    'ci-stale-run-janitor.yml': {'janitor'},
    'ci-token-budget-sampler.yml': {'sample'},
    'ci-ui-tests.yml': {'dispatch'},
    'classic-api-guard.yml': {'classic-api'},
    'classic-deploy-guard.yml': {'guard'},
    'cloud-capture-provision.yml': {'provision'},
    'cloud-chat-proof-nightly-dispatch.yml': {'proof'},
    'cloud-claude-matrix.yml': {'matrix'},
    'cloud-composer-journey.yml': {'dispatch'},
    'cloud-journey-prod.yml': {'journey', 'preclaim'},
    'cloud-machine-rollout-step.yml': {'step'},
    'cloud-vm-env-audit.yml': {'audit'},
    'cloud-vm-image-contract.yml': {'promote'},
    'cloud-vm-image-full-bake.yml': {'dispatch'},
    'cloud-vm-image-reachability.yml': {'reachable'},
    'cloud-vm-image-roll-tick-dispatch.yml': {'dispatch'},
    'cloud-vm-migrate.yml': {'migrate-production', 'migrate-staging'},
    'cloud-vm-smoke-sweep.yml': {'sweep'},
    'cmux-browser.yml': {'host-tests'},
    'cmux-next-cef-publish.yml': {'publish', 'resolve'},
    'cmux-next-cua-driver-sdk-publish.yml': {'publish'},
    'cmux-next-cua-helper-dev-sign.yml': {'pin-pr', 'publish', 'sdk'},
    'cmux-next-cua-helper-publish.yml': {'publish'},
    'cmux-next-dev-daily-dispatch.yml': {'dispatch'},
    'cmux-next-dev-daily.yml': {'runner', 'tip'},
    'cmux-next-gallery-health-dispatch.yml': {'dispatch'},
    'cmux-next-perf-cron-dispatch.yml': {'dispatch'},
    'cmux-next-remote-browser-host-publish.yml': {'cef', 'publish'},
    'cmux-next-resource-budget-dispatch.yml': {'dispatch'},
    'cmux-next-web-pieces.yml': {'switch'},
    'cmux-tui-artifacts.yml': {'publish'},
    'cmux-tui-release-delivery.yml': {'delivery'},
    'contributor-welcome.yml': {'welcome'},
    'debug-labs-keys-dispatch.yml': {'dispatch'},
    'docs-deploy-reusable.yml': {'deploy'},
    'dogfood-artifact-publish.yml': {'capture-inputs', 'capture-report', 'publish'},
    'executor-journey-nightly-dispatch.yml': {'journey'},
    'feature-flag-review-drift.yml': {'report'},
    'first-user-journey-web-dispatch.yml': {'dispatch'},
    'fleet-artifact-cdn.yml': {'deploy'},
    'ios-asc-subscription-records.yml': {'records'},
    'ios-e2e.yml': {'backend'},
    'iroh-release-gate.yml': {'runner'},
    'iroh-v2.yml': {'deploy-development'},
    'labels-sync.yml': {'apply'},
    'language-boundaries.yml': {'language-boundaries'},
    'merge-freeze.yml': {'check', 'expire'},
    'merge-group-fail-fast.yml': {'watch'},
    'merge-receipt.yml': {'receipt'},
    'namespace-autofix.yml': {'autofix'},
    'nightly-next-feed-watch.yml': {'watch'},
    'nightly-next-tick.yml': {'request', 'unstick'},
    'nightly-next-train.yml': {'pick-train-runner'},
    'nightly-tag-permission-probe.yml': {'probe'},
    'nightly.yml': {'await-release-surface-ack', 'decide', 'pick-classic-prepare-runner', 'pick-classic-sign-runner',
                    'pick-nightly-app-runner', 'publication-outcome', 'attest-nightly-remote-daemon', 'report-nightly-failure',
                    'resolve-nightly-cmux-tui-client'},
    'pr-media.yml': {'plan', 'publish', 'tour'},
    'pr-media-ready.yml': {'dispatch'},
    'pr-status.yml': {'line'},
    'presence.yml': {'deploy'},
    'published-in.yml': {'published-in'},
    'storage-maintenance.yml': {'r2-binaries', 'r2-cache', 'r2-census-binaries', 'r2-census-cef', 'r2-census-ci-cache'},
    'required-checks-drift.yml': {'reconcile'},
    'resolve-runners.yml': {'resolve'},
    'risk-tier.yml': {'evidence'},
    'screen-stream-eval-dispatch.yml': {'dispatch'},
    'sdk-bootstrap-crates.yml': {'publish-sdk', 'publish-sidebar'},
    'stale-agent-prs.yml': {'stale-agent-prs'},
    'test-e2e.yml': {'runner'},
    'test-ios.yml': {'ios-simulator-cache-seed', 'runner'},
    'thunderdome-label.yml': {'backfill', 'label'},
    'triage-radar.yml': {'refresh'},
    'update-homebrew.yml': {'update-cask'},
    'vercel-auth-health.yml': {'check'},
    'vercel-staging-env-apply.yml': {'apply'},
}
for _path, _names in WRITTEN_OUT.items():
    PINNED.setdefault(_path, (WRITTEN_OUT_WHY, set()))[1].update(_names)
# Hosted light jobs (Leo, 2026-11-01) name their declared hosted Ubuntu label literally: tests/test_ci_self_hosted_guard.sh
# requires runs-on to be exactly that label, and each declaration in .github/runners.json carries its own why.
for _key, _entry in json.loads(RUNNERS.read_text(encoding="utf-8")).get("hosted_light_jobs", {}).items():
    if not _key.startswith("$") and isinstance(_entry, dict):
        _path, _, _job = _key.partition(":")
        PINNED.setdefault(_path, (str(_entry.get("why", "")), set()))[1].add(_job)


def split_top(expression: str, operator: str) -> list[str]:
    """Split on `operator` outside quotes and brackets."""
    parts, depth, quoted, current, i = [], 0, False, "", 0
    while i < len(expression):
        char = expression[i]
        if char == "'":
            quoted = not quoted
        elif not quoted:
            if char in "([":
                depth += 1
            elif char in ")]":
                depth -= 1
            elif depth == 0 and expression.startswith(operator, i):
                parts.append(current.strip())
                current, i = "", i + len(operator)
                continue
        current += char
        i += 1
    parts.append(current.strip())
    return parts


def has_live_source(expression: str) -> bool:
    alternatives = split_top(expression, "||")
    for index, alternative in enumerate(alternatives):
        terms = split_top(alternative, "&&")
        if any(FORK.search(term) for term in terms[:-1]):
            continue
        value = terms[-1]
        if value.startswith("(") and value.endswith(")") and has_live_source(value[1:-1]):
            return True
        if LIVE.match(value) or value in POOL_LABELS:
            return True
        if INPUT.match(value) and len(terms) == 1 and index == len(alternatives) - 1:
            return True
    return False


def runs_on_is_live(runs_on: object) -> bool:
    if isinstance(runs_on, dict):
        return "group" in runs_on
    if isinstance(runs_on, list):
        return any(runs_on_is_live(item) for item in runs_on)
    text = str(runs_on).strip()
    if text.startswith("${{") and text.endswith("}}"):
        return has_live_source(text[3:-2].strip())
    return False


def jobs() -> list[tuple[str, str, object]]:
    found = []
    for path in sorted(WORKFLOWS.glob("*.y*ml")):
        document = yaml.safe_load(path.read_text(encoding="utf-8")) or {}
        for name, job in (document.get("jobs") or {}).items():
            if isinstance(job, dict) and "runs-on" in job:
                found.append((path.name, str(name), job["runs-on"]))
    return found


class RuleTests(unittest.TestCase):
    def test_labels_written_down_fail(self) -> None:
        fork = "github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || "
        for expression in (
            "'blacksmith-32vcpu-ubuntu-2404'",
            fork + "'blacksmith-4vcpu-ubuntu-2404'",
            # Fast checks on 2026-10-30: an input and an overflow condition, but every label written down.
            fork + "contains(fromJSON('[\"blacksmith-16vcpu-ubuntu-2404\"]'), inputs.runner) && inputs.runner || "
                   "vars.CI_CLOUD_OVERFLOW_SAVED && 'blacksmith-16vcpu-ubuntu-2404' || 'blacksmith-32vcpu-ubuntu-2404'",
            fork + "github.event_name == 'pull_request' && github.event.pull_request.head.repo.full_name != "
                   "github.repository && 'blacksmith-4vcpu-ubuntu-2404' || 'blacksmith-4vcpu-ubuntu-2404'",
        ):
            with self.subTest(expression=expression):
                self.assertFalse(runs_on_is_live("${{ " + expression + " }}"))
        self.assertFalse(runs_on_is_live("${{ inputs.runner || 'blacksmith-32vcpu-ubuntu-2404' }}"))
        self.assertFalse(runs_on_is_live("${{ fromJSON('[\"blacksmith-32vcpu-ubuntu-2404\"]') }}"))
        self.assertFalse(runs_on_is_live("blacksmith-32vcpu-ubuntu-2404"))
        # Only the exact pool label: a look-alike literal is still one label written down.
        self.assertFalse(runs_on_is_live("${{ 'cmux-linux-x64' }}"))
        self.assertFalse(runs_on_is_live("${{ github.repository_owner != 'manaflow-ai' && 'cmux-linux' || 'x' }}"))
        self.assertFalse(runs_on_is_live(["self-hosted", "blacksmith-32vcpu-ubuntu-2404"]))

    def test_a_pool_variable_or_picker_passes(self) -> None:
        fork = "github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || "
        for expression in (
            fork + "fromJSON(vars.RUNNER_POOLS).linux",
            fork + "contains(fromJSON('[\"a\"]'), inputs.runner) && inputs.runner || fromJSON(vars.RUNNER_POOLS).linux",
            fork + "vars.LINUX_RUNNER || 'blacksmith-4vcpu-ubuntu-2404'",
            fork + "needs.pick.outputs.label || 'blacksmith-6vcpu-macos-26'",
            fork + "(inputs.linux_runner != '' && inputs.linux_runner || vars.LINUX_RUNNER || 'x')",
            "matrix.label",
            # A reusable workflow whose caller picks the runner.
            fork + "inputs.runner",
            fork + "fromJSON(github.run_attempt > 1 && needs.runner.outputs.retry_runs_on || needs.runner.outputs.runs_on)",
            # The persistent pool's label, after the fork branches.
            fork + "'cmux-linux'",
            # The owned Mac set, after the fork branches (an Xcode-pinned job).
            fork + "'cmux-mac'",
            fork + "github.event_name == 'pull_request' && github.event.pull_request.head.repo.full_name != "
                   "github.repository && 'blacksmith-4vcpu-ubuntu-2404' || 'cmux-linux'",
        ):
            with self.subTest(expression=expression):
                self.assertTrue(runs_on_is_live("${{ " + expression + " }}"))
        self.assertTrue(runs_on_is_live({"group": "linux"}))


class WorkflowTests(unittest.TestCase):
    def test_fast_checks_reads_the_linux_pool(self) -> None:
        runs_on = {(path, name): value for path, name, value in jobs()}[("fast-checks.yml", "checks")]
        self.assertIn("needs.admit.outputs.runner", runs_on)
        self.assertNotIn("RUNNER_POOLS", runs_on)
        self.assertIn("cmux-linux", runs_on)

    def test_sdk_tag_revalidation_uses_the_tag_cut_runner(self) -> None:
        path = WORKFLOWS / "sdk-release-cut.yml"
        sdk_jobs = yaml.safe_load(path.read_text(encoding="utf-8"))["jobs"]
        self.assertEqual(sdk_jobs["revalidate-tags"]["runs-on"], sdk_jobs["cut-tags"]["runs-on"])

    def test_no_job_names_only_literal_labels(self) -> None:
        pinned = {(path, job) for path, (_, names) in PINNED.items() for job in names}
        failing = {(path, name) for path, name, value in jobs() if not runs_on_is_live(value)}
        new = sorted(failing - pinned)
        self.assertEqual(new, [], "these jobs name their runner only as literal labels; read a pool "
                                  "(fromJSON(vars.RUNNER_POOLS).<pool>, .github/runners.json) or a picker's output")
        stale = sorted(pinned - failing)
        self.assertEqual(stale, [], "these PINNED jobs now resolve from a live source or are gone; remove them")

    def test_every_pool_read_names_a_declared_pool(self) -> None:
        pools = set(json.loads(RUNNERS.read_text(encoding="utf-8"))["pools"]) - {"$comment"}
        for path in sorted(WORKFLOWS.glob("*.y*ml")):
            for pool in (dotted or named for dotted, named in POOL_READ.findall(path.read_text(encoding="utf-8"))):
                with self.subTest(workflow=path.name, pool=pool):
                    self.assertIn(pool, pools)

    def test_every_pinned_entry_says_why(self) -> None:
        for path, (why, names) in PINNED.items():
            self.assertTrue(why.strip() and names, path)


class RollupJobsRideALiveLabel(unittest.TestCase):
    """ci-status and macos-status end on the Linux pool behind its overflow switch, never on a retired label."""

    def test_ci_status_and_macos_status(self):
        for fname, job in (("ci.yml", "ci-status"), ("ci-macos.yml", "macos-status")):
            text = (WORKFLOWS / fname).read_text()
            body = text[text.index(f"\n  {job}:\n"):]
            line = next(l for l in body.splitlines() if l.strip().startswith("runs-on:"))
            self.assertTrue(line.rstrip().endswith("|| vars.CI_OVERFLOW_LINUX || \x27cmux-linux\x27 }}"), (fname, job, line))

    def test_no_runs_on_names_a_retired_label(self):
        # The parsed runs-on value, not the raw line: a trailing comment naming the label a job left
        # (ci-infra-overlay.yml's fetch-public: "off cmux-lane-host-linux as feat-cmux-next's") asks for no runner.
        for path, name, value in jobs():
            with self.subTest(workflow=path, job=name):
                self.assertIsNone(RETIRED_LABELS.search(json.dumps(value)), value)

    def test_a_comment_naming_a_retired_label_is_no_ask(self):
        left = yaml.safe_load("runs-on: ${{ vars.X || 'cmux-linux' }} # off cmux-lane-host-linux\n")["runs-on"]
        self.assertIsNone(RETIRED_LABELS.search(json.dumps(left)))
        asks = yaml.safe_load("runs-on: ${{ vars.X || 'cmux-lane-host-rollup' }}\n")["runs-on"]
        self.assertIsNotNone(RETIRED_LABELS.search(json.dumps(asks)))


if __name__ == "__main__":
    unittest.main()
