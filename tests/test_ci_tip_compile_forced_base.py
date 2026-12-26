#!/usr/bin/env python3
"""cmux-next-tip-test-compile.yml plan step: a dispatch's `base` input is kept.

A dispatch with `-f base=SHA` asks for the compile range SHA..HEAD. The plan step
used to check that base with a GitHub compare call; when the job's token budget
was spent the call failed, the base fell back to HEAD^1, the one-commit range
reached no test target, and the run reported "nothing to compile" (a skipped,
green-looking run that judged nothing). The step runs here, out of the workflow
file, with a `gh` that always fails.
"""

from __future__ import annotations

import multiprocessing
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github" / "workflows" / "cmux-next-tip-test-compile.yml"


def plan_script() -> str:
    """The `run: |` body of the step with `id: plan`, dedented."""
    lines = WORKFLOW.read_text().splitlines()
    start = next(i for i, line in enumerate(lines) if line.strip() == "id: plan")
    run = next(i for i in range(start, len(lines)) if lines[i].strip() == "run: |")
    indent = None
    body: list[str] = []
    for line in lines[run + 1:]:
        if line.strip() == "":
            body.append("")
            continue
        width = len(line) - len(line.lstrip())
        if indent is None:
            indent = width
        if width < indent:
            break
        body.append(line[indent:])
    return "\n".join(body) + "\n"


def git(cwd: Path, *args: str) -> str:
    return subprocess.run(["git", *args], cwd=cwd, check=True, capture_output=True, text=True).stdout.strip()


_FORK_CLASSES = {}
_FORK_METHODS = []
_FORK_RESULTS = {}
_FORK_STARTED = False


def _usable_cpus():
    try:
        return max(1, len(os.sched_getaffinity(0)))
    except (AttributeError, OSError):
        return max(1, os.cpu_count() or 1)


def _fork_case(cls_name):
    def decorator(fn):
        _FORK_METHODS.append((cls_name, fn.__name__))

        def wrapper(self):
            if not getattr(self, "_running_in_pool", False):
                key = (cls_name, fn.__name__)
                if key in _FORK_RESULTS:
                    outcome = _FORK_RESULTS[key]
                    if outcome is None:
                        return
                    kind, detail = outcome
                    if kind == "skip":
                        self.skipTest(detail)
                    self.fail(detail)
            return fn(self)

        wrapper.__name__ = fn.__name__
        wrapper.__qualname__ = fn.__qualname__
        wrapper.__doc__ = fn.__doc__
        return wrapper

    return decorator


def _run_fork_case(item):
    cls_name, method_name = item
    cls = _FORK_CLASSES[cls_name]
    inst = cls(methodName=method_name)
    inst._running_in_pool = True
    res = unittest.TestResult()
    inst.run(res)
    if res.skipped:
        return item, ("skip", res.skipped[0][1])
    problems = [f"{test}\n{tb}" for test, tb in (*res.failures, *res.errors)]
    if problems:
        return item, ("fail", "\n".join(problems))
    return item, None


def _ensure_fork_pool():
    global _FORK_STARTED
    if _FORK_STARTED or not _FORK_METHODS or sys.platform == "win32" or threading.active_count() != 1:
        return
    workers = min(len(_FORK_METHODS), _usable_cpus())
    if workers <= 1:
        return
    _FORK_STARTED = True
    try:
        ctx = multiprocessing.get_context("fork")
        pool = ctx.Pool(processes=workers)
        try:
            results = pool.map(_run_fork_case, _FORK_METHODS)
        except BaseException:
            pool.terminate()
            pool.join()
            raise
        else:
            pool.close()
            pool.join()
    except (OSError, ValueError):
        return
    for key, outcome in results:
        _FORK_RESULTS[key] = outcome


class ForcedBaseTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls._plan_script = plan_script()
        cls._template_tmp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(cls._template_tmp.cleanup)
        troot = Path(cls._template_tmp.name)
        repo = troot / "repo"
        repo.mkdir()
        git(repo, "init", "-q")
        hooks = repo / ".git" / "hooks"
        if hooks.is_dir():
            shutil.rmtree(hooks)
        git(repo, "config", "user.email", "t@example.com")
        git(repo, "config", "user.name", "t")
        git(repo, "config", "uploadpack.allowAnySHA1InWant", "true")
        (repo / "scripts" / "ci").mkdir(parents=True)
        # The planner: one test target per changed file under Packages/.
        (repo / "scripts" / "ci" / "compile_test_plan.py").write_text(
            "import sys\n"
            "p = sys.argv[sys.argv.index('--changed-files') + 1]\n"
            "for f in open(p).read().split():\n"
            "    if f.startswith('Packages/'):\n"
            "        print(f)\n"
        )
        (repo / "README").write_text("0\n")
        git(repo, "add", "-A")
        git(repo, "commit", "-qm", "root")
        cls._base = git(repo, "rev-parse", "HEAD")
        (repo / "Packages").mkdir()
        (repo / "Packages" / "Thing.swift").write_text("let x = 1\n")
        git(repo, "add", "-A")
        git(repo, "commit", "-qm", "swift change")
        (repo / "README").write_text("1\n")
        git(repo, "commit", "-qam", "docs change")
        cls._head = git(repo, "rev-parse", "HEAD")
        cls._template_repo = repo
        # GitHub refuses every call, as when the job's token budget is at 0.
        cls._bin_dir = troot / "bin"
        cls._bin_dir.mkdir()
        (cls._bin_dir / "gh").write_text("#!/bin/sh\necho 'gh: API rate limit exceeded' >&2\nexit 1\n")
        (cls._bin_dir / "gh").chmod(0o755)
        if cls is ForcedBaseTest:
            _ensure_fork_pool()

    def run_plan(self, *, forced_base: str) -> tuple[subprocess.CompletedProcess[str], dict[str, str], Path]:
        tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, tmp, True)
        repo = tmp / "repo"
        shutil.copytree(self._template_repo, repo)
        git(repo, "remote", "add", "origin", str(repo))
        base = self._base
        head = self._head
        out = tmp / "output"
        out.touch()
        env = {
            **os.environ,
            "HOME": str(tmp),
            "GIT_CONFIG_GLOBAL": str(tmp / ".gitconfig"),
            "PATH": f"{self._bin_dir}:{os.environ['PATH']}",
            "GH_TOKEN": "x",
            "GITHUB_REPOSITORY": "o/r",
            "GITHUB_OUTPUT": str(out),
            "GITHUB_STEP_SUMMARY": str(tmp / "summary"),
            "RUNNER_TEMP": str(tmp),
            "BEFORE": "",
            "FORCED_BASE": forced_base.replace("BASE", base),
            "BATCH_SHA": "",
            "HEAD_SHA": head,
        }
        proc = subprocess.run(["bash", "-c", self._plan_script], cwd=repo, env=env,
                              capture_output=True, text=True, timeout=60)
        outputs = dict(line.split("=", 1) for line in out.read_text().splitlines() if "=" in line)
        outputs["_base"] = base
        return proc, outputs, tmp

    @_fork_case("ForcedBaseTest")
    def test_a_forced_base_is_kept_when_github_refuses_the_compare(self) -> None:
        proc, outputs, _ = self.run_plan(forced_base="BASE")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(outputs.get("base"), outputs["_base"])
        self.assertEqual(outputs.get("needed"), "true")

    @_fork_case("ForcedBaseTest")
    def test_a_forced_all_plans_every_tracked_path(self) -> None:
        proc, outputs, _ = self.run_plan(forced_base="--all")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(outputs.get("base"), "--all")
        self.assertEqual(outputs.get("needed"), "true")


_FORK_CLASSES["ForcedBaseTest"] = ForcedBaseTest


if __name__ == "__main__":
    unittest.main()
