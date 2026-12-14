#!/usr/bin/env python3
"""No workflow triggers on merge_group: the repository has no merge queue (RFD 0217 row R27).

No ruleset turns a merge queue on and the last merge_group run was 2026-09-30, so the trigger
was deleted from every workflow. This guard keeps it gone: a merge_group trigger would bring back
a second event shape every job has to handle. The required checks themselves are owned by
scripts/ci/required_status_checks.py; this file checks that copy against the
ruleset snapshots below (required-checks-drift.yml retakes them when GitHub changes).

scripts/ci/workloads/ci-guard.sh (a cmux-infra copy) runs this file by path.
"""

from __future__ import annotations

import sys
from pathlib import Path

import yaml


ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"

# Imported by name, never loaded by path: one module object per file (tests/test_script_module_loads.py).
if str(ROOT / "scripts/ci") not in sys.path:
    sys.path.insert(0, str(ROOT / "scripts/ci"))
import required_status_checks as _required_status_checks  # noqa: E402

# Snapshots of each branch's live rules (gh api repos/manaflow-ai/cmux/rules/branches/BRANCH, the
# required_status_checks rule's contexts and every other rule's type only). REQUIRED_CHECKS_BY_BRANCH must say what
# its snapshot says; when GitHub changes, required-checks-drift.yml goes red for main and this snapshot is retaken.
RULES_SNAPSHOT = {
    "main": [
        {"type": "required_status_checks", "parameters": {"required_status_checks": [
            {"context": "CLA Assistant"}, {"context": "CLA policy guard"},
            {"context": "backend migrations applied"}, {"context": "web / Web status"}]}},
    ],
    # 2026-12-12: no required_status_checks rule.
    "feat-cmux-next": [{"type": "deletion"}, {"type": "non_fast_forward"}, {"type": "pull_request"}],
}


def snapshot_problems() -> list[str]:
    """Where REQUIRED_CHECKS_BY_BRANCH and the checked-in rules snapshots disagree, and main's list kept whole."""
    problems = []
    by_branch = _required_status_checks.REQUIRED_CHECKS_BY_BRANCH
    if set(by_branch) != set(RULES_SNAPSHOT):
        problems.append(f"branches differ: mapping {sorted(by_branch)}, snapshot {sorted(RULES_SNAPSHOT)}")
    for branch, rules in sorted(RULES_SNAPSHOT.items()):
        live = _required_status_checks.required_contexts(rules)
        if set(by_branch.get(branch, ())) != live:
            problems.append(f"{branch}: REQUIRED_CHECKS_BY_BRANCH has {sorted(by_branch.get(branch, ()))}, "
                            f"its ruleset snapshot requires {sorted(live)}")
    if tuple(by_branch.get("main", ())) != tuple(_required_status_checks.REQUIRED_CHECKS):
        problems.append("main's entry is not REQUIRED_CHECKS, the list required-checks-drift.yml reconciles")
    return problems


def triggers(doc: dict) -> object:
    # PyYAML reads a bare `on:` key as True.
    return doc.get("on", doc.get(True)) if isinstance(doc, dict) else None


def main() -> int:
    problems = snapshot_problems()
    if problems:
        print("FAIL: the per-branch required checks disagree with the ruleset snapshots: " + "; ".join(problems))
        return 1
    offenders = []
    for path in sorted(list(WORKFLOWS.glob("*.yml")) + list(WORKFLOWS.glob("*.yaml"))):
        on = triggers(yaml.safe_load(path.read_text(encoding="utf-8")))
        if on == "merge_group" or (isinstance(on, (list, dict)) and "merge_group" in on):
            offenders.append(path.name)
    if offenders:
        print("FAIL: these workflows trigger on merge_group, but the repository has no merge queue: " + ", ".join(offenders))
        return 1
    print("PASS: no workflow triggers on merge_group")
    return 0


if __name__ == "__main__":
    sys.exit(main())
