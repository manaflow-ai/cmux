#!/usr/bin/env python3
"""No workflow triggers on merge_group: the repository has no merge queue (RFD 0217 row R27).

No ruleset turns a merge queue on and the last merge_group run was 2026-09-30, so the trigger
was deleted from every workflow. This guard keeps it gone: a merge_group trigger would bring back
a second event shape every job has to handle. The required checks themselves are owned by
scripts/ci/required_status_checks.py; this file only reads that copy to name it.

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
import required_status_checks as _required_status_checks  # noqa: E402,F401


def triggers(doc: dict) -> object:
    # PyYAML reads a bare `on:` key as True.
    return doc.get("on", doc.get(True)) if isinstance(doc, dict) else None


def main() -> int:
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
