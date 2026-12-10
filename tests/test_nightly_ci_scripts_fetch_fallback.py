#!/usr/bin/env python3
"""Regression tests that the nightly CI-script overlay does not fetch remotely."""
from __future__ import annotations

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WF = ROOT / ".github/workflows/nightly.yml"
SHA = "c" * 40


def step_script() -> str:
    doc = yaml.safe_load(WF.read_text(encoding="utf-8"))
    for job in doc["jobs"].values():
        for step in job.get("steps", []) or []:
            if isinstance(step, dict) and str(step.get("name", "")).startswith("Run cmux-infra's CI scripts"):
                return step["run"]
    raise AssertionError("the &ci-infra-scripts step is gone from nightly.yml")


class CiScriptsFetchFallback(unittest.TestCase):
    def test_the_overlay_has_no_remote_fetch_fallback(self) -> None:
        script = step_script()
        for forbidden in ("git fetch", "git init", "remote add", "curl", "codeload.github.com", "sleep "):
            self.assertNotIn(forbidden, script)
        self.assertIn('src="$GITHUB_WORKSPACE/scripts/ci"', script)
        self.assertIn('pin="$GITHUB_WORKSPACE/.github/ci-infra.pin"', script)

    def test_a_local_pin_and_copy_are_used_without_git_or_curl(self) -> None:
        with tempfile.TemporaryDirectory() as tmp_name:
            tmp = Path(tmp_name)
            ws = tmp / "ws"
            source = ws / "scripts/ci"
            source.mkdir(parents=True)
            (source / "tool.py").write_text("new\n")
            (ws / ".github").mkdir()
            (ws / ".github/ci-infra.pin").write_text(SHA + "\n")
            checkout = ws / "a/scripts/ci"
            checkout.mkdir(parents=True)
            (checkout / "tool.py").write_text("old\n")
            bin_dir = tmp / "bin"
            bin_dir.mkdir()
            calls = tmp / "calls"
            for name in ("git", "curl"):
                wrapper = bin_dir / name
                wrapper.write_text(f"#!/bin/sh\necho {name} >> {calls!s}\nexit 99\n")
                wrapper.chmod(0o755)
            runtime = tmp / "runtime"
            runtime.mkdir()
            env = {
                **os.environ,
                "PATH": f"{bin_dir}:{os.environ['PATH']}",
                "GITHUB_WORKSPACE": str(ws),
                "RUNNER_TEMP": str(runtime),
                "GITHUB_ENV": str(tmp / "env"),
                "GITHUB_STEP_SUMMARY": str(tmp / "summary"),
            }
            result = subprocess.run(
                ["bash", "-c", step_script()],
                cwd=ws,
                env=env,
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertEqual((checkout / "tool.py").read_text(), "new\n")
            self.assertIn("CI_INFRA_SHA=" + SHA, (tmp / "env").read_text())
            self.assertFalse(calls.exists(), "the overlay invoked a network tool")

    def test_a_missing_pin_is_fail_soft_without_network_access(self) -> None:
        with tempfile.TemporaryDirectory() as tmp_name:
            tmp = Path(tmp_name)
            ws = tmp / "ws"
            (ws / "scripts/ci").mkdir(parents=True)
            runtime = tmp / "runtime"
            runtime.mkdir()
            env = {
                **os.environ,
                "GITHUB_WORKSPACE": str(ws),
                "RUNNER_TEMP": str(runtime),
                "GITHUB_ENV": str(tmp / "env"),
                "GITHUB_STEP_SUMMARY": str(tmp / "summary"),
            }
            result = subprocess.run(
                ["bash", "-c", step_script()],
                cwd=ws,
                env=env,
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("no checked-in pin", result.stdout + result.stderr)

if __name__ == "__main__":
    unittest.main()
