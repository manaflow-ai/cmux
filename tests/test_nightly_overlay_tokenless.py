"""Detectors for NIGHTLY's checked-in cmux-infra scripts overlay.

The ``&ci-infra-scripts`` step is aliased into every nightly job. The scripts
and their cmux-infra pin are already synchronized into this repository, so the
step must reuse that local copy and never send a job token or download a second
copy of the tree.
"""
from __future__ import annotations

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WF = ROOT / ".github/workflows/nightly.yml"
SHA = "a" * 40


def overlay_step() -> dict:
    doc = yaml.load(WF.read_text(encoding="utf-8"), Loader=yaml.BaseLoader)
    for job in doc["jobs"].values():
        for step in job.get("steps") or []:
            if "cmux-infra's CI scripts" in step.get("name", "") and "run" in step:
                return step
    raise AssertionError("the &ci-infra-scripts step is gone")


class OverlayTokenless(unittest.TestCase):
    def test_no_nightly_step_reads_the_infra_token(self) -> None:
        self.assertNotIn("CI_INFRA_READ_TOKEN", WF.read_text(encoding="utf-8"))

    def test_overlay_step_uses_the_checked_in_copy_without_network_access(self) -> None:
        step = overlay_step()
        self.assertNotIn("secrets.", str(step.get("env", {})))
        run = step["run"]
        self.assertIn('src="$GITHUB_WORKSPACE/scripts/ci"', run)
        self.assertIn('pin="$GITHUB_WORKSPACE/.github/ci-infra.pin"', run)
        self.assertIn("CI_INFRA_SHA=$sha", run)
        for forbidden in ("git fetch", "git init", "remote add", "curl", "codeload.github.com", "CI_INFRA_READ_TOKEN"):
            self.assertNotIn(forbidden, run)

    def test_the_step_lays_the_checked_in_tree_over_each_checkout(self) -> None:
        with tempfile.TemporaryDirectory() as tmp_name:
            tmp = Path(tmp_name)
            ws = tmp / "ws"
            source = ws / "scripts/ci"
            source.mkdir(parents=True)
            (source / "tool.py").write_text("print('infra')\n")
            (ws / ".github").mkdir()
            (ws / ".github/ci-infra.pin").write_text(SHA + "\n")
            nested = ws / "checkout" / "scripts/ci"
            nested.mkdir(parents=True)
            (nested / "tool.py").write_text("print('stale copy')\n")
            runtime = tmp / "runtime"
            runtime.mkdir()
            env_file, summary = tmp / "env", tmp / "summary"
            env = {
                **os.environ,
                "GITHUB_WORKSPACE": str(ws),
                "RUNNER_TEMP": str(runtime),
                "GITHUB_ENV": str(env_file),
                "GITHUB_STEP_SUMMARY": str(summary),
            }
            result = subprocess.run(
                ["bash", "-c", overlay_step()["run"]],
                cwd=ws,
                env=env,
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertEqual((nested / "tool.py").read_text(), "print('infra')\n")
            self.assertIn("CI_INFRA_SHA=" + SHA, env_file.read_text())
            self.assertIn(SHA[:12], summary.read_text())
            self.assertIn("laid over 1 checkout(s)", result.stdout)


if __name__ == "__main__":
    unittest.main()
