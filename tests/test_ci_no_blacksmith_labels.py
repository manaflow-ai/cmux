#!/usr/bin/env python3
"""No workflow names a Blacksmith Linux label outside the named leftovers, and the Blacksmith macOS literals only shrink.

Leo, 2026-11-29: "dont keep teh bullshit labels around anymore anywhere esp for jobs like we have our own borgified
stuff". A job sat 236 min on a Blacksmith label no runner served. feat-cmux-next retired its runs-on literals in
cmux#68244 (tests/test_ci_runs_on_live_set.py there); this is main's lint, as cmuxterm-hq#41654's lint is that repo's.

Every non-comment line under .github/workflows and .github/actions counts: runs-on, matrix rows, choice options,
input defaults and label lists alike, because any of them can reach runs-on.

Linux x64 goes to cmux-linux, or to a one-job cmux-need-* label for a job that holds a write token or secret.
ARM and Windows have no owned runner yet (ARM_WINDOWS below); the PR gates keep a warm literal (PR_GATES below).

macOS: main's Mac routing still ends in Blacksmith macOS for fork pull requests and the signing jobs (the
GitHub-hosted Mac ban, tests/test_ci_no_github_hosted_macos.py, and the no-secrets-on-persistent-Macs rule leave no
other one-job Mac). MAC_BASELINE pins today's count per file; it may only go down, and a file not listed may add none.
"""
from __future__ import annotations

import re
import sys
import unittest
from collections import Counter
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import need_pools  # noqa: E402  (scripts/ci: the need -> carrier mapping)
DIRS = (ROOT / ".github" / "workflows", ROOT / ".github" / "actions")
LABEL = re.compile(r"blacksmith-\d+vcpu-[a-z0-9.-]+")
MAC = re.compile(r"blacksmith-\d+vcpu-macos-")
# CLA policy files change only with an exact-head human approval (scripts/ci/validate-cla-policy.rb); they still
# name Blacksmith runner-name prefixes in their ephemeral guard, which selects no runner.
CLA_POLICY = {"cla.yml", "cla-policy-guard.yml"}
# language-boundaries.yml changes only with Leo's leo-approved-port label (cmux#68389 is its feat-cmux-next twin).
PORT_GATED = {"language-boundaries.yml"}
# The Blacksmith Testbox warmup is a Blacksmith product (useblacksmith/begin-testbox and its sticky disks), not a
# label choice: another runner cannot serve it. It goes with the Testbox itself, not by a label swap.
TESTBOX = {"cmux-tui-testbox-warmup.yml"}
# The overflow probe measures Blacksmith sizes for runners.json's pools (scripts/ci/cloud_overflow_switch.py
# HEALTH_LABELS); it retires with the pools' Blacksmith members, not by a label swap here.
OVERFLOW_PROBE = {"ci-cloud-overflow-probe.yml"}

# The PR gates every same-repo pull request waits on, and fast-checks admission, keep their warm Blacksmith Linux
# literal: they hold App keys, so they may not take the persistent cmux-linux fleet
# (tests/test_ci_fork_runner_routing.py), a one-job JIT VM's boot would delay every PR or outlast the broker's 180 s
# re-dispatch window (tests/test_ci_secret_jobs_secret_jit.py PR_GATE_JOBS), and GitHub-hosted Linux is banned
# (tests/test_ci_self_hosted_guard.sh). They move when an owned warm ephemeral Linux label exists. (file, job)
PR_GATES = {("ci.yml", "changes"), ("ci-macos.yml", "admission-placement"), ("ci-macos.yml", "late-placement"),
            ("fast-checks.yml", "admit")}
# The nightly's advancer: the tick, the feed watch and main's promote keep the owned JIT VM on attempt 1 and re-run on
# Blacksmith Linux, since the secret JIT VM starves with the nightly one (2026-12-08: no tick or promote started for
# 20+ min and the feed stood 2 hours behind). Leo, 2026-12-08: "why cant we just use more blacksmith and namepsace to
# unstuck these NOW". (file, job), runs-on only.
NIGHTLY_ADVANCER = {("nightly-next-tick.yml", "request"), ("nightly-next-tick.yml", "unstick"),
                    ("nightly-next-feed-watch.yml", "watch"), ("nightly.yml", "promote-nightly-next")}
# No owned ARM or Windows runner exists and GitHub-hosted ones are banned outside fork branches, so the TUI and
# coderouter release matrices keep Blacksmith ARM and Windows until one does. They may not spread to a new file.
ARM_WINDOWS = re.compile(r"blacksmith-\d+vcpu-(?:ubuntu-\d+-arm|windows-)")
ARM_WINDOWS_FILES = {"cmux-tui-build-package.yml", "cmux-tui.yml", "coderouter-release.yml"}

# file -> Blacksmith macOS literal lines today. Only shrinks.
MAC_BASELINE: dict[str, int] = {
    "app-host-test-rerun.yml": 3,
    "auth-refresh-tests.yml": 2,
    "auto-resume-nightly-notarization.yml": 5,
    "billing.yml": 1,
    "build-ghosttykit.yml": 3,
    "ci-health-report.yml": 1,
    "ci-macos-compat.yml": 2,
    "ci-macos.yml": 18,
    "ci-repo-variables.yml": 2,
    "ci.yml": 5,
    "cloud-command-deadlines.yml": 4,
    "cloud-machine-tests.yml": 2,
    "cloud-mvp-nightly-readback.yml": 1,
    "cloud-task-local-tests.yml": 1,
    "cmux-next-cua-helper-dev-sign.yml": 1,
    "cmux-next-dev-daily.yml": 4,
    "cmux-terminal-client-xcframework.yml": 1,
    "cmux-tui-artifacts.yml": 1,
    "cmux-tui-build-package.yml": 1,
    "cmux-tui.yml": 6,
    "coderouter-release.yml": 2,
    "command-palette-search-benchmarks.yml": 4,
    "dogfood-artifact-publish.yml": 1,
    "ios-app-store.yml": 2,
    "ios-appstore-upload.yml": 1,
    "ios-e2e.yml": 3,
    "ios-screenshots.yml": 2,
    "ios-streamed-validate.yml": 1,
    "iroh-release-gate.yml": 2,
    "iroh-v2.yml": 2,
    "nightly-next-canary.yml": 1,
    "nightly-next-launch-smoke.yml": 3,
    "nightly-next-train.yml": 1,
    "nightly-next-update-e2e.yml": 2,
    "nightly.yml": 14,
    "perf-activation.yml": 4,
    "plain-paste-worker.yml": 1,
    "rcodesign-parity-proof.yml": 11,
    "relay-publish-npm.yml": 3,
    "relay-tls.yml": 3,
    "release.yml": 2,
    "reload-build.yml": 3,
    "remote-daemon.yml": 3,
    "repair-v0-64-25-helper-rpaths.yml": 4,
    "resume-nightly-notarization.yml": 2,
    "seed-derived-data.yml": 7,
    "seed-swiftpm-manifests.yml": 3,
    "signing-keychain-macos.yml": 3,
    "stable-next-update-e2e.yml": 2,
    "terminal-hang-diagnostics.yml": 6,
    "test-e2e.yml": 6,
    "test-feed-reply-providers.yml": 3,
    "test-ios.yml": 1,
    "test-macos-suite.yml": 2,
    "tmux-corpus.yml": 1,
}


def literal_lines() -> list[tuple[str, str]]:
    found = []
    for base in DIRS:
        for path in sorted(base.rglob("*.y*ml")):
            job = None
            for line in path.read_text(encoding="utf-8").splitlines():
                head = re.match(r"^  ([A-Za-z0-9_-]+):\s*$", line)
                if head:
                    job = head.group(1)
                # A need read counts as the label its pool maps it to (need_pools.resolve_reads()): a job that names
                # cmux-need-mac26-6c still lands on blacksmith-6vcpu-macos-26, so the baseline counts it the same.
                code = need_pools.resolve_reads(line.split(" #", 1)[0])
                # A dispatch choice naming a need (`- cmux-need-mac26-6c`) is the label its picker maps it to.
                option = re.fullmatch(r"(\s*-\s+)(cmux-need-[a-z0-9-]+)\s*", code)
                if option and need_pools.resolves_to(option.group(2)):
                    code = option.group(1) + need_pools.resolves_to(option.group(2))
                if code.lstrip().startswith("#"):
                    continue
                if (path.name, job) in PR_GATES | NIGHTLY_ADVANCER and code.lstrip().startswith("runs-on:"):
                    continue
                for label in LABEL.findall(code):
                    found.append((path.name, label))
    return found


def linux_offenders(lines: list[tuple[str, str]]) -> list[str]:
    return sorted({f"{name}: {label}" for name, label in lines
                   if LABEL.match(label) and not MAC.match(label) and name not in CLA_POLICY | PORT_GATED | TESTBOX | OVERFLOW_PROBE
                   and not (ARM_WINDOWS.match(label) and name in ARM_WINDOWS_FILES)})


def mac_growth(lines: list[tuple[str, str]], baseline: dict[str, int]) -> dict[str, int]:
    count = Counter(name for name, label in lines if MAC.match(label))
    return {name: n for name, n in count.items() if n > baseline.get(name, 0)}


class NoBlacksmithLabels(unittest.TestCase):
    def test_no_blacksmith_linux_label_outside_the_named_leftovers(self) -> None:
        self.assertEqual(linux_offenders(literal_lines()), [])

    def test_blacksmith_macos_literals_only_shrink(self) -> None:
        self.assertEqual(mac_growth(literal_lines(), MAC_BASELINE), {})

    def test_the_baseline_has_no_slack(self) -> None:
        count = Counter(name for name, label in literal_lines() if MAC.match(label))
        slack = {name: (n, count.get(name, 0)) for name, n in MAC_BASELINE.items() if count.get(name, 0) < n}
        self.assertEqual(slack, {}, "lower these MAC_BASELINE entries to the new count (it only shrinks)")

    def test_a_new_label_fails(self) -> None:
        for label in ("blacksmith-2vcpu-ubuntu-2404", "blacksmith-8vcpu-ubuntu-2404", "blacksmith-4vcpu-ubuntu-2404-arm",
                      "blacksmith-4vcpu-windows-2025"):
            self.assertEqual(linux_offenders([("x.yml", label)]), [f"x.yml: {label}"])
        self.assertEqual(mac_growth([("x.yml", "blacksmith-6vcpu-macos-26")], {}), {"x.yml": 1})
        self.assertEqual(linux_offenders([("x.yml", "cmux-linux")]), [])
        self.assertEqual(linux_offenders([("cmux-tui.yml", "blacksmith-4vcpu-ubuntu-2404-arm")]), [])
        self.assertEqual(linux_offenders([("cmux-tui.yml", "blacksmith-4vcpu-ubuntu-2404")]),
                         ["cmux-tui.yml: blacksmith-4vcpu-ubuntu-2404"])


if __name__ == "__main__":
    unittest.main()
