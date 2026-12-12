#!/usr/bin/env python3
"""scripts/ci/workflow_growth_warn.py names the pull request that grows a workflow past 5,000 bytes.

It warns, never fails, and it is wired into ci-guards.yml next to the size guard it warns ahead of.
"""
from __future__ import annotations

import os
import pathlib
import subprocess
import sys
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "ci" / "workflow_growth_warn.py"


def git(cwd: pathlib.Path, *args: str) -> str:
    env = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
    return subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false", *args],
                          cwd=cwd, env=env, check=True, capture_output=True, text=True).stdout.strip()


class WorkflowGrowthWarn(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        if not SCRIPT.is_file():
            self.skipTest("workflow_growth_warn.py is supplied by the ci-stable overlay")
        self.root = pathlib.Path(self.tmp.name)
        (self.root / ".github" / "workflows").mkdir(parents=True)
        self.flow = self.root / ".github" / "workflows" / "nightly.yml"
        self.flow.write_text("name: n\n" + "#" * 1000 + "\n")
        (self.root / ".github" / "workflows" / "other.yml").write_text("name: o\n")
        git(self.root, "init", "-q")
        git(self.root, "add", "-A")
        git(self.root, "commit", "-qm", "base")
        self.base = git(self.root, "rev-parse", "HEAD")

    def run_it(self, *extra: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run([sys.executable, str(SCRIPT), *extra, "--root", str(self.root)],
                              capture_output=True, text=True)

    def test_growth_past_the_threshold_warns_naming_the_pr(self) -> None:
        self.flow.write_text(self.flow.read_text() + "x" * 6000)
        done = self.run_it(self.base, "--pr", "80514")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("::warning file=.github/workflows/nightly.yml", done.stdout)
        self.assertIn("in #80514", done.stdout)
        self.assertIn("6,000 bytes", done.stdout)
        self.assertNotIn("other.yml", done.stdout)

    def test_growth_under_the_threshold_and_shrinking_stay_quiet(self) -> None:
        self.flow.write_text(self.flow.read_text() + "x" * 4000)
        self.assertNotIn("::warning", self.run_it(self.base, "--pr", "1").stdout)
        self.flow.write_text("name: n\n")
        self.assertNotIn("::warning", self.run_it(self.base, "--pr", "1").stdout)

    def test_with_no_pr_number_it_names_the_head_commit(self) -> None:
        self.flow.write_text(self.flow.read_text() + "x" * 6000)
        git(self.root, "commit", "-qam", "grow")
        head = git(self.root, "rev-parse", "--short=12", "HEAD")
        self.assertIn(f"in head {head}", self.run_it(self.base).stdout)

    def test_the_land_gate_shape_step_runs_it_advisory_on_the_merge_base(self) -> None:
        steps = (ROOT / "ci" / "steps.toml").read_text(encoding="utf-8")
        start = steps.index("[step.ci-workflow-shape-guards]")
        body = steps[start:steps.index("\n[step.", start + 1)]
        self.assertIn("scripts/ci/workflow_growth_warn.py", body)
        self.assertIn('python3 scripts/ci/workflow_growth_warn.py "$(git rev-parse HEAD^1)"', body)
        self.assertIn("|| true", body.split("workflow_growth_warn.py \"$(git rev-parse HEAD^1)\"")[1].splitlines()[0])

    def test_a_new_workflow_counts_from_zero(self) -> None:
        (self.root / ".github" / "workflows" / "big.yml").write_text("x" * 7000)
        self.assertIn("big.yml grew 7,000 bytes", self.run_it(self.base).stdout)

    def test_no_base_or_an_unreadable_base_is_not_an_error(self) -> None:
        self.flow.write_text(self.flow.read_text() + "x" * 6000)
        for args in ((), ("0" * 40,)):
            done = self.run_it(*args)
            self.assertEqual(done.returncode, 0, done.stderr)
            self.assertNotIn("::warning", done.stdout)

    def test_ci_guards_runs_it_with_the_pr_number_beside_the_size_guard(self) -> None:
        guards = (ROOT / ".github" / "workflows" / "ci-guards.yml").read_text(encoding="utf-8")
        size = guards.index("run: python3 tests/test_ci_workflow_file_size.py")
        warn = guards.index("scripts/ci/workflow_growth_warn.py")
        nearby = guards[size:warn + 400]
        self.assertLess(abs(warn - size), 2500)
        self.assertIn('PR_NUMBER="$(python3', nearby)
        self.assertIn("GITHUB_EVENT_PATH", nearby)


if __name__ == "__main__":
    unittest.main()
