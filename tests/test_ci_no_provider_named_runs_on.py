"""No workflow asks for a runner by its provider's name.

Leo, 2026-12-06: "i thought we were getting rid of the gcp labels. we have proper ones now that are provider agnostic
and can simply add them to the pool's mappings". A job asks for what it needs (`cmux-need-*`, `cmux-linux`, a
`RUNNER_POOLS` class); which machine serves that label is the pool's mapping (cmux-ci owned_elastic_runners
NEED_LABELS), never the workflow. A label naming a provider (`cmux-gcp-*`, or any `-ovh-`, `-scw-`, `-hetzner-` label)
in a runs-on, a matrix runner or a runner-label value is refused here, so the class cannot come back.
"""
from __future__ import annotations

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PROVIDER_NAMED = re.compile(
    r"(?<![A-Za-z0-9_.-])(?:cmux-gcp-[A-Za-z0-9_.-]+|[A-Za-z0-9]+(?:-[A-Za-z0-9]+)*-(?:gcp|ovh|scw|hetzner)-[A-Za-z0-9_.-]+)",
    re.I)
# Keys whose value is a runner label: runs-on itself, a matrix row feeding `runs-on: ${{ matrix.* }}`, an output or
# env value a later runs-on reads.
LABEL_KEY = re.compile(r"^\s*-?\s*(?:runs-on|runner|runs_on|pool|labels|[A-Za-z_]*RUNNER[A-Za-z_]*|[A-Z_]*_POOL|"
                       r"runner_label|label)\s*:", re.I)
LIST_ITEM = re.compile(r"^\s*-\s+")
# Files kept on a provider-named label, each with the reason. The CLA workflow and its guard are pinned byte for byte
# by scripts/ci/validate-cla-policy.rb (base-controlled: a runs-on change needs a reviewed successor pin on main first
# and a trusted exact-head review), so their label moves in that reviewed policy PR. The owned pool serves
# cmux-gcp-gate-jit-x64 meanwhile (owned_elastic_runners served_labels()).
KEPT = {
    ".github/workflows/cla.yml": "CLA policy pin: moves in a reviewed CLA policy PR",
    ".github/workflows/cla-policy-guard.yml": "CLA policy pin: moves in a reviewed CLA policy PR",
    # A trusted policy file: the web complexity gate refuses any change to it outside its own reviewed update.
    ".github/workflows/web-complexity-trusted.yml": "web complexity trusted policy: moves in its own reviewed update",
}


# Blacksmith and Namespace stay providers (Leo, 2026-12-09: "we need to make sure we still keep them, but just absorb
# them into our traits/union"): they serve a job through the pool mappings (.github/runners.json pools,
# .github/runner-vocabulary.json carriers, the RUNNER_POOLS variable), never through a label the workflow names itself.
# A blacksmith-*, nscloud-* or namespace-profile-* label in a runs-on, matrix runner or runner-label value is refused
# like a gcp one. Files that named one before this guard are in VENDOR_KEPT, which only shrinks: move a file's job to
# its cmux-need-* / size label or a RUNNER_POOLS class and drop it from the list. The re-run spill rung
# `github.run_attempt == 1 && 'cmux-need-*' || '<shape>'` passes: scripts/ci/owned_linux_spill.py writes it from the
# vocabulary's smallest fitting shape and its own detector holds it.
VENDOR_NAMED = re.compile(r"(?<![A-Za-z0-9_.-])(?:blacksmith|nscloud|namespace-profile)-[A-Za-z0-9_.-]+", re.I)
SPILL_RUNG = re.compile(r"run_attempt\s*==\s*1\s*&&\s*'cmux-need-[a-z0-9-]+'\s*\|\|\s*'nscloud-[A-Za-z0-9_.-]+'")
VENDOR_KEPT: tuple[str, ...] = (
    ".github/workflows/app-host-test-rerun.yml",
    ".github/workflows/auth-refresh-tests.yml",
    ".github/workflows/auto-resume-nightly-notarization.yml",
    ".github/workflows/billing.yml",
    ".github/workflows/build-ghosttykit.yml",
    ".github/workflows/ci-cloud-overflow-probe.yml",
    ".github/workflows/ci-macos.yml",
    ".github/workflows/ci.yml",
    ".github/workflows/cloud-command-deadlines.yml",
    ".github/workflows/cloud-machine-tests.yml",
    ".github/workflows/cloud-mvp-nightly-readback.yml",
    ".github/workflows/cloud-task-local-tests.yml",
    ".github/workflows/cmux-next-cua-helper-dev-sign.yml",
    ".github/workflows/cmux-next-dev-daily.yml",
    ".github/workflows/cmux-terminal-client-xcframework.yml",
    ".github/workflows/cmux-tui-artifacts.yml",
    ".github/workflows/cmux-tui-build-package.yml",
    ".github/workflows/cmux-tui.yml",
    ".github/workflows/coderouter-release.yml",
    ".github/workflows/command-palette-search-benchmarks.yml",
    ".github/workflows/dogfood-artifact-publish.yml",
    ".github/workflows/fast-checks.yml",
    ".github/workflows/ios-app-store.yml",
    ".github/workflows/ios-appstore-upload.yml",
    ".github/workflows/ios-e2e.yml",
    ".github/workflows/ios-screenshots.yml",
    ".github/workflows/ios-streamed-validate.yml",
    ".github/workflows/iroh-release-gate.yml",
    ".github/workflows/iroh-v2.yml",
    ".github/workflows/language-boundaries.yml",
    ".github/workflows/nightly-next-canary.yml",
    ".github/workflows/nightly-next-feed-watch.yml",
    ".github/workflows/nightly-next-launch-smoke.yml",
    ".github/workflows/nightly-next-tick.yml",
    ".github/workflows/nightly-next-train.yml",
    ".github/workflows/nightly-next-update-e2e.yml",
    ".github/workflows/nightly.yml",
    ".github/workflows/perf-activation.yml",
    ".github/workflows/plain-paste-worker.yml",
    ".github/workflows/rcodesign-parity-proof.yml",
    ".github/workflows/relay-tls.yml",
    ".github/workflows/release.yml",
    ".github/workflows/reload-build.yml",
    ".github/workflows/remote-daemon.yml",
    ".github/workflows/repair-v0-64-25-helper-rpaths.yml",
    ".github/workflows/resume-nightly-notarization.yml",
    ".github/workflows/seed-swiftpm-manifests.yml",
    ".github/workflows/signing-keychain-macos.yml",
    ".github/workflows/stable-next-update-e2e.yml",
    ".github/workflows/terminal-hang-diagnostics.yml",
    ".github/workflows/test-e2e.yml",
    ".github/workflows/test-feed-reply-providers.yml",
    ".github/workflows/test-ios.yml",
    ".github/workflows/test-macos-suite.yml",
    ".github/workflows/tmux-corpus.yml",
)


def vendor_named(text: str) -> list[tuple[int, str]]:
    """(line number, label) for each Blacksmith or Namespace label a runner-label value names outside a spill rung."""
    return provider_named(SPILL_RUNG.sub("", text), VENDOR_NAMED)


def workflow_files(root: Path = ROOT) -> list[Path]:
    github = root / ".github"
    return sorted([*github.glob("workflows/*.yml"), *github.glob("workflows/*.yaml"),
                   *github.glob("actions/**/action.yml"), *github.glob("actions/**/action.yaml")])


def strip_comment(line: str) -> str:
    out, quote = [], None
    for i, ch in enumerate(line):
        if quote:
            if ch == quote:
                quote = None
        elif ch in "'\"":
            quote = ch
        elif ch == "#" and (i == 0 or line[i - 1] in " \t"):
            break
        out.append(ch)
    return "".join(out)


def provider_named(text: str, pattern: re.Pattern | None = None) -> list[tuple[int, str]]:
    """(line number, label) for each provider-named label (PATTERN, default PROVIDER_NAMED) a runner-label key, or a
    list under one, holds."""
    pattern = pattern or PROVIDER_NAMED
    hits: list[tuple[int, str]] = []
    under = None
    for number, raw in enumerate(text.splitlines(), 1):
        line = strip_comment(raw)
        if not line.strip():
            continue
        indent = len(line) - len(line.lstrip())
        if LABEL_KEY.match(line):
            under = indent if line.rstrip().endswith(":") else None
            hits += [(number, m.group(0)) for m in pattern.finditer(line.split(":", 1)[1])]
            continue
        if under is not None and indent > under and LIST_ITEM.match(line):
            hits += [(number, m.group(0)) for m in pattern.finditer(line)]
            continue
        if under is not None and indent <= under:
            under = None
    return hits


class NoProviderNamedRunsOn(unittest.TestCase):
    def test_no_workflow_runs_on_names_a_provider(self):
        found = [f"{path.relative_to(ROOT)}:{n}: {label}" for path in workflow_files()
                 if str(path.relative_to(ROOT)) not in KEPT
                 for n, label in provider_named(path.read_text(encoding="utf-8"))]
        self.assertEqual(found, [], "ask for the provider-agnostic label (cmux-need-*, cmux-linux or a RUNNER_POOLS "
                                    "class) and add any missing one to the pool mapping, not the workflow")

    def test_every_kept_file_still_needs_its_exception(self):
        # A kept file that no longer names a provider drops out of KEPT, so the list only shrinks.
        stale = [name for name in KEPT if not provider_named((ROOT / name).read_text(encoding="utf-8"))]
        self.assertEqual(stale, [], "remove these from KEPT: they ask for an agnostic label now")

    def test_a_provider_named_label_is_refused_in_every_form(self):
        for text in (
            "jobs:\n  a:\n    runs-on: cmux-gcp-secret-jit-x64\n",
            "jobs:\n  a:\n    runs-on: ${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || 'cmux-gcp-gate-jit-x64' }}\n",
            "jobs:\n  a:\n    runs-on: [self-hosted, cmux-ovh-build-x64]\n",
            "jobs:\n  a:\n    runs-on:\n      - self-hosted\n      - cmux-scw-lane-x64\n",
            "jobs:\n  a:\n    strategy:\n      matrix:\n        include:\n          - runner: cmux-hetzner-big-x64\n",
            "jobs:\n  a:\n    env:\n      LINUX_RUNNER: 'cmux-gcp-lane-x64'\n",
        ):
            with self.subTest(text=text):
                self.assertTrue(provider_named(text), text)

    def test_agnostic_labels_comments_and_other_keys_pass(self):
        for text in (
            "jobs:\n  a:\n    runs-on: ${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || 'cmux-need-secret' }}\n",
            "jobs:\n  a:\n    runs-on: ${{ vars.CI_OVERFLOW_LINUX || 'cmux-need-gate' }}  # was cmux-gcp-gate-jit-x64\n",
            "jobs:\n  a:\n    runs-on: cmux-linux\n    steps:\n      - run: echo gcp-agent-lane-2 ovh-1\n",
        ):
            with self.subTest(text=text):
                self.assertEqual(provider_named(text), [])


    def test_no_new_workflow_names_blacksmith_or_namespace(self):
        found = [f"{path.relative_to(ROOT)}:{n}: {label}" for path in workflow_files()
                 if str(path.relative_to(ROOT)) not in VENDOR_KEPT
                 for n, label in vendor_named(path.read_text(encoding="utf-8"))]
        self.assertEqual(found, [], "Blacksmith and Namespace are providers behind the pool mapping, not labels a "
                                    "workflow names: ask for the cmux-need-* or size label, or read a RUNNER_POOLS "
                                    "class, and add the vendor shape to .github/runners.json / runner-vocabulary.json")

    def test_every_vendor_kept_file_still_needs_its_exception(self):
        stale = [name for name in VENDOR_KEPT
                 if not (ROOT / name).is_file() or not vendor_named((ROOT / name).read_text(encoding="utf-8"))]
        self.assertEqual(stale, [], "remove these from VENDOR_KEPT: they no longer name a vendor label")

    def test_vendor_labels_are_refused_outside_a_spill_rung(self):
        for text in (
            "jobs:\n  a:\n    runs-on: blacksmith-4vcpu-ubuntu-2404\n",
            "jobs:\n  a:\n    runs-on: ${{ vars.CI_OVERFLOW_LINUX || 'nscloud-ubuntu-24.04-amd64-4x16' }}\n",
            "jobs:\n  a:\n    runs-on: namespace-profile-cmux-linux\n",
            "jobs:\n  a:\n    strategy:\n      matrix:\n        include:\n          - runner: blacksmith-6vcpu-macos-26\n",
        ):
            with self.subTest(text=text):
                self.assertTrue(vendor_named(text), text)
        rung = ("jobs:\n  a:\n    runs-on: ${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || "
                "github.run_attempt == 1 && 'cmux-need-secret' || 'nscloud-ubuntu-24.04-amd64-4x16' }}\n")
        self.assertEqual(vendor_named(rung), [])
        self.assertEqual(provider_named("jobs:\n  a:\n    runs-on: blacksmith-4vcpu-ubuntu-2404\n"), [],
                         "the gcp guard is unchanged")

if __name__ == "__main__":
    unittest.main()
