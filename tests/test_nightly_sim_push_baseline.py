#!/usr/bin/env python3
"""nightly-sim's base-diff gates judge a feat-cmux-next push against the commit before it, as they judge a pull request.

#75719 gave nightly-sim.yml a push trigger on feat-cmux-next. Its step-graph and RC dry run steps passed
--baseline-rev HEAD^1 only on pull_request, so every push run judged nightly.yml's whole history: four resume-unsafe
joins that predate it failed each push from 2026-12-13T17:40Z (run 49161298648). A push to the base is the merged
pull request; it fails on what that push adds, as the pull request did. A manual dispatch stays a full audit.

Runs each step's own bash with a python3 stub that records its argv, in a two-commit git repo.
"""

from __future__ import annotations

import atexit
import concurrent.futures
import functools
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

import yaml

_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)
ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/nightly-sim.yml"
GATES = ("scripts/nightly-sim/stepgraph.py", "scripts/nightly-sim/rc_dry.py")


@functools.lru_cache(maxsize=1)
def _workflow_steps() -> tuple[dict, ...]:
    return tuple(yaml.load(WORKFLOW.read_text(encoding="utf-8"), Loader=_YAML_SAFE_LOADER)["jobs"]["simulate"]["steps"])


def step_running(script: str) -> dict:
    steps = _workflow_steps()
    hits = [s for s in steps if script in str(s.get("run") or "")]
    if len(hits) != 1:
        raise AssertionError(f"expected one nightly-sim step running {script}, found {len(hits)}")
    return hits[0]


@functools.lru_cache(maxsize=1)
def _base_git_repos() -> tuple[Path, Path, Path]:
    td = tempfile.TemporaryDirectory(prefix="nightly-sim-git-tmpl-")
    atexit.register(td.cleanup)
    root = Path(td.name)
    one = root / "one"
    one.mkdir()
    git_one = ["git", "-C", str(one), "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]
    subprocess.run(git_one[:3] + ["init", "-q"], check=True, timeout=60)
    subprocess.run(git_one + ["commit", "-q", "--allow-empty", "-m", "base"], check=True, timeout=60)
    two = root / "two"
    shutil.copytree(one, two)
    git_two = ["git", "-C", str(two), "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]
    subprocess.run(git_two + ["commit", "-q", "--allow-empty", "-m", "2"], check=True, timeout=60)
    stub = root / "bin"
    stub.mkdir()
    (stub / "python3").write_text('#!/bin/sh\nprintf "%s\n" "$*" >> "$RECORD"\n')
    (stub / "curl").write_text('#!/bin/sh\nwhile [ $# -gt 0 ]; do [ "$1" = -o ] && : > "$2"; shift; done\n')
    for f in stub.iterdir():
        f.chmod(0o755)
    return one, two, stub


def argv_of(script: str, event: str) -> str:
    step = step_running(script)
    _, two_commit_repo, stub = _base_git_repos()
    with tempfile.TemporaryDirectory() as tmp:
        work, temp = Path(tmp) / "repo", Path(tmp) / "runner-temp"
        shutil.copytree(two_commit_repo, work)
        temp.mkdir()
        record = Path(tmp) / "argv"
        env = {**os.environ, "PATH": f"{stub}:{os.environ['PATH']}", "RUNNER_TEMP": str(temp),
               "RECORD": str(record),
               **{k: str(v).replace("${{ github.event_name }}", event) for k, v in (step.get("env") or {}).items()}}
        subprocess.run(["bash", "-e", "-c", step["run"]], cwd=work, env=env, check=True)
        return record.read_text()


class PushRunJudgesOnlyWhatThePushAdds(unittest.TestCase):
    def test_push_and_pull_request_compare_with_the_commit_before(self) -> None:
        _workflow_steps()
        _base_git_repos()
        cases = [(script, event) for script in GATES for event in ("pull_request", "push")]
        with concurrent.futures.ThreadPoolExecutor(max_workers=len(cases)) as pool:
            outputs = list(pool.map(lambda item: argv_of(item[0], item[1]), cases))
        for (script, event), out in zip(cases, outputs):
            with self.subTest(script=script, event=event):
                self.assertIn("--baseline-rev HEAD^1", out)

    def test_a_manual_dispatch_is_a_full_audit(self) -> None:
        _workflow_steps()
        _base_git_repos()
        with concurrent.futures.ThreadPoolExecutor(max_workers=len(GATES)) as pool:
            outputs = list(pool.map(lambda script: argv_of(script, "workflow_dispatch"), GATES))
        for script, out in zip(GATES, outputs):
            with self.subTest(script=script):
                self.assertNotIn("--baseline-rev", out)




class TestNightlySimWorkflowFastPath(unittest.TestCase):
    def _run_scope(self, event: str, changed_files: list[str]) -> str:
        steps = _workflow_steps()
        scope_steps = [s for s in steps if s.get("id") == "scope"]
        self.assertEqual(len(scope_steps), 1)
        step = scope_steps[0]
        one_commit_repo, _, _ = _base_git_repos()
        with tempfile.TemporaryDirectory() as tmp:
            work, out = Path(tmp) / "repo", Path(tmp) / "github_output"
            shutil.copytree(one_commit_repo, work)
            out.write_text("", encoding="utf-8")
            git = ["git", "-C", str(work), "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]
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
        _workflow_steps()
        _base_git_repos()
        cases = (
            [".github/workflows/nightly.yml"],
            ["scripts/ci/pr_router.json"],
            ["tests/test_nightly_timing.py"],
            [".github/workflows/ci.yml", ".github/actions/ci-infra-lay/action.yml"],
        )
        with concurrent.futures.ThreadPoolExecutor(max_workers=len(cases)) as pool:
            outputs = list(pool.map(lambda paths: self._run_scope("pull_request", paths), cases))
        for paths, out in zip(cases, outputs):
            with self.subTest(paths=paths):
                self.assertIn("run_nightly=true", out)

    def test_push_and_dispatch_always_run_full_nightly_sim(self) -> None:
        _workflow_steps()
        _base_git_repos()
        events = ("push", "workflow_dispatch")
        with concurrent.futures.ThreadPoolExecutor(max_workers=len(events)) as pool:
            outputs = list(pool.map(lambda event: self._run_scope(event, [".github/workflows/ci.yml"]), events))
        for event, out in zip(events, outputs):
            with self.subTest(event=event):
                self.assertIn("run_nightly=true", out)

    def test_workflow_gate_and_routing_replay_always_run(self) -> None:
        steps = _workflow_steps()
        for needle in ("workflow_gate.py", "routing_sim.py compare"):
            hits = [s for s in steps if needle in str(s.get("run") or "")]
            self.assertEqual(len(hits), 1, needle)
            self.assertNotIn("if", hits[0], f"{needle} must always run")


if __name__ == "__main__":
    unittest.main()
