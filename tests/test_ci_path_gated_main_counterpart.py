#!/usr/bin/env python3
"""A path-gated pull request workflow has a main-side run, or a written reason it has none.

A workflow whose `pull_request` trigger has `paths:` runs only on a change that touches them. If nothing runs it on
the base, a red that gets in (a stale-base race, a direct push, a rebase over a conflict) stays hidden until the next
pull request touches those paths, and that PR takes the blame: 2026-12-06 the acpmux shard gate and
test_ci_daemon_pr_member_steps were red on feat-cmux-next for every PR touching acpmux or cmux-tui-core, and no main
push showed it (cmux#68440 waited on the fix).

A main-side counterpart is any of: a `push` trigger that reaches feat-cmux-next or main (its own `paths:` are fine, the
same paths gate both sides), a `schedule`, a `merge_group`, or a `workflow_call` another workflow calls (the post-merge
batch calls the step-table workflows). Anything else must be listed in scripts/ci/path-gated-main-counterpart.json
`uncovered` with a reason. The list is a ratchet: a new uncovered workflow fails, and so does an entry that has gained a
counterpart or lost its path gate (delete the entry).

Run: python3 -I tests/test_ci_path_gated_main_counterpart.py
"""

from __future__ import annotations

import json
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"
LEDGER = ROOT / "scripts" / "ci" / "path-gated-main-counterpart.json"
BASES = ("feat-cmux-next", "main")


def triggers(path: Path) -> dict:
    doc = yaml.safe_load(path.read_text(encoding="utf-8")) or {}
    on = doc.get(True, doc.get("on")) or {}  # YAML 1.1 reads a bare `on` key as True
    if isinstance(on, str):
        return {on: None}
    if isinstance(on, list):
        return {name: None for name in on}
    return on


def is_path_gated(on: dict) -> bool:
    pr = on.get("pull_request") if "pull_request" in on else on.get("pull_request_target")
    return isinstance(pr, dict) and bool(pr.get("paths"))


def reaches_base(push: object) -> bool:
    if push is None or push is True:
        return True  # `push:` with no filter runs on every branch
    if not isinstance(push, dict):
        return False
    branches = push.get("branches")
    if branches is None:
        return not push.get("branches-ignore") or not any(b in push["branches-ignore"] for b in BASES)
    return any(b in BASES or b in ("**", "*") for b in branches)


def called_by_another(name: str, texts: dict[str, str]) -> bool:
    return any(f"./.github/workflows/{name}" in text for other, text in texts.items() if other != name)


def analyze() -> tuple[set[str], set[str]]:
    """(path-gated workflows, the ones with no main-side run)."""
    texts = {p.name: p.read_text(encoding="utf-8") for p in sorted(WORKFLOWS.glob("*.yml"))}
    gated: set[str] = set()
    uncovered: set[str] = set()
    for path in sorted(WORKFLOWS.glob("*.yml")):
        on = triggers(path)
        if not is_path_gated(on):
            continue
        gated.add(path.name)
        covered = (
            ("push" in on and reaches_base(on["push"]))
            or "schedule" in on
            or "merge_group" in on
            or ("workflow_call" in on and called_by_another(path.name, texts))
        )
        if not covered:
            uncovered.add(path.name)
    return gated, uncovered


class PathGatedMainCounterpart(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.gated, cls.uncovered = analyze()
        cls.ledger = json.loads(LEDGER.read_text(encoding="utf-8"))["uncovered"]

    def test_the_scan_sees_path_gated_workflows(self) -> None:
        self.assertGreater(len(self.gated), 30)
        self.assertIn("cmux-next.yml", self.gated)

    def test_a_path_gated_workflow_has_a_main_side_run_or_a_reason(self) -> None:
        new = sorted(self.uncovered - set(self.ledger))
        self.assertEqual(new, [], "no push (to feat-cmux-next/main), schedule, merge_group or caller runs these on the base: "
                         "add `push: branches: [feat-cmux-next, main]` with the same paths, or a reason in "
                         "scripts/ci/path-gated-main-counterpart.json")

    def test_the_ledger_has_no_stale_entry(self) -> None:
        stale = sorted(set(self.ledger) - self.uncovered)
        self.assertEqual(stale, [], "these now have a main-side run or no path gate: delete their ledger entries")

    def test_every_entry_says_why(self) -> None:
        for name, reason in self.ledger.items():
            with self.subTest(workflow=name):
                self.assertGreater(len(reason.strip()), 20)

    def test_the_detector_catches_a_workflow_with_no_counterpart(self) -> None:
        pr_only = {"pull_request": {"paths": ["a/**"]}}
        self.assertTrue(is_path_gated(pr_only))
        self.assertFalse(reaches_base(pr_only.get("push")) if "push" in pr_only else False)
        self.assertTrue(reaches_base({"branches": ["feat-cmux-next"], "paths": ["a/**"]}))
        self.assertFalse(reaches_base({"branches": ["release/*"]}))
        self.assertFalse(is_path_gated({"pull_request": {"types": ["opened"]}}))


if __name__ == "__main__":
    unittest.main()
