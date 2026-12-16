#!/usr/bin/env python3
"""A docs-only fallback call never cancels the pull request's own run of the workflow it calls.

docs-only-fallback.yml calls a pull-request workflow when that workflow's `paths:` could have skipped it wrongly, and
every due one when its gate cannot read the head's runs (an API 403 or 5xx). A called workflow evaluates its own
workflow-level `concurrency:` in the caller's context, so a group keyed only on the pull request number (or its merge
ref) is the same group the direct run sits in, and `cancel-in-progress` cancels the direct run. On 2026-12-13 the gate
hit the App's rate limit on cmux#72633, #80161 and #81134; each call of changed-tests.yml cancelled that head's direct
`Changed test files run` 23-33 s in, at "Checking out the ref" (runs 49135901411, 49137254574, 49136239507), and the
cancelled check stayed on the head.

Checked: every workflow the fallback calls with a workflow-level group keys it apart for a call. The group names
`github.workflow` (the caller's name inside a call), or the workflow is in KEYED_PER_RUN with why.
"""

from __future__ import annotations

import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"
FALLBACK = WORKFLOWS / "docs-only-fallback.yml"
KEYED_PER_RUN = {
    "pr-checks.yml": "its pull_request group already ends in github.run_id, so no two runs share one",
}


class _Loader(yaml.SafeLoader):
    """Leaves `on` a string, as Actions reads it."""


_Loader.yaml_implicit_resolvers = {
    first: [(tag, pat) for tag, pat in resolvers if not (first in "yYnNoO" and tag == "tag:yaml.org,2002:bool")]
    for first, resolvers in yaml.SafeLoader.yaml_implicit_resolvers.items()
}


def load(path: Path) -> dict:
    return yaml.load(path.read_text(encoding="utf-8"), Loader=_Loader) or {}


def called() -> list[str]:
    out = []
    for job in (load(FALLBACK).get("jobs") or {}).values():
        uses = str((job or {}).get("uses") or "")
        if uses.startswith("./.github/workflows/"):
            out.append(uses.rsplit("/", 1)[-1])
    return sorted(set(out))


def findings() -> list[str]:
    out = []
    for name in called():
        conc = load(WORKFLOWS / name).get("concurrency")
        group = conc.get("group") if isinstance(conc, dict) else conc
        if not group or name in KEYED_PER_RUN:
            continue
        if "github.workflow" not in str(group):
            out.append(f"{name}: its group {str(group)[:80]!r}... is the direct run's group inside a fallback call, so "
                       "the call cancels the direct run: key a call apart, e.g. append "
                       "${{ github.workflow != 'NAME' && format('-call-{0}', github.run_id) || '' }}")
    return out


class FallbackCallKeepsDirectRun(unittest.TestCase):
    def test_the_fallback_calls_something(self):
        self.assertIn("changed-tests.yml", called())

    def test_a_call_never_shares_the_direct_runs_group(self):
        problems = findings()
        self.assertEqual(problems, [], "\n  ".join([""] + problems))

    def test_keyed_per_run_names_called_workflows(self):
        self.assertEqual(sorted(set(KEYED_PER_RUN) - set(called())), [])


if __name__ == "__main__":
    unittest.main()
