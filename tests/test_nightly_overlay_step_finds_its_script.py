#!/usr/bin/env python3
"""The nightly's cmux-infra overlay step runs its script wherever the job's checkout put it.

cmux#75047 moved the step body into scripts/ci/nightly-steps/use-local-cmux-infra.sh and ran it by its
workspace-root path; runner-preflight (no checkout, five files read from the git mirror) then failed
the NEXT nightly at its first gate (run 49089755841: "No such file or directory").
docs/ci/nightly-workflow-notes/2026-12-13-overlay-step-finds-its-script.md
"""
from __future__ import annotations

import os
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/nightly.yml"
SCRIPT = "scripts/ci/nightly-steps/use-local-cmux-infra.sh"


def overlay_run_line() -> str:
    text = WORKFLOW.read_text(encoding="utf-8")
    block = text.split("- &ci-infra-scripts-local", 1)[1].split("\n      - ", 1)[0]
    match = re.search(r"^\s*run: (?:&[\w-]+ )?(.+)$", block, re.M)
    assert match, "the &ci-infra-scripts-local step has no one-line run"
    return match.group(1)


class OverlayStepFindsItsScript(unittest.TestCase):
    def run_step(self, workspace: Path) -> subprocess.CompletedProcess[str]:
        env = {
            "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
            "GITHUB_WORKSPACE": str(workspace),
            "GITHUB_ENV": str(workspace / ".github_env"),
            "RUNNER_TEMP": str(workspace / ".tmp"),
            "HOME": str(workspace / ".home"),
            "CMUX_INFRA_LOCAL_DIR": str(workspace / ".none"),
            "GLAEDA_GIT_MIRROR_DIR": str(workspace / ".none"),
        }
        (workspace / ".tmp").mkdir()
        return subprocess.run(
            ["bash", "-e", "-c", overlay_run_line()], cwd=workspace, env=env, text=True, capture_output=True, timeout=60
        )

    def with_script_at(self, prefix: str) -> subprocess.CompletedProcess[str]:
        with tempfile.TemporaryDirectory() as tmp:
            ws = Path(tmp)
            if prefix is not None:
                dest = ws / prefix / SCRIPT
                dest.parent.mkdir(parents=True)
                shutil.copy(ROOT / SCRIPT, dest)
            return self.run_step(ws)

    def test_runs_the_root_copy(self) -> None:
        out = self.with_script_at("")
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertIn("cmux-infra local overlay", out.stdout)

    def test_runs_a_copy_under_a_side_checkout(self) -> None:
        out = self.with_script_at(".publish-tooling")
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertNotIn("no copy of", out.stdout)
        self.assertIn("cmux-infra local overlay", out.stdout)

    def test_no_copy_is_not_a_failure(self) -> None:
        out = self.with_script_at(None)
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertIn("no copy of use-local-cmux-infra.sh", out.stdout)

    def test_runner_preflight_reads_the_script(self) -> None:
        text = WORKFLOW.read_text(encoding="utf-8")
        job = text.split("\n  runner-preflight:\n", 1)[1].split("\n  nightly-handoff-gate:\n", 1)[0]
        files = re.search(r"files=\((.*)\)", job)
        self.assertIsNotNone(files)
        self.assertIn('"$ci/nightly-steps/use-local-cmux-infra.sh"', files.group(1))


if __name__ == "__main__":
    unittest.main()
