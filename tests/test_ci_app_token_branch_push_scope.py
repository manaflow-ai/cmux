#!/usr/bin/env python3
"""An App token that pushes a feat-cmux-next-based branch asks for `workflows: write`.

GitHub checks a pushed ref's workflow files against the default branch (main). A
branch cut from feat-cmux-next differs from main in .github/workflows, so a push
with a token minted without the workflows permission is refused:

  ! [remote rejected] HEAD -> lane/objc-probes-auto-858583d33753 (Unable to determine
  if workflow can be created or updated due to timeout; `workflows` scope may be required.)

That kept `cmux-next objc selector probe heal` red on feat-cmux-next on 2026-12-10
(runs 48511170390, 48560756030). fixit-handoff.yml and post_merge_batch already mint
with workflows write for the same reason.

The rule: in every workflow, a step whose `run` does `git push ... refs/heads/...`
with a token from `actions/create-github-app-token` (through its env) must use a
token step that requests `permission-workflows: write`, or requests no permission
list at all (the installation's full set). MAIN_BASED lists workflows whose pushed
branches are cut from main, where the workflow files match.
"""

from __future__ import annotations

import re
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"

# Workflows whose pushed branches start from main (no workflow-file difference to main).
MAIN_BASED = {
    # main_compile_attribution.py: a fix-forward or revert onto main's head.
    "ci-compile-attribution.yml",
}

TOKEN_REF = re.compile(r"steps\.([A-Za-z0-9_-]+)\.outputs\.token")
BRANCH_PUSH = re.compile(r"git push\b[^\n]*refs/heads/")
# A push straight onto a base branch carries only its own commits, which touch no workflow file.
BASE_PUSH = re.compile(r"git push\b[^\n]*refs/heads/(feat-cmux-next|main)\b")


def offenders() -> list[str]:
    found: list[str] = []
    for path in sorted(WORKFLOWS.glob("*.yml")):
        if path.name in MAIN_BASED:
            continue
        doc = yaml.safe_load(path.read_text()) or {}
        for job_name, job in (doc.get("jobs") or {}).items():
            steps = (job or {}).get("steps") or []
            tokens = {
                step["id"]: step.get("with") or {}
                for step in steps
                if isinstance(step, dict) and step.get("id")
                and "create-github-app-token" in str(step.get("uses", ""))
            }
            for step in steps:
                run = str((step or {}).get("run", "")) if isinstance(step, dict) else ""
                pushes = [line for line in run.splitlines() if BRANCH_PUSH.search(line)]
                if not pushes or all(BASE_PUSH.search(line) for line in pushes):
                    continue
                mints = [
                    tokens[token_id]
                    for value in (step.get("env") or {}).values()
                    for token_id in TOKEN_REF.findall(str(value))
                    if token_id in tokens
                ]
                if not mints:
                    continue
                if any(
                    not any(str(k).startswith("permission-") for k in mint)
                    or str(mint.get("permission-workflows", "")) == "write"
                    for mint in mints
                ):
                    continue
                found.append(f"{path.name}: job {job_name}, step {step.get('name')!r} pushes a branch with "
                             "an App token minted without permission-workflows: write")
    return found


class AppTokenBranchPushScopeTest(unittest.TestCase):
    def test_branch_pushes_mint_workflows_write(self) -> None:
        self.assertEqual(offenders(), [])

    def test_objc_probe_heal_is_covered(self) -> None:
        text = (WORKFLOWS / "cmux-next-objc-probe-heal.yml").read_text()
        self.assertRegex(text, BRANCH_PUSH)


if __name__ == "__main__":
    unittest.main()
