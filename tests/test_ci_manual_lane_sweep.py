#!/usr/bin/env python3
"""The post-merge sweep runs every test whose registry lane is `manual`, and only those.

A `manual` entry means "no workflow step runs this file". Nothing ran them, so one could go red and stay red unseen:
tests/test_ci_fork_runner_routing.py was parked `manual` while red (feat-cmux-next b8a52340) and no job ever ran it
again. `run_python_test_lane.py --manual-sweep` selects the manual lane, which `--lane manual` still refuses, and the
post-merge batch's tooling-tests suite runs it once a batch window at the merged tip (job manual-lane in
.github/workflows/cmux-next-tooling-tests-batch.yml). A pull request never runs it, so it never blocks one.
"""
from __future__ import annotations

import subprocess
import sys
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
RUNNER = ROOT / "scripts" / "ci" / "run_python_test_lane.py"
BATCH = ROOT / ".github" / "workflows" / "cmux-next-tooling-tests-batch.yml"
GUARDS = ROOT / ".github" / "workflows" / "cmux-next-guards.yml"
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
from test_execution_registry import load_tree  # noqa: E402

PARKED_RED = "tests/test_ci_fork_runner_routing.py"


def listed(*args: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run([sys.executable, str(RUNNER), *args, "--list"], cwd=ROOT, text=True,
                          capture_output=True, timeout=120)


class ManualLaneSweep(unittest.TestCase):
    def setUp(self) -> None:
        entries = load_tree(ROOT)
        self.manual = sorted(str(e["path"]) for e in entries if e.get("lane") == "manual")
        self.guard = sorted(str(e["path"]) for e in entries if e.get("lane") == "linux-guard")
        self.assertIn(PARKED_RED, self.manual)
        self.assertTrue(self.guard)

    def test_the_sweep_selects_every_manual_test_and_no_other(self) -> None:
        run = listed("--manual-sweep")
        got = run.stdout.split()
        self.assertIn(PARKED_RED, got, run.stderr)
        self.assertNotIn(self.guard[0], got)
        self.assertEqual(sorted(got), self.manual, run.stderr)
        self.assertEqual(run.returncode, 0, run.stderr)

    def test_a_lane_run_still_refuses_the_manual_lane(self) -> None:
        run = listed("--lane", "manual")
        self.assertNotEqual(run.returncode, 0)
        self.assertIn("inventory", run.stderr)

    def test_the_post_merge_batch_runs_the_sweep_and_no_pull_request_does(self) -> None:
        job = yaml.safe_load(BATCH.read_text())["jobs"].get("manual-lane")
        self.assertIsNotNone(job, "cmux-next-tooling-tests-batch.yml has no manual-lane job")
        runs = "\n".join(str(step.get("run", "")) for step in job["steps"])
        self.assertIn("scripts/ci/run_python_test_lane.py --manual-sweep", runs)
        self.assertIn("inputs.only == 'manual-lane'", str(job["if"]))
        self.assertNotIn("--manual-sweep", GUARDS.read_text())


if __name__ == "__main__":
    unittest.main()
