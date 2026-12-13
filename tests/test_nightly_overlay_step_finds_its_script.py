#!/usr/bin/env python3
"""Run the Nightly overlay in the staged preflight and runner picker workspaces.

docs/ci/nightly-workflow-notes/2026-12-13-overlay-step-finds-its-script.md
"""
from __future__ import annotations

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/nightly.yml"
HELPER = Path("scripts/ci/nightly-steps/use-local-cmux-infra.sh")


class OverlayStepFindsItsScript(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.jobs = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))["jobs"]

    def setUp(self) -> None:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.workspace = self.root / "workspace"
        self.workspace.mkdir()

    def run_step(self, job: str) -> str:
        step = next(
            step for step in self.jobs[job]["steps"]
            if step.get("name", "").startswith("Use local cmux-infra scripts/ci")
        )
        env = {
            "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
            "GITHUB_WORKSPACE": str(self.workspace),
            "GITHUB_JOB": job,
            "GITHUB_ENV": str(self.root / "github_env"),
            "RUNNER_TEMP": str(self.root),
            "HOME": str(self.root / "home"),
            "CMUX_INFRA_LOCAL_DIR": str(self.root / "host"),
            "GLAEDA_GIT_MIRROR_DIR": str(self.root / "mirror"),
        }
        out = subprocess.run(
            ["bash", "-ec", step["run"]], cwd=self.workspace, env=env, text=True, capture_output=True, timeout=20
        )
        self.assertEqual(out.returncode, 0, out.stderr)
        return out.stdout

    def check_overlay(self, job: str, path: str) -> None:
        target = self.workspace / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text("in tree")
        source = self.root / "host/scripts/ci" / target.name
        source.parent.mkdir(parents=True)
        source.write_text("local overlay")
        self.run_step(job)
        self.assertEqual(target.read_text(), "local overlay")

    def test_staged_preflight(self) -> None:
        self.check_overlay("runner-preflight", "scripts/ci/nightly_runner_preflight.py")

    def test_picker_side_checkout(self) -> None:
        self.check_overlay("pick-nightly-build-runner", ".publish-tooling/scripts/ci/nightly_build_runner.py")

    def test_picker_ignores_leftover_root_helper(self) -> None:
        stale = self.workspace / HELPER
        stale.parent.mkdir(parents=True)
        stale.write_text("exit 97\n")
        self.check_overlay("pick-nightly-build-runner", ".publish-tooling/scripts/ci/nightly_build_runner.py")

    def test_no_checkout_is_not_a_failure(self) -> None:
        self.assertIn("no scripts/ci checkout yet", self.run_step("runner-preflight"))


if __name__ == "__main__":
    unittest.main()
