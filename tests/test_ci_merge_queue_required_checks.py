#!/usr/bin/env python3
"""Every required check on main must also report for merge queue runs.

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

# The required status checks on main. Each must report for merge queue runs.
REQUIRED_NAMES = _required_status_checks.REQUIRED_CHECKS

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
    print("PASS: every required check reports on merge_group exactly once")
    return 0


if __name__ == "__main__":
    sys.exit(main())
