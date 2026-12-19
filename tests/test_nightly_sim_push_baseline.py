#!/usr/bin/env python3
"""nightly-sim's base-diff gates judge a feat-cmux-next push against the commit before it, as they judge a pull request.

#75719 gave nightly-sim.yml a push trigger on feat-cmux-next. Its step-graph and RC dry run steps passed
--baseline-rev HEAD^1 only on pull_request, so every push run judged nightly.yml's whole history: four resume-unsafe
joins that predate it failed each push from 2026-12-13T17:40Z (run 49161298648). A push to the base is the merged
pull request; it fails on what that push adds, as the pull request did. A manual dispatch stays a full audit.

Runs each step's own bash with a python3 stub that records its argv, in a two-commit git repo.
"""

from __future__ import annotations

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/nightly-sim.yml"
GATES = ("scripts/nightly-sim/stepgraph.py", "scripts/nightly-sim/rc_dry.py")


def step_running(script: str) -> dict:
    steps = yaml.safe_load(WORKFLOW.read_text())["jobs"]["simulate"]["steps"]
    hits = [s for s in steps if script in str(s.get("run") or "")]
    if len(hits) != 1:
        raise AssertionError(f"expected one nightly-sim step running {script}, found {len(hits)}")
    return hits[0]


def argv_of(script: str, event: str) -> str:
    step = step_running(script)
    with tempfile.TemporaryDirectory() as tmp:
        work, stub, temp = Path(tmp) / "repo", Path(tmp) / "bin", Path(tmp) / "runner-temp"
        for d in (work, stub, temp):
            d.mkdir()
        git = ["git", "-C", str(work), "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]
        subprocess.run(git[:3] + ["init", "-q"], check=True)
        for n in (1, 2):
            subprocess.run(git + ["commit", "-q", "--allow-empty", "-m", str(n)], check=True)
        record = Path(tmp) / "argv"
        (stub / "python3").write_text(f'#!/bin/sh\nprintf "%s\\n" "$*" >> "{record}"\n')
        (stub / "curl").write_text('#!/bin/sh\nwhile [ $# -gt 0 ]; do [ "$1" = -o ] && : > "$2"; shift; done\n')
        for f in stub.iterdir():
            f.chmod(0o755)
        env = {**os.environ, "PATH": f"{stub}:{os.environ['PATH']}", "RUNNER_TEMP": str(temp),
               **{k: str(v).replace("${{ github.event_name }}", event) for k, v in (step.get("env") or {}).items()}}
        subprocess.run(["bash", "-e", "-c", step["run"]], cwd=work, env=env, check=True)
        return record.read_text()


class PushRunJudgesOnlyWhatThePushAdds(unittest.TestCase):
    def test_push_and_pull_request_compare_with_the_commit_before(self) -> None:
        for script in GATES:
            for event in ("pull_request", "push"):
                with self.subTest(script=script, event=event):
                    self.assertIn("--baseline-rev HEAD^1", argv_of(script, event))

    def test_a_manual_dispatch_is_a_full_audit(self) -> None:
        for script in GATES:
            with self.subTest(script=script):
                self.assertNotIn("--baseline-rev", argv_of(script, "workflow_dispatch"))




class TestNightlySimWorkflowFastPath(unittest.TestCase):
    def _run_scope(self, event: str, changed_files: list[str]) -> str:
        steps = yaml.safe_load(WORKFLOW.read_text())["jobs"]["simulate"]["steps"]
        scope_steps = [s for s in steps if s.get("id") == "scope"]
        self.assertEqual(len(scope_steps), 1)
        step = scope_steps[0]
        with tempfile.TemporaryDirectory() as tmp:
            work, out = Path(tmp) / "repo", Path(tmp) / "github_output"
            work.mkdir()
            out.write_text("", encoding="utf-8")
            git = ["git", "-C", str(work), "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]
            subprocess.run(git[:3] + ["init", "-q"], check=True)
            subprocess.run(git + ["commit", "-q", "--allow-empty", "-m", "base"], check=True)
            for rel in changed_files:
                fp = work / rel
                fp.parent.mkdir(parents=True, exist_ok=True)
                fp.write_text("# changed\n", encoding="utf-8")
            subprocess.run(git + ["add", "."], check=True)
            subprocess.run(git + ["commit", "-q", "-m", "head"], check=True)
            env = {
                **os.environ,
                "GITHUB_OUTPUT": str(out),
                **{k: str(v).replace("${{ github.event_name }}", event) for k, v in (step.get("env") or {}).items()},
            }
            subprocess.run(["bash", "-e", "-c", step["run"]], cwd=work, env=env, check=True)
            return out.read_text(encoding="utf-8")

    def test_non_nightly_workflow_pr_skips_nightly_scenarios(self) -> None:
        out = self._run_scope("pull_request", [".github/workflows/ci.yml", "tests/test_ci_changes_runner.py"])
        self.assertIn("run_nightly=false", out)

    def test_nightly_workflow_or_scripts_ci_pr_runs_full_nightly_sim(self) -> None:
        for paths in (
            [".github/workflows/nightly.yml"],
            ["scripts/ci/pr_router.json"],
            ["tests/test_nightly_timing.py"],
            [".github/workflows/ci.yml", ".github/actions/ci-infra-lay/action.yml"],
        ):
            with self.subTest(paths=paths):
                out = self._run_scope("pull_request", paths)
                self.assertIn("run_nightly=true", out)

    def test_push_and_dispatch_always_run_full_nightly_sim(self) -> None:
        for event in ("push", "workflow_dispatch"):
            with self.subTest(event=event):
                out = self._run_scope(event, [".github/workflows/ci.yml"])
                self.assertIn("run_nightly=true", out)

    def test_workflow_gate_and_routing_replay_always_run(self) -> None:
        steps = yaml.safe_load(WORKFLOW.read_text())["jobs"]["simulate"]["steps"]
        for needle in ("workflow_gate.py", "routing_sim.py compare"):
            hits = [s for s in steps if needle in str(s.get("run") or "")]
            self.assertEqual(len(hits), 1, needle)
            self.assertNotIn("if", hits[0], f"{needle} must always run")


if __name__ == "__main__":
    unittest.main()
