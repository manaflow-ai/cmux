#!/usr/bin/env python3
"""The PR autofix runs the live scripts/ci, not the base's committed copy, from its own script folder.

Jobs lay ci-infra/stable over the checkout's scripts/ci (RFD 0284), but the autofix restores a second scripts/ci from
the pull request's base into $RUNNER_TEMP/autofix and base-autofix.sh runs ../ci/cmux-tui-fmt.sh from there. That copy is
updated by nothing, so a fix that was live everywhere else never reached it and heads went red on it (cmux#89033).
"""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci" / "_vendor"))
import yaml  # noqa: E402

WORKFLOW = ROOT / ".github" / "workflows" / "cmux-next-pr-autofix.yml"
FOLDER = "$RUNNER_TEMP/autofix"
LAID = "${{ runner.temp }}/autofix/scripts/ci"


def code(step: dict) -> str:
    return "\n".join(line for line in str(step.get("run", "")).splitlines() if not line.lstrip().startswith("#"))


def restores_ci(step: dict) -> bool:
    run = code(step)
    return f'--work-tree="{FOLDER}" restore' in run and "scripts/ci" in run


def findings(doc: dict) -> list[str]:
    out = []
    for name, job in (doc.get("jobs") or {}).items():
        stale = False
        for step in job.get("steps") or []:
            if restores_ci(step):
                stale = True
            elif str(step.get("uses", "")).endswith("/ci-infra-lay") and (step.get("with") or {}).get("path") == LAID:
                stale = False
            elif stale and (f"{FOLDER}/scripts/" in code(step) or "$AUTOFIX/" in code(step)):
                out.append(f"{name}: step {step.get('name')!r} runs the base's committed scripts/ci")
    return out


class AutofixRunsLiveCiScripts(unittest.TestCase):
    def setUp(self) -> None:
        self.doc = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))

    def test_the_restored_folder_gets_the_live_scripts_before_its_first_use(self) -> None:
        self.assertEqual(findings(self.doc), [])
        restoring = [name for name, job in self.doc["jobs"].items() if any(map(restores_ci, job.get("steps") or []))]
        self.assertEqual(sorted(restoring), ["action-areas", "repair"])

    def test_the_check_sees_a_missing_lay(self) -> None:
        for job in self.doc["jobs"].values():
            job["steps"] = [s for s in job.get("steps") or [] if (s.get("with") or {}).get("path") != LAID]
        self.assertEqual({f.split(":")[0] for f in findings(self.doc)}, {"action-areas", "repair"})

    def test_the_context_artifact_carries_the_bases_bytes(self) -> None:
        # repair compares the artifact with the base's blobs; the laid copy in it would never match.
        step = next(s for s in self.doc["jobs"]["action-areas"]["steps"] if s.get("id") == "context")
        self.assertIn('git show "$BASE_SHA:$helper" > "$context/$helper"', step["run"])
        self.assertIn("BASE_SHA", step.get("env") or {})


if __name__ == "__main__":
    unittest.main()
