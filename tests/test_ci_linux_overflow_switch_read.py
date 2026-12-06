#!/usr/bin/env python3
"""A Linux `runs-on` that ends on the literal `cmux-linux` reads the overflow switch first.

`cmux-linux` is the owned persistent pool. While it is full, a job that names it as a bare literal waits in the
queue whatever the operator does: on 2026-12-06 the overflow switch (the repository variable CI_OVERFLOW_LINUX) had
been on for four hours and backend.yml's push run still sat queued, because none of its jobs read it. The
sanctioned tail is the one tests/test_ci_linux_runs_on_no_variable.py allows:

    ... || vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}

Unset (the default), the variable is empty and the job runs on `cmux-linux` as before. Set, the job takes the
label it holds.

What is not asked to read it, and so is not counted:

- a line marked `# frozen-label` (a credentialed job pinned to its label on purpose), `# ephemeral-required`,
  `# github-hosted-required` or `# owned-pool-unfit`;
- a value that does not name `cmux-linux` at all (macOS, a JIT label, a placement job's output).

REMAINING lists the files that still name `cmux-linux` with no switch, and how many values. A new such line
fails; a count that drops, or a workflow that is deleted, needs no edit here. The kinds left today:

- a label list with a capability (`fromJSON('["cmux-linux","cmux-has-netem"]')`): the job needs a host with
  netem or Docker set up, which the overflow label does not promise;
- a nightly or retry pin ahead of `cmux-linux` (`... && 'cmux-gcp-nightly-jit-x64' || ... || 'cmux-linux'`) and a
  conditioned `&& 'cmux-linux'` arm: a placement, each with its own reason next to it;
- a bare `runs-on: cmux-linux` and a matrix value: no owner guard to put the switch behind yet;
- language-boundaries.yml, which changes only with its own approval (.github/language-boundaries.toml);
- the plain shapes (`<owner guard> || [<fork pull request> ||] 'cmux-linux'`) in every workflow but backend.yml:
  while the switch is on, the tail sends each job that reads it to the label the variable holds, so moving
  hundreds of jobs at once is its own change, made on purpose.
"""

from __future__ import annotations

import re
import sys
import unittest
from collections import Counter
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"
sys.path.insert(0, str(ROOT / "tests"))
import test_ci_linux_runs_on_no_variable as no_variable  # noqa: E402

LABEL = re.compile(r"(?<![\w-])cmux-linux(?![\w-])")
OVERFLOW_SWITCH = no_variable.OVERFLOW_SWITCH
EXEMPT_COMMENT = re.compile(r"#.*\b(?:frozen-label|ephemeral-required|github-hosted-required|owned-pool-unfit)\b")
RUNS_ON = re.compile(r"^(\s*)runs-on:")

# file -> runs-on values that name cmux-linux without the overflow switch tail. Only shrinks.
REMAINING: dict[str, int] = {
    "agent-brands.yml": 1,
    "agent-pane-acpmux-cache.yml": 1,
    "app-ffi-release.yml": 6,
    "app-ffi-repin.yml": 1,
    "app-platform.yml": 1,
    "app-store-shelf-cargo-seed.yml": 1,
    "app-store-shelf.yml": 1,
    "auto-resume-nightly-notarization.yml": 2,
    "backend.yml": 1,
    "base-coalesce.yml": 2,
    "billing-nightly.yml": 1,
    "billing.yml": 1,
    "cas-replay.yml": 5,
    "changed-tests.yml": 1,
    "chat-open-perf-report.yml": 2,
    "chat-size-ladder.yml": 1,
    "chief-evals.yml": 1,
    "ci-compile-attribution.yml": 1,
    "ci-guards.yml": 2,
    "ci-health-report.yml": 1,
    "ci-macos.yml": 4,
    "ci-pr-superseded-cancel.yml": 1,
    "ci-queue-janitor.yml": 1,
    "ci-web.yml": 12,
    "ci.yml": 8,
    "classic-api-guard.yml": 1,
    "classic-migration-staging.yml": 1,
    "cloud-capture-provision.yml": 1,
    "cloud-chat-proof.yml": 6,
    "cloud-chief-machine.yml": 2,
    "cloud-claude-matrix.yml": 1,
    "cloud-devbox-image-rebake.yml": 1,
    "cloud-harness-matrix.yml": 1,
    "cloud-journey-pr.yml": 1,
    "cloud-journey-prod.yml": 2,
    "cloud-journey-teammate.yml": 1,
    "cloud-machine-channel-journey.yml": 3,
    "cloud-ops-served-by-platform.yml": 1,
    "cloud-probes.yml": 1,
    "cloud-prod-test-sweep.yml": 1,
    "cloud-resume-matrix.yml": 3,
    "cloud-selftest.yml": 1,
    "cloud-staging-test-sweep.yml": 1,
    "cloud-vm-dogfood.yml": 3,
    "cloud-vm-guest-install.yml": 1,
    "cloud-vm-image-bake.yml": 4,
    "cloud-vm-image-graduate.yml": 1,
    "cloud-vm-image-promote.yml": 2,
    "cloud-vm-image-roll.yml": 2,
    "cloud-vm-migrate.yml": 3,
    "cloudflare-relay.yml": 9,
    "cmux-actions.yml": 1,
    "cmux-api-prod-logs.yml": 1,
    "cmux-art-publish.yml": 1,
    "cmux-browser-host-chromium.yml": 1,
    "cmux-browser-host-release.yml": 3,
    "cmux-cas-replay.yml": 1,
    "cmux-chat-index-bench.yml": 1,
    "cmux-cloud-cli.yml": 1,
    "cmux-config-ring.yml": 1,
    "cmux-duress.yml": 1,
    "cmux-machine-channel-cargo-seed.yml": 1,
    "cmux-machine-channel.yml": 4,
    "cmux-mobile-ffi-release.yml": 2,
    "cmux-mobile-ffi.yml": 2,
    "cmux-mobile-link-stats.yml": 1,
    "cmux-next-agent-conn-chaos.yml": 1,
    "cmux-next-base-autofix.yml": 9,
    "cmux-next-base-linux.yml": 2,
    "cmux-next-base-tier-kick.yml": 1,
    "cmux-next-batch.yml": 3,
    "cmux-next-car-guards.yml": 2,
    "cmux-next-chromium-currency.yml": 1,
    "cmux-next-chromium-staleness.yml": 1,
    "cmux-next-closes-issues.yml": 1,
    "cmux-next-compile-preflight.yml": 1,
    "cmux-next-crash-class.yml": 1,
    "cmux-next-degenerate-lab-seed.yml": 1,
    "cmux-next-degenerate-lab.yml": 2,
    "cmux-next-dev-daily-dispatch.yml": 1,
    "cmux-next-dev-daily.yml": 2,
    "cmux-next-fast-gates.yml": 14,
    "cmux-next-fast-tier-batch.yml": 3,
    "cmux-next-fast-tier-seed.yml": 4,
    "cmux-next-frame-pacing.yml": 3,
    "cmux-next-guards.yml": 17,
    "cmux-next-head-compile.yml": 1,
    "cmux-next-hot-verify.yml": 6,
    "cmux-next-hourly-full-tier.yml": 1,
    "cmux-next-ios-energy-nightly.yml": 1,
    "cmux-next-ios-kit.yml": 5,
    "cmux-next-ios-try-ahead.yml": 1,
    "cmux-next-ios-verify-auto.yml": 2,
    "cmux-next-ios-verify-requeue.yml": 1,
    "cmux-next-iphone-clips.yml": 2,
    "cmux-next-media.yml": 4,
    "cmux-next-merged-before-compile.yml": 1,
    "cmux-next-motion-frames.yml": 1,
    "cmux-next-motion-golden.yml": 1,
    "cmux-next-notices.yml": 1,
    "cmux-next-objc-probe-heal.yml": 1,
    "cmux-next-payload-advisories.yml": 1,
    "cmux-next-perf-budgets.yml": 5,
    "cmux-next-post-merge.yml": 5,
    "cmux-next-pr-autofix.yml": 6,
    "cmux-next-pr-pipeline-ios-batch.yml": 2,
    "cmux-next-pr-pipeline-linux-batch.yml": 1,
    "cmux-next-quality-report.yml": 1,
    "cmux-next-react-doctor.yml": 2,
    "cmux-next-remote-daemon.yml": 1,
    "cmux-next-scale-fixture.yml": 1,
    "cmux-next-shell-integration.yml": 1,
    "cmux-next-shim-cpp.yml": 1,
    "cmux-next-size-budget.yml": 5,
    "cmux-next-source-archive.yml": 2,
    "cmux-next-split-table.yml": 1,
    "cmux-next-tab-switch.yml": 2,
    "cmux-next-terminal.yml": 2,
    "cmux-next-tip-compile.yml": 3,
    "cmux-next-tip-test-compile.yml": 2,
    "cmux-next-tooling-tests-batch.yml": 1,
    "cmux-next-ui-shells.yml": 1,
    "cmux-next-web-bundle-publish.yml": 3,
    "cmux-next-web-bundles.yml": 3,
    "cmux-next-web-lint.yml": 1,
    "cmux-next-web-perf.yml": 2,
    "cmux-next-web.yml": 2,
    "cmux-next.yml": 17,
    "cmux-patch-bundle.yml": 1,
    "cmux-platform-prod-logs.yml": 1,
    "cmux-projection-publish.yml": 2,
    "cmux-rd-release.yml": 2,
    "cmux-relay-bench.yml": 1,
    "cmux-tui-artifacts.yml": 36,
    "cmux-tui-build-package.yml": 6,
    "cmux-tui-clippy-seed.yml": 2,
    "cmux-tui-headless-debug.yml": 1,
    "cmux-tui-release-cut.yml": 1,
    "cmux-tui-release-delivery.yml": 1,
    "cmux-tui-release.yml": 2,
    "cmux-tui-sdks.yml": 6,
    "cmux-tui-spec.yml": 9,
    "cmux-tui-team-signed.yml": 3,
    "cmux-tui-testbox-warmup.yml": 1,
    "cmux-tui-tree-request.yml": 2,
    "cmux-tui-windows-check.yml": 2,
    "cmux-tui.yml": 12,
    "cmux-vm-clients.yml": 2,
    "cmux-vm-cloud.yml": 1,
    "cmux-vm-secrets-seal.yml": 3,
    "cmux-vm.yml": 21,
    "device-hub.yml": 2,
    "docs-deploy-reusable.yml": 1,
    "docs-only-fallback.yml": 1,
    "executor-journey.yml": 1,
    "feature-flag-review-drift.yml": 1,
    "first-user-journey-ios.yml": 1,
    "first-user-journey-web.yml": 1,
    "fixit-handoff.yml": 2,
    "fleet-artifact-cdn.yml": 2,
    "fleet-rd-host-macos.yml": 1,
    "fleet-test-compile.yml": 2,
    "forum-two-owner-run.yml": 1,
    "fresh-chief-eval.yml": 1,
    "full-ci-idle-sweep.yml": 1,
    "gallery-advisory.yml": 2,
    "gallery-health.yml": 3,
    "gateway-e2e.yml": 1,
    "ghosttykit-release-check.yml": 1,
    "git-mirror-bundle.yml": 3,
    "head-fail-fast.yml": 1,
    "indexnow.yml": 1,
    "internal-token-staging.yml": 1,
    "intro-walk-check.yml": 1,
    "ios-app-store.yml": 2,
    "ios-appstore-upload.yml": 2,
    "ios-asc-subscription-records.yml": 1,
    "ios-base-bisect.yml": 1,
    "ios-e2e.yml": 3,
    "ios-fast-verdict-dispatch.yml": 2,
    "ios-fast-verdict-seed.yml": 1,
    "ios-internal-nightly-trigger.yml": 2,
    "ios-internal-nightly.yml": 3,
    "ios-internal-submit.yml": 1,
    "ios-link-ffi-cache-seed.yml": 3,
    "ios-link-ffi-linux.yml": 2,
    "ios-reliability-matrix.yml": 4,
    "ios-review-gate.yml": 6,
    "ios-screenshots.yml": 1,
    "ios-sim-linux-build.yml": 2,
    "ios-source-scanners-linux.yml": 1,
    "ios-testflight.yml": 2,
    "iroh-v2.yml": 2,
    "kache-store.yml": 1,
    "leo-session-archive-bucket.yml": 1,
    "machine-vault-e2e.yml": 1,
    "merge-group-policy-checks.yml": 2,
    "migrate-journey-pr.yml": 1,
    "mobile-old-phones.yml": 2,
    "mobile-worker-dev-deploy.yml": 1,
    "mobile-worker-prod-deploy.yml": 1,
    "mux.yml": 1,
    "nightly-interaction-latency.yml": 1,
    "nightly-next-canary.yml": 2,
    "nightly-next-feed-watch.yml": 1,
    "nightly-next-health.yml": 3,
    "nightly-next-launch-smoke.yml": 3,
    "nightly-next-rollback-drill.yml": 5,
    "nightly-next-rollback.yml": 3,
    "nightly-next-supersede.yml": 1,
    "nightly-next-tick.yml": 1,
    "nightly-next-train.yml": 1,
    "nightly-next-verdict.yml": 1,
    "nightly-pr-build-record.yml": 1,
    "nightly-pr-build.yml": 2,
    "nightly-speed.yml": 1,
    "nightly.yml": 8,
    "pair-machine-join-check.yml": 1,
    "pause-ab.yml": 1,
    "platform-billing-test-secrets.yml": 1,
    "platform-fleet-inventory.yml": 1,
    "pool-build-path.yml": 1,
    "post-merge-drill.yml": 1,
    "pr-body-checks.yml": 1,
    "pr-pipeline.yml": 4,
    "presence.yml": 2,
    "private-names.yml": 1,
    "publish-extension-examples.yml": 1,
    "relay-publish-npm.yml": 2,
    "release-rails.yml": 2,
    "release.yml": 2,
    "reload-build.yml": 1,
    "remote-daemon.yml": 2,
    "repair-nightly-appcast-content-types.yml": 2,
    "repo-archive-store.yml": 1,
    "required-checks-drift.yml": 1,
    "resolve-dispatch-ref.yml": 1,
    "rfd0135-gates.yml": 2,
    "risk-tier-tests.yml": 1,
    "rust-workspaces.yml": 6,
    "screen-share-drop-gate.yml": 1,
    "screen-share-remote-commands-timing.yml": 2,
    "screen-stream-eval.yml": 1,
    "sdk-publish-crates.yml": 2,
    "sdk-publish-go.yml": 4,
    "sdk-publish-java.yml": 3,
    "sdk-publish-npm.yml": 2,
    "sdk-publish-python.yml": 3,
    "self-edit-sweep.yml": 1,
    "session-move-tests.yml": 1,
    "shotdiff.yml": 1,
    "signing-keychain-macos.yml": 2,
    "stable-next-rollback.yml": 1,
    "stable-next.yml": 13,
    "static-analysis-daily.yml": 1,
    "storage-maintenance.yml": 7,
    "swift-acpmux-protocol.yml": 2,
    "swift-linux-packages.yml": 5,
    "terminal-hang-diagnostics.yml": 1,
    "test-ios.yml": 6,
    "transcript-replay-perf-report.yml": 1,
    "tui-publish-npm.yml": 1,
    "tui-publish-pypi.yml": 2,
    "update-homebrew.yml": 2,
    "vault-edge-e2e.yml": 1,
    "vercel-auth-health.yml": 1,
    "web-bundle-matrix.yml": 1,
    "web-complexity.yml": 1,
    "web-validation.yml": 5,
    "whats-new-gallery.yml": 2,
}


def without_exempt_lines(text: str) -> str:
    """TEXT with each exempt `runs-on:` line (and its continuation lines) dropped."""
    out, skip = [], None
    for line in text.splitlines():
        indent = len(line) - len(line.lstrip())
        if skip is not None and line.strip() and indent <= skip:
            skip = None
        if skip is not None:
            continue
        m = RUNS_ON.match(line)
        if m and EXEMPT_COMMENT.search(line):
            skip = len(m.group(1))
            continue
        out.append(line)
    return "\n".join(out)


def unswitched(text: str) -> int:
    """How many `runs-on` values in a workflow's TEXT name cmux-linux and do not end on the overflow switch."""
    return sum(1 for value in no_variable.runs_on_values(without_exempt_lines(text))
               if LABEL.search(value) and not OVERFLOW_SWITCH.search(value))


def unswitched_lines() -> Counter:
    found: Counter = Counter()
    for path in sorted(WORKFLOWS.glob("*.y*ml")):
        count = unswitched(path.read_text(encoding="utf-8"))
        if count:
            found[path.name] = count
    return found


OWNER = "github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04'"
FORK = ("github.event_name == 'pull_request' && github.event.pull_request.head.repo.full_name != github.repository"
        " && 'ubuntu-24.04'")


def job(runs_on: str) -> str:
    return f"jobs:\n  a:\n    runs-on: {runs_on}\n    steps:\n      - run: true\n"


class LinuxRunsOnReadsTheOverflowSwitch(unittest.TestCase):
    def test_no_new_cmux_linux_runs_on_skips_the_overflow_switch(self) -> None:
        grown = {name: count for name, count in unswitched_lines().items() if count > REMAINING.get(name, 0)}
        self.assertEqual(grown, {}, "these runs-on name cmux-linux without the overflow switch: end the expression "
                         "`|| vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}` so a full owned pool can overflow")

    def test_remaining_may_fall_without_an_edit(self) -> None:
        """A count that falls (a job switched, a workflow deleted) needs no edit here: only growth fails, above. The
        stale entries are printed so the next edit can lower them."""
        found = unswitched_lines()
        stale = {name: (count, found.get(name, 0)) for name, count in REMAINING.items() if found.get(name, 0) < count}
        if stale:
            print(f"REMAINING can be lowered (file: listed, found): {stale}", file=sys.stderr)

    def test_the_rule_sees_what_it_claims(self) -> None:
        for runs_on in (f"${{{{ {OWNER} || {FORK} || 'cmux-linux' }}}}",
                        f"${{{{ {OWNER} || 'cmux-linux' }}}}",
                        "cmux-linux",
                        "${{ " + OWNER + " || fromJSON('[\"cmux-linux\",\"cmux-has-netem\"]') }}",
                        f"${{{{ {OWNER} || vars.CI_OVERFLOW_LINUX && 'cmux-linux' || 'cmux-linux' }}}}"):
            with self.subTest(runs_on=runs_on):
                self.assertEqual(unswitched(job(runs_on)), 1)
        for runs_on in (f"${{{{ {OWNER} || {FORK} || vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}}}",
                        f"${{{{ {OWNER} || vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}}}",
                        f"${{{{ {OWNER} || 'cmux-linux' }}}} # frozen-label: credentialed job",
                        f"${{{{ {OWNER} || 'cmux-fleet-linux-x64' }}}}",
                        "macos-26",
                        "cmux-linux-arm"):
            with self.subTest(runs_on=runs_on):
                self.assertEqual(unswitched(job(runs_on)), 0)

    def test_backend_gates_that_block_a_push_read_the_switch(self) -> None:
        text = (WORKFLOWS / "backend.yml").read_text(encoding="utf-8")
        for name in ("workerd-changes", "api-workerd-scope", "api-workerd", "vitest-affected-shadow",
                     "migrations-push-guard"):
            body = re.search(rf"^  {re.escape(name)}:\n(.*?)(?=^  [\w-]+:\n|\Z)", text, re.S | re.M)
            self.assertIsNotNone(body, name)
            runs_on = re.search(r"^    runs-on: (.*)$", body.group(1), re.M)
            self.assertIsNotNone(runs_on, name)
            self.assertRegex(runs_on.group(1), OVERFLOW_SWITCH, name)


if __name__ == "__main__":
    unittest.main()
