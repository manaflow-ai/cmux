#!/usr/bin/env python3
"""Every required check of the branch this tree targets must also report for merge queue runs.

GitHub waits for each required check on the merge group commit. A check whose
workflow does not trigger on merge_group never reports there, and the queue
entry waits until it times out.

The list of required checks is not this file's to declare: it is a copy of a
repository ruleset, and it is owned by scripts/ci/required_status_checks.py,
which reconciles that copy against GitHub. This file reads the copy and the
workflows, so it can only see disagreements inside the tree.
"""

from __future__ import annotations

import importlib.util
import sys
from pathlib import Path

import yaml


ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"

# Imported by name, never loaded by path: one module object per file (tests/test_script_module_loads.py).
if str(ROOT / "scripts/ci") not in sys.path:
    sys.path.insert(0, str(ROOT / "scripts/ci"))
import required_status_checks as _required_status_checks  # noqa: E402

# Required checks are per branch: this tree's branch (required_status_checks.checkout_branch) and its list.
# Each must report for merge queue runs.
BRANCH = _required_status_checks.checkout_branch(ROOT)
REQUIRED_NAMES = _required_status_checks.required_checks_for(ROOT)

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

def triggers(document: dict) -> set[str]:
    """Return workflow event names from GitHub Actions YAML."""
    # PyYAML reads the bare key `on` as boolean True.
    on = document.get("on", document.get(True))
    if isinstance(on, str):
        return {on}
    if isinstance(on, list):
        return set(on)
    if isinstance(on, dict):
        return set(on)
    return set()


def merge_group_check_names() -> dict[str, list[str]]:
    """Collect check names that can be emitted for merge-group runs."""
    names: dict[str, list[str]] = {}
    for path in sorted([*WORKFLOWS.glob("*.yml"), *WORKFLOWS.glob("*.yaml")]):
        document = yaml.safe_load(path.read_text(encoding="utf-8"))
        if not isinstance(document, dict) or "merge_group" not in triggers(document):
            continue
        for job_id, job in (document.get("jobs") or {}).items():
            if not isinstance(job, dict):
                continue
            # A job that excludes merge_group in its `if` never reports there.
            condition = str(job.get("if", ""))
            if "merge_group" in condition and "!=" in condition:
                continue
            name = str(job.get("name", job_id))
            if "${{" in name:
                # A name that differs only on a title or body edit (pattern pr-edit-fans-out-ci) is
                # its merge-group name with the event's own context. An unknown expression stays as
                # written, so it matches nothing.
                from test_ci_pr_runs_cancel_superseded import ExpressionError, pr_context, resolve

                context = pr_context(document, "pull_request", 101, 1)
                context["github"]["event_name"] = "merge_group"
                context["github"]["event"] = {"merge_group": {"head_sha": "a" * 40, "base_sha": "b" * 40}}
                try:
                    name = str(resolve(name, context))
                except (ExpressionError, KeyError, IndexError, TypeError, ValueError):
                    pass
            names.setdefault(name, []).append(path.name)
    return names


def main() -> int:
    """Validate required merge-queue check ownership and uniqueness."""
    problems = snapshot_problems()
    if problems:
        print("FAIL: the per-branch required checks disagree with the ruleset snapshots: " + "; ".join(problems))
        return 1
    reported = merge_group_check_names()
    missing = [name for name in REQUIRED_NAMES if name not in reported]
    if missing:
        print(
            "FAIL: these required checks never report on merge_group, so a merge "
            f"queue entry would wait forever: {', '.join(missing)}"
        )
        return 1
    duplicated = {
        name: files for name, files in reported.items()
        if name in REQUIRED_NAMES and len(files) > 1
    }
    if duplicated:
        print(f"FAIL: more than one merge_group job reports the same required check: {duplicated}")
        return 1
    print(f"PASS: every required check on {BRANCH} ({len(REQUIRED_NAMES)}) reports on merge_group exactly once")
    return 0


if __name__ == "__main__":
    sys.exit(main())
