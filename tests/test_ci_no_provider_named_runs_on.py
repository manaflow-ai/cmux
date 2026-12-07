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


def provider_named(text: str) -> list[tuple[int, str]]:
    """(line number, label) for each provider-named label a runner-label key, or a list under one, holds."""
    hits: list[tuple[int, str]] = []
    under = None
    for number, raw in enumerate(text.splitlines(), 1):
        line = strip_comment(raw)
        if not line.strip():
            continue
        indent = len(line) - len(line.lstrip())
        if LABEL_KEY.match(line):
            under = indent if line.rstrip().endswith(":") else None
            hits += [(number, m.group(0)) for m in PROVIDER_NAMED.finditer(line.split(":", 1)[1])]
            continue
        if under is not None and indent > under and LIST_ITEM.match(line):
            hits += [(number, m.group(0)) for m in PROVIDER_NAMED.finditer(line)]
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


if __name__ == "__main__":
    unittest.main()
