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
- a nightly or retry pin ahead of `cmux-linux` (`... && 'cmux-need-secret-nightly' || ... || 'cmux-linux'`) and a
  conditioned `&& 'cmux-linux'` arm: a placement, each with its own reason next to it;
- a bare `runs-on: cmux-linux` and a matrix value: no owner guard to put the switch behind yet;
- language-boundaries.yml, which changes only with its own approval (.github/language-boundaries.toml);
- the plain shapes (`<owner guard> || [<fork pull request> ||] 'cmux-linux'`) in workflows on the NIGHTLY feed
  path (nightly, feed, train, canary, rollback, supersede, promote), on the release, publish, deploy, signing and
  migration paths, and any job that reads a secret other than GITHUB_TOKEN, holds a write permission, has a
  deployment environment, or whose id or name
  says it deploys, publishes, signs, migrates or releases: they keep the owned label, so a feed or credentialed job never moves with the switch.
"""

from __future__ import annotations

import json
import re
import sys
import unittest
from collections import Counter
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"
sys.path.insert(0, str(ROOT / "tests"))
import test_ci_linux_runs_on_no_variable as no_variable  # noqa: E402

LABEL = re.compile(r"(?<![\w-])cmux-linux(?![\w-])")
OVERFLOW_SWITCH = no_variable.OVERFLOW_SWITCH
EXEMPT_COMMENT = re.compile(r"#.*\b(?:frozen-label|ephemeral-required|github-hosted-required|owned-pool-unfit|owned-only)\b")
RUNS_ON = re.compile(r"^(\s*)runs-on:")
LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)

# file -> runs-on values that name cmux-linux without the overflow switch tail. Only shrinks.
REMAINING: dict[str, int] = {
    "agent-pane-acpmux-cache.yml": 1,
    "app-ffi-release.yml": 6,
    "app-ffi-repin.yml": 1,
    "app-store-shelf-cargo-seed.yml": 1,
    "auto-resume-nightly-notarization.yml": 2,
    "backend.yml": 1,
    "billing-nightly.yml": 1,
    "billing.yml": 1,
    "cas-replay.yml": 5,
    "ci-compile-attribution.yml": 1,
    "ci-health-report.yml": 1,
    "ci-macos.yml": 3,
    "ci-queue-janitor.yml": 1,
    "ci-web.yml": 5,
    "ci.yml": 2,
    "cloud-capture-provision.yml": 1,
    "cloud-chat-proof.yml": 4,
    "cloud-chief-machine.yml": 1,
    "cloud-devbox-image-rebake.yml": 1,
    "cloud-journey-pr.yml": 1,
    "cloud-machine-channel-journey.yml": 3,
    "cloud-ops-served-by-platform.yml": 1,
    "cloud-probes.yml": 1,
    "cloud-prod-test-sweep.yml": 1,
    "cloud-selftest.yml": 1,
    "cloud-staging-test-sweep.yml": 1,
    "cloud-vm-dogfood.yml": 1,
    "cloud-vm-guest-install.yml": 1,
    "cloud-vm-image-bake.yml": 2,
    "cloud-vm-image-graduate.yml": 1,
    "cloud-vm-image-promote.yml": 2,
    "cloud-vm-migrate.yml": 3,
    "cmux-api-prod-logs.yml": 1,
    "cmux-art-publish.yml": 1,
    "cmux-browser-host-release.yml": 3,
    "cmux-config-ring.yml": 1,
    "cmux-duress.yml": 1,
    "cmux-machine-channel.yml": 4,
    "cmux-mobile-ffi-release.yml": 2,
    "cmux-next-agent-conn-chaos.yml": 1,
    "cmux-next-base-autofix.yml": 5,
    "cmux-next-base-linux.yml": 1,
    "cmux-next-base-tier-kick.yml": 1,
    "cmux-next-batch.yml": 2,
    "cmux-next-chromium-staleness.yml": 1,
    "cmux-next-compile-preflight.yml": 1,
    "cmux-next-degenerate-lab-seed.yml": 1,
    "cmux-next-dev-daily-dispatch.yml": 1,
    "cmux-next-dev-daily.yml": 2,
    "cmux-next-fast-gates.yml": 4,
    "cmux-next-fast-tier-seed.yml": 4,
    "cmux-next-frame-pacing.yml": 1,
    "cmux-next-guards.yml": 3,
    "cmux-next-hot-verify.yml": 5,
    "cmux-next-hourly-full-tier.yml": 1,
    "cmux-next-ios-energy-nightly.yml": 1,
    "cmux-next-ios-kit.yml": 4,
    "cmux-next-ios-verify-auto.yml": 4,
    "cmux-next-media.yml": 3,
    "cmux-next-motion-frames.yml": 1,
    "cmux-next-motion-golden.yml": 1,
    "cmux-next-objc-probe-heal.yml": 1,
    "cmux-next-payload-advisories.yml": 1,
    "cmux-next-perf-budgets.yml": 2,
    "cmux-next-post-merge.yml": 5,
    "cmux-next-pr-autofix.yml": 5,
    "cmux-next-pr-pipeline-ios-batch.yml": 1,
    "cmux-next-pr-pipeline-linux-batch.yml": 1,
    "cmux-next-quality-report.yml": 1,
    "cmux-next-react-doctor.yml": 1,
    "cmux-next-remote-daemon.yml": 1,
    "cmux-next-size-budget.yml": 1,
    "cmux-next-split-table.yml": 1,
    "cmux-next-terminal.yml": 1,
    "cmux-next-tip-compile.yml": 2,
    "cmux-next-tip-test-compile.yml": 1,
    "cmux-next-web-bundle-publish.yml": 3,
    "cmux-next-web-lint.yml": 1,
    "cmux-next.yml": 13,
    "cmux-patch-bundle.yml": 1,
    "cmux-platform-prod-logs.yml": 1,
    "cmux-projection-publish.yml": 2,
    "cmux-rd-release.yml": 2,
    "cmux-tui-artifacts.yml": 31,
    "cmux-tui-build-package.yml": 2,
    "cmux-tui-release-cut.yml": 1,
    "cmux-tui-release-delivery.yml": 1,
    "cmux-tui-release.yml": 2,
    "cmux-tui-team-signed.yml": 3,
    "cmux-tui-testbox-warmup.yml": 1,
    "cmux-tui-tree-request.yml": 2,
    "cmux-tui.yml": 10,
    "cmux-vm-secrets-seal.yml": 3,
    "cmux-vm.yml": 20,
    "device-hub.yml": 2,
    "executor-journey.yml": 1,
    "feature-flag-review-drift.yml": 1,
    "first-user-journey-ios.yml": 1,
    "fixit-handoff.yml": 1,
    "fleet-artifact-cdn.yml": 1,
    "forum-two-owner-run.yml": 1,
    "full-ci-idle-sweep.yml": 1,
    "gateway-e2e.yml": 1,
    "ghosttykit-release-check.yml": 1,
    "git-mirror-bundle.yml": 2,
    "head-fail-fast.yml": 1,
    "ios-app-store.yml": 1,
    "ios-appstore-upload.yml": 1,
    "ios-asc-subscription-records.yml": 1,
    "ios-fast-verdict-dispatch.yml": 2,
    "ios-internal-nightly-trigger.yml": 2,
    "ios-internal-nightly.yml": 2,
    "ios-link-ffi-cache-seed.yml": 2,
    "ios-link-ffi-linux.yml": 2,
    "ios-reliability-matrix.yml": 1,
    "ios-review-gate.yml": 4,
    "ios-sim-linux-build.yml": 1,
    "ios-source-scanners-linux.yml": 1,
    "ios-testflight.yml": 1,
    "iroh-v2.yml": 1,
    "kache-store.yml": 1,
    "leo-session-archive-bucket.yml": 1,
    "machine-vault-e2e.yml": 1,
    "migrate-journey-pr.yml": 1,
    "mobile-old-phones.yml": 2,
    "mobile-worker-dev-deploy.yml": 1,
    "mobile-worker-prod-deploy.yml": 1,
    "nightly-interaction-latency.yml": 1,
    "nightly-next-canary.yml": 2,
    "nightly-next-health.yml": 3,
    "nightly-next-launch-smoke.yml": 3,
    "nightly-next-rollback-drill.yml": 5,
    "nightly-next-rollback.yml": 3,
    "nightly-next-supersede.yml": 1,
    "nightly-next-tick.yml": 1,
    "nightly-next-train.yml": 1,
    "nightly-next-verdict.yml": 1,
    "nightly-pr-build.yml": 2,
    "nightly-speed.yml": 1,
    "pair-machine-join-check.yml": 1,
    "pause-ab.yml": 1,
    "platform-billing-test-secrets.yml": 1,
    "platform-fleet-inventory.yml": 1,
    "pr-body-checks.yml": 1,
    "pr-pipeline.yml": 4,
    "presence.yml": 1,
    "publish-extension-examples.yml": 1,
    "relay-publish-npm.yml": 2,
    "release-rails.yml": 2,
    "release.yml": 2,
    "reload-build.yml": 1,
    "repair-nightly-appcast-content-types.yml": 2,
    "repo-archive-store.yml": 1,
    "screen-share-drop-gate.yml": 1,
    "screen-share-remote-commands-timing.yml": 1,
    "sdk-publish-crates.yml": 2,
    "sdk-publish-go.yml": 4,
    "sdk-publish-java.yml": 3,
    "sdk-publish-npm.yml": 2,
    "sdk-publish-python.yml": 3,
    "session-move-tests.yml": 1,
    "signing-keychain-macos.yml": 2,
    "stable-next-rollback.yml": 1,
    "stable-next.yml": 11,
    "static-analysis-daily.yml": 1,
    "storage-maintenance.yml": 7,
    "swift-linux-packages.yml": 3,
    "terminal-hang-diagnostics.yml": 1,
    "test-ios.yml": 2,
    "tui-publish-npm.yml": 1,
    "tui-publish-pypi.yml": 2,
    "update-homebrew.yml": 2,
    "vault-edge-e2e.yml": 1,
    "vercel-auth-health.yml": 1,
    "web-validation.yml": 1,
    "whats-new-gallery.yml": 1,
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

# A large job: its measured size (.github/job-size-classes.json) is l or more and it fills LARGE_DISK_GIB or more. One
# that only our own machines take asks for its size (`cmux-linux-8vcpu`), never the shared `cmux-linux` alone: a machine
# that already runs enough of them registers without the size and takes small jobs only, so its disk does not fill.
LARGE_CLASSES = {"l", "xl", "2xl"}
LARGE_DISK_GIB = 12
SHARED_TAIL = re.compile(r"(?:^|\|\|\s*)'?cmux-linux'?\s*(?:\}\})?\s*$")
# Large jobs still on the shared label (`WORKFLOW|JOB NAME`). Only shrinks.
LARGE_ON_SHARED = {
    "cmux-next-quality-report.yml|report",
    "cmux-tui-artifacts.yml|cmux_next_ daemon tests",
    "session-move-tests.yml|session move tests (transfer_cli)",
}


def job_names(job_id: str, body: dict) -> set[str]:
    """The names a job's size is measured under: its name, a matrix leg's name without its shard, else its id."""
    legs = ((body.get("strategy") or {}).get("matrix") or {})
    legs = legs.get("include") if isinstance(legs, dict) else None
    names = {job_id, str(body.get("name", job_id))}
    names |= {str(leg["name"]) for leg in legs if isinstance(leg, dict) and "name" in leg} if isinstance(legs, list) else set()
    return {re.sub(r" \(\d+/\d+\)$", "", name) for name in names}


def large_on_shared(workflows: dict[str, dict], sizes: dict[str, dict]) -> set[str]:
    """Large jobs whose runs-on ends on the shared label with no overflow switch before it."""
    found = set()
    for file, doc in workflows.items():
        for job_id, body in (doc.get("jobs") or {}).items():
            runs_on = body.get("runs-on")
            if not isinstance(runs_on, str) or not SHARED_TAIL.search(runs_on) or "vars.CI_OVERFLOW_LINUX" in runs_on:
                continue
            for name in job_names(job_id, body):
                row = sizes.get(f".github/workflows/{file}|{name}") or {}
                if row.get("class") in LARGE_CLASSES and (row.get("disk_gib") or 0) >= LARGE_DISK_GIB:
                    found.add(f"{file}|{name}")
    return found


class LargeJobsAskForTheirSize(unittest.TestCase):
    def test_no_large_job_asks_for_the_shared_label_alone(self) -> None:
        sizes = json.loads((ROOT / ".github" / "job-size-classes.json").read_text(encoding="utf-8"))["jobs"]
        workflows = {path.name: yaml.load(path.read_text(encoding="utf-8"), Loader=LOADER) or {}
                     for path in sorted(WORKFLOWS.glob("*.y*ml"))}
        self.assertEqual(large_on_shared(workflows, sizes) - LARGE_ON_SHARED, set(),
                         "these large jobs ask for `cmux-linux` alone: ask for `cmux-linux-8vcpu`")

    def test_a_large_job_on_the_shared_label_is_found(self) -> None:
        sizes = {".github/workflows/a.yml|big": {"class": "l", "disk_gib": 30.0},
                 ".github/workflows/a.yml|small": {"class": "s", "disk_gib": 30.0}}
        legs = {"strategy": {"matrix": {"include": [{"name": "big (1/4)"}]}}, "name": "${{ matrix.name }}"}

        def found(job_name: str, runs_on: str, **more: object) -> set[str]:
            return large_on_shared({"a.yml": {"jobs": {"j": {"name": job_name, "runs-on": runs_on, **more}}}}, sizes)

        shared, sized = f"${{{{ {OWNER} || 'cmux-linux' }}}}", f"${{{{ {OWNER} || 'cmux-linux-8vcpu' }}}}"
        self.assertEqual(found("big", shared), {"a.yml|big"})
        self.assertEqual(found("big", "cmux-linux"), {"a.yml|big"})
        self.assertEqual(found("", shared, **legs), {"a.yml|big"})
        self.assertEqual(found("big", sized), set())
        self.assertEqual(found("small", shared), set())
        self.assertEqual(found("big", f"${{{{ {OWNER} || vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}}}"), set())



if __name__ == "__main__":
    unittest.main()
