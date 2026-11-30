#!/usr/bin/env python3
"""No workflow names a Blacksmith Linux, ARM or Windows label, and the Blacksmith macOS literals only shrink.

Leo, 2026-11-29: "dont keep teh bullshit labels around anymore anywhere esp for jobs like we have our own borgified
stuff". A job sat 236 min on a Blacksmith label no runner served. feat-cmux-next retired its runs-on literals in
cmux#68244 (tests/test_ci_runs_on_live_set.py there); this is main's lint, as cmuxterm-hq#41654's lint is that repo's.

Every non-comment line under .github/workflows and .github/actions counts: runs-on, matrix rows, choice options,
input defaults and label lists alike, because any of them can reach runs-on.

Linux x64 goes to cmux-linux, or to a one-job cmux-gcp-*-jit-x64 label for a job that holds a write token or secret.
ARM goes to ubuntu-24.04-arm, Windows to windows-2025.

macOS: main's Mac routing still ends in Blacksmith macOS for fork pull requests and the signing jobs (the
GitHub-hosted Mac ban, tests/test_ci_no_github_hosted_macos.py, and the no-secrets-on-persistent-Macs rule leave no
other one-job Mac). MAC_BASELINE pins today's count per file; it may only go down, and a file not listed may add none.
"""
from __future__ import annotations

import re
import unittest
from collections import Counter
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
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
    "plain-paste-worker.yml": 2,
    "rcodesign-parity-proof.yml": 11,
    "relay-publish-npm.yml": 3,
    "relay-tls.yml": 4,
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
            for line in path.read_text(encoding="utf-8").splitlines():
                code = line.split(" #", 1)[0]
                if code.lstrip().startswith("#"):
                    continue
                for label in LABEL.findall(code):
                    found.append((path.name, label))
    return found


def linux_offenders(lines: list[tuple[str, str]]) -> list[str]:
    return sorted({f"{name}: {label}" for name, label in lines
                   if LABEL.match(label) and not MAC.match(label) and name not in CLA_POLICY | PORT_GATED | TESTBOX | OVERFLOW_PROBE})


def mac_growth(lines: list[tuple[str, str]], baseline: dict[str, int]) -> dict[str, int]:
    count = Counter(name for name, label in lines if MAC.match(label))
    return {name: n for name, n in count.items() if n > baseline.get(name, 0)}


class NoBlacksmithLabels(unittest.TestCase):
    def test_no_blacksmith_linux_arm_or_windows_label(self) -> None:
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


if __name__ == "__main__":
    unittest.main()
