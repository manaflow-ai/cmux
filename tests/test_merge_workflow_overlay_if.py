#!/usr/bin/env python3
"""scripts/merge-workflow-overlay-if.py: a base change to the generated ci-infra-overlay `if` never conflicts."""
from __future__ import annotations

import importlib.util
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DRIVER = ROOT / "scripts" / "merge-workflow-overlay-if.py"
spec = importlib.util.spec_from_file_location("merge_workflow_overlay_if", DRIVER)
drv = importlib.util.module_from_spec(spec)
spec.loader.exec_module(drv)

WF = """on: pull_request
jobs:
  ci-infra-overlay:
    # Why: the overlay runs only when a dependent can.
    if: {overlay}
    uses: ./.github/workflows/ci-infra-overlay.yml
  a:
    needs: ci-infra-overlay
    if: {a}
    runs-on: ubuntu-latest
  b:
    runs-on: {runner}
"""


def wf(overlay="github.event_name == 'push'", a="github.event_name == 'push'", runner="ubuntu-latest") -> str:
    return WF.format(overlay=overlay, a=a, runner=runner)


class Driver(unittest.TestCase):
    def test_both_sides_rewrote_the_overlay_if_and_it_merges_clean(self) -> None:
        base = wf()
        ours = wf(overlay="${{ (x) || (y) }}", runner="ubuntu-24.04")
        theirs = wf(overlay="${{ (x) || (z) }}", a="z")
        result, status = drv.merge(base, ours, theirs)
        self.assertEqual(status, 0)
        self.assertEqual(result, wf(overlay="${{ (x) || (y) }}", a="z", runner="ubuntu-24.04"))

    def test_only_theirs_changed_it_takes_theirs(self) -> None:
        result, status = drv.merge(wf(), wf(runner="r2"), wf(overlay="z", a="z"))
        self.assertEqual((result, status), (wf(overlay="z", a="z", runner="r2"), 0))

    def test_only_ours_changed_it_keeps_ours(self) -> None:
        result, status = drv.merge(wf(), wf(overlay="y", a="y"), wf(runner="r2"))
        self.assertEqual((result, status), (wf(overlay="y", a="y", runner="r2"), 0))

    def test_a_real_conflict_elsewhere_stays_a_conflict(self) -> None:
        result, status = drv.merge(wf(), wf(overlay="y", runner="r1"), wf(overlay="z", runner="r2"))
        self.assertGreater(status, 0)
        self.assertIn("<<<<<<< ours", result)
        self.assertIn("    if: y\n", result)

    def test_a_workflow_with_no_overlay_job_merges_as_git_does(self) -> None:
        base = "on: push\njobs:\n  a:\n    runs-on: x\n  b:\n    runs-on: y\n"
        ours = base.replace("runs-on: x", "runs-on: x2")
        theirs = base.replace("runs-on: y", "runs-on: y2")
        self.assertEqual(drv.merge(base, ours, theirs), (base.replace("x", "x2").replace("y", "y2"), 0))
        self.assertGreater(drv.merge(base, ours, base.replace("runs-on: x", "runs-on: x3"))[1], 0)

    def test_git_runs_it_for_workflows_through_gitattributes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            env = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1",
                   "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t",
                   "GIT_COMMITTER_EMAIL": "t@t"}

            def git(*args: str) -> subprocess.CompletedProcess:
                return subprocess.run(["git", "-C", tmp, *args], env=env, capture_output=True, text=True, check=False)

            git("init", "-q", "-b", "main")
            git("config", "merge.cmux-overlay-if-v1.driver", f"{sys.executable} {DRIVER} %O %A %B %P %L")
            Path(tmp, ".gitattributes").write_text(".github/workflows/*.yml merge=cmux-overlay-if-v1\n")
            path = Path(tmp, ".github/workflows/w.yml")
            path.parent.mkdir(parents=True)
            path.write_text(wf())
            git("add", "-A"), git("commit", "-qm", "base")
            git("checkout", "-qb", "pr")
            path.write_text(wf(overlay="${{ (x) || (y) }}", runner="ubuntu-24.04"))
            git("commit", "-qam", "pr")
            git("checkout", "-q", "main")
            path.write_text(wf(overlay="${{ (x) || (z) }}", a="z"))
            git("commit", "-qam", "base moved")
            git("checkout", "-q", "pr")
            merged = git("merge", "--no-edit", "main")
            self.assertEqual(merged.returncode, 0, merged.stdout + merged.stderr)
            self.assertEqual(path.read_text(), wf(overlay="${{ (x) || (y) }}", a="z", runner="ubuntu-24.04"))
            git("reset", "-q", "--hard", "HEAD~1")
            git("config", "--unset", "merge.cmux-overlay-if-v1.driver")
            self.assertNotEqual(git("merge", "--no-edit", "main").returncode, 0, "without the driver git conflicts")


if __name__ == "__main__":
    unittest.main()
