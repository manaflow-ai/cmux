#!/usr/bin/env python3
"""nightly-next-one's "Refuse a corrupt runner workspace" step, run against real git workspaces.

A runner job-started hook can leave a reused workspace with HEAD's objects but no .git/index and no working files,
leaving the rebuild to the checkout. The step ran before the checkout and refused that workspace for "no
.git/index", so two signer runs in a row (2026-12-11) never reached signing. The step now writes HEAD's tree back
from local objects; a workspace whose objects are gone is still refused.

Run: python3 tests/test_nightly_corrupt_workspace_check.py (about 1 s, no network).
"""
from __future__ import annotations

import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from nightly_workflow_text import nightly_text  # noqa: E402

import yaml  # noqa: E402

STEP = "Refuse a corrupt runner workspace"


def step_run() -> str:
    jobs = yaml.safe_load(nightly_text())["jobs"]
    return next(s for s in jobs["nightly-next-one"]["steps"] if isinstance(s, dict) and s.get("name") == STEP)["run"]


def git(ws: Path, *args: str) -> None:
    subprocess.run(["git", "-C", str(ws), *args], check=True, capture_output=True,
                   env={**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t",
                        "GIT_COMMITTER_EMAIL": "t@t", "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"})


class CorruptWorkspaceCheck(unittest.TestCase):
    def setUp(self) -> None:
        self.ws = Path(tempfile.mkdtemp())
        git(self.ws, "init", "-q")
        (self.ws / "scripts/ci").mkdir(parents=True)
        (self.ws / "scripts/ci/tool.sh").write_text("echo ok\n")
        (self.ws / "README").write_text("x\n")
        git(self.ws, "add", "-A")
        git(self.ws, "commit", "-q", "-m", "c")

    def tearDown(self) -> None:
        shutil.rmtree(self.ws, ignore_errors=True)

    def run_step(self) -> subprocess.CompletedProcess:
        return subprocess.run(["bash", "-e", "-o", "pipefail", "-c", step_run()], capture_output=True, text=True,
                              env={**os.environ, "GITHUB_WORKSPACE": str(self.ws), "RUNNER_NAME": "signer-1"})

    def hook_reset(self) -> None:
        """What a job-started hook reset leaves: .git with HEAD and objects, no index, no working files."""
        for child in self.ws.iterdir():
            if child.name != ".git":
                shutil.rmtree(child) if child.is_dir() else child.unlink()
        (self.ws / ".git/index").unlink()

    def test_a_whole_workspace_passes(self) -> None:
        done = self.run_step()
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn("runner workspace: whole", done.stdout)

    def test_the_hook_reset_is_written_back_and_passes(self) -> None:
        self.hook_reset()
        done = self.run_step()
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertTrue((self.ws / ".git/index").is_file())
        self.assertTrue((self.ws / "scripts/ci/tool.sh").is_file())

    def test_a_missing_tree_is_still_refused(self) -> None:
        # The commit is still there and its tree is gone: what a half-fetched or pruned .git leaves.
        tree = subprocess.run(["git", "-C", str(self.ws), "rev-parse", "HEAD^{tree}"], check=True, capture_output=True,
                              text=True).stdout.strip()
        self.hook_reset()
        (self.ws / ".git/objects" / tree[:2] / tree[2:]).unlink()
        done = self.run_step()
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertIn("runner workspace corrupt", done.stdout)

    def test_an_empty_workspace_is_left_to_the_checkout(self) -> None:
        shutil.rmtree(self.ws / ".git")
        done = self.run_step()
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn("no checkout yet", done.stdout)


if __name__ == "__main__":
    unittest.main()
