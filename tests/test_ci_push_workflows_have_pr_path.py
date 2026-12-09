#!/usr/bin/env python3
"""Every workflow a feat-cmux-next push runs also runs before merge, or says why it cannot.

Why: in the two days to 2026-12-09, half of feat-cmux-next's base reds came from workflows that run on the
push and on no pull request, so a pull request merged green and the base went red. A workflow reaches a pull
request when it has a `pull_request` (or `pull_request_target`) trigger, or a workflow that has one calls it
(`uses: ./.github/workflows/NAME.yml`, as pr-router.yml does). Every other workflow with a push trigger that
reaches feat-cmux-next needs an entry in scripts/ci/push_only_workflows.json, of one kind:

  step      a pull request runs the same check as the ci/steps.toml step `step` (pr-pipeline.yml);
  pr-twin   a pull request runs the same check in the workflow `twin`, which this test checks reaches one;
  cost-cut  a recorded CI cost decision (`decision`) took it off pull requests; a red shows on the base;
  deploy    it publishes, deploys, signs or changes a live service, with secrets a pull request must not hold;
  seed      it writes a cache or seed from the base that pull requests read;
  dispatch  it only starts or schedules other runs for the base;
  probe     a measurement or end-to-end probe of live services or fleet hardware, or a self-test that a push to
            its own file starts; not a verdict on a change;
  advisory  it reports on the tip and gates nothing (an upstream advisory, a pin's age, a results-only suite).

An entry for a workflow that now reaches a pull request, or that no longer exists, fails too, so the list only
holds what is still push-only. Handbook: cmuxterm-hq docs/handbook/push-only-workflow-skips-pr-gate.md.
"""

from __future__ import annotations

import fnmatch
import json
import re
import sys
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW_DIR = ROOT / ".github" / "workflows"
ALLOWLIST = ROOT / "scripts" / "ci" / "push_only_workflows.json"
BASE = "feat-cmux-next"
KINDS = {
    "step": ("step",),
    "pr-twin": ("twin",),
    "cost-cut": ("decision",),
    "deploy": (),
    "seed": (),
    "dispatch": (),
    "probe": (),
    "advisory": (),
}
CALL = re.compile(r"uses:\s*\./\.github/workflows/([\w.-]+\.ya?ml)")

sys.path.insert(0, str(ROOT / "scripts" / "ci"))


def triggers(path: Path) -> dict:
    # BaseLoader: `on` stays the string key "on" (YAML 1.1 reads a bare `on` as True).
    doc = yaml.load(path.read_text(encoding="utf-8"), Loader=yaml.BaseLoader) or {}
    on = doc.get("on") or {}
    if isinstance(on, str):
        return {on: {}}
    if isinstance(on, list):
        return {name: {} for name in on}
    return {name: (spec or {}) for name, spec in on.items()}


def as_list(value) -> list[str]:
    if value is None:
        return []
    return [value] if isinstance(value, str) else list(value)


def push_reaches_base(push) -> bool:
    """Whether a `push:` trigger fires on a push to feat-cmux-next."""
    if not isinstance(push, dict):
        return True
    branches = as_list(push.get("branches"))
    ignored = as_list(push.get("branches-ignore"))
    if branches:
        return any(fnmatch.fnmatchcase(BASE, pattern) for pattern in branches)
    if ignored:
        return not any(fnmatch.fnmatchcase(BASE, pattern) for pattern in ignored)
    # Only a tags filter: a branch push does not fire it.
    return not as_list(push.get("tags"))


def workflows() -> dict[str, dict]:
    return {p.name: triggers(p) for p in sorted(WORKFLOW_DIR.glob("*.y*ml"))}


def reached_by_pull_request(all_triggers: dict[str, dict]) -> set[str]:
    """Workflows a pull request runs: a pull_request trigger, or a call from one that has it (transitively)."""
    reached = {name for name, on in all_triggers.items() if "pull_request" in on or "pull_request_target" in on}
    frontier = list(reached)
    while frontier:
        caller = frontier.pop()
        for callee in CALL.findall((WORKFLOW_DIR / caller).read_text(encoding="utf-8")):
            if callee not in reached and (WORKFLOW_DIR / callee).exists():
                reached.add(callee)
                frontier.append(callee)
    return reached


def push_only(all_triggers: dict[str, dict], reached: set[str]) -> set[str]:
    return {
        name
        for name, on in all_triggers.items()
        if "push" in on and push_reaches_base(on["push"]) and name not in reached
    }


def allowlist() -> dict[str, dict]:
    return json.loads(ALLOWLIST.read_text(encoding="utf-8"))["workflows"]


class PushWorkflowsHavePrPath(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.triggers = workflows()
        cls.reached = reached_by_pull_request(cls.triggers)
        cls.push_only = push_only(cls.triggers, cls.reached)

    def test_every_push_only_workflow_is_listed_with_a_reason(self) -> None:
        self.assertTrue(ALLOWLIST.exists(), f"{ALLOWLIST.relative_to(ROOT)} is missing")
        missing = sorted(self.push_only - set(allowlist()))
        self.assertEqual(
            missing,
            [],
            "These workflows run on a feat-cmux-next push and on no pull request, so a pull request can merge "
            "green and turn the base red. Give each a pull_request trigger on its paths, call it from "
            "pr-router.yml (scripts/ci/pr_router.json), or add it to scripts/ci/push_only_workflows.json "
            "with a kind and a reason.",
        )

    def test_no_stale_entries(self) -> None:
        stale = sorted(set(allowlist()) - self.push_only)
        self.assertEqual(stale, [], "Listed but no longer push-only (or gone): drop them from the list.")

    def test_each_entry_has_a_known_kind_and_its_fields(self) -> None:
        bad = []
        for name, entry in sorted(allowlist().items()):
            kind = entry.get("kind")
            if kind not in KINDS:
                bad.append(f"{name}: kind {kind!r} is not one of {sorted(KINDS)}")
                continue
            for field in ("why", *KINDS[kind]):
                if len(str(entry.get(field, "")).strip()) < (20 if field == "why" else 3):
                    bad.append(f"{name}: kind {kind} needs `{field}`")
        self.assertEqual(bad, [])

    def test_step_twins_exist(self) -> None:
        import ci_steps

        steps = ci_steps.raw_steps()
        bad = [
            f"{name}: ci/steps.toml has no step {entry['step']!r}"
            for name, entry in sorted(allowlist().items())
            if entry.get("kind") == "step" and entry["step"] not in steps
        ]
        self.assertEqual(bad, [])

    def test_workflow_twins_run_on_pull_requests(self) -> None:
        bad = [
            f"{name}: its twin {entry['twin']} runs on no pull request"
            for name, entry in sorted(allowlist().items())
            if entry.get("kind") == "pr-twin" and entry["twin"] not in self.reached
        ]
        self.assertEqual(bad, [])

    def test_detector_sees_the_shapes(self) -> None:
        self.assertTrue(push_reaches_base({"branches": ["feat-cmux-next"]}))
        self.assertTrue(push_reaches_base({"branches": ["feat-*"]}))
        self.assertTrue(push_reaches_base({}))
        self.assertTrue(push_reaches_base({"paths": ["x/**"]}))
        self.assertFalse(push_reaches_base({"tags": ["v*"]}))
        self.assertFalse(push_reaches_base({"branches": ["nightly-next"]}))
        self.assertFalse(push_reaches_base({"branches-ignore": ["feat-*"]}))


if __name__ == "__main__":
    unittest.main()
