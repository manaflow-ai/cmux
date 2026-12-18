#!/usr/bin/env python3
"""The shared R2 upload action only masks typed artifact-store outages."""

from __future__ import annotations

import os
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

import yaml


ROOT = Path(__file__).resolve().parents[1]
ACTION = ROOT / ".github/actions/r2-artifact/upload/action.yml"


class R2UploadActionTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        action = yaml.safe_load(ACTION.read_text(encoding="utf-8"))
        cls.action_script = action["runs"]["steps"][0]["run"]

    def run_action(self, *, exit_code: int, marker: str = "", existing_output: str = "") -> subprocess.CompletedProcess[str]:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            fake_bin = root / "bin"
            fake_bin.mkdir()
            fake_python = fake_bin / "python3"
            fake_python.write_text(
                "#!/bin/sh\n"
                "if [ \"${MARKER:-}\" = infrastructure ]; then\n"
                "  printf '%s\\n' failure_kind=infrastructure >> \"$GITHUB_OUTPUT\"\n"
                "fi\n"
                "exit \"$EXIT_CODE\"\n",
                encoding="utf-8",
            )
            fake_python.chmod(fake_python.stat().st_mode | stat.S_IXUSR)
            output = root / "output"
            output.write_text(existing_output, encoding="utf-8")
            env = dict(
                os.environ,
                EXIT_CODE=str(exit_code),
                GITHUB_ACTION_PATH=str(root / "action"),
                GITHUB_OUTPUT=str(output),
                MARKER=marker,
                PATH=f"{fake_bin}:/usr/bin:/bin",
                RUNNER_OS="Linux",
            )
            return subprocess.run(
                ["bash", "-e", "-c", self.action_script],
                env=env,
                capture_output=True,
                text=True,
            )

    def test_infrastructure_failure_is_successful_for_workflow_fallback(self) -> None:
        result = self.run_action(exit_code=1, marker="infrastructure")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("GitHub artifact fallback", result.stdout)

    def test_non_infrastructure_failure_stays_fatal(self) -> None:
        result = self.run_action(exit_code=17)
        self.assertEqual(result.returncode, 17, result.stdout + result.stderr)

    def test_a_stale_infrastructure_marker_is_not_reused(self) -> None:
        result = self.run_action(exit_code=17, existing_output="failure_kind=infrastructure\n")
        self.assertEqual(result.returncode, 17, result.stdout + result.stderr)


if __name__ == "__main__":
    unittest.main()
