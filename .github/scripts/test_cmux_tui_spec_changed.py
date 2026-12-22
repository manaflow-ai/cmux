#!/usr/bin/env python3
"""Behavior tests for cmux-tui-spec-changed.py, the router of cmux-tui-spec.yml's pull requests.

On 2026-11-04 #35133 and #35149 merged into feat-cmux-next with `clippy (changed cmux-tui
packages)` red: the branch required no check. It requires that check now, and a required check
must report on every pull request, so the workflow runs on each one and this script says whether
the change touches one of the workflow's own `push` paths (the jobs run) or none (they are
skipped, which GitHub counts as passing). These tests run it on a scratch repository.
"""

from __future__ import annotations

import functools
import multiprocessing
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import unittest


SCRIPT = Path(__file__).with_name("cmux-tui-spec-changed.py")
WORKFLOW = """name: test
on:
  push:
    branches:
      - feat-cmux-next
    paths:
      - "cmux-tui/**"
      # a comment between globs
      - ".github/workflows/cmux-tui-spec.yml"
      - "skills/cmux-browser/**"
      - "docs/remote-agents-and-cloud.md"
      - "skills/*/SKILL.md"
  pull_request:
  workflow_dispatch:
jobs: {}
"""


def git(cwd: Path, *args: str) -> str:
    result = subprocess.run(
        ["git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false", *args],
        cwd=cwd, capture_output=True, text=True, check=True, timeout=60)
    return result.stdout.strip()


def _usable_cpus() -> int:
    try:
        return len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        return os.cpu_count() or 1


_FORK_RESULTS: dict[tuple[str, str], tuple[str, str] | None] = {}
_FORK_CLASSES: dict[str, type[unittest.TestCase]] = {}


def _fork_case(fn):
    @functools.wraps(fn)
    def wrapper(self):
        if getattr(self, "_running_in_pool", False):
            return fn(self)
        key = (type(self).__name__, fn.__name__)
        if key not in _FORK_RESULTS:
            return fn(self)
        outcome = _FORK_RESULTS[key]
        if outcome is not None:
            kind, detail = outcome
            if kind == "skip":
                self.skipTest(detail)
            self.fail(detail)

    wrapper._is_fork_case = True
    return wrapper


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


def _run_cases_in_fork_pool(*classes: type[unittest.TestCase]) -> None:
    if sys.platform == "win32" or threading.active_count() != 1:
        return
    if getattr(sys.modules.get(__name__), "_run_fork_case", None) is not _run_fork_case:
        return
    items = []
    for cls in classes:
        _FORK_CLASSES[cls.__name__] = cls
        for name, val in vars(cls).items():
            if getattr(val, "_is_fork_case", False) and (cls.__name__, name) not in _FORK_RESULTS:
                items.append((cls.__name__, name))
    if len(items) < 2:
        return
    workers = min(len(items), _usable_cpus())
    if workers < 2:
        return
    try:
        ctx = multiprocessing.get_context("fork")
    except ValueError:
        return
    try:
        pool = ctx.Pool(processes=workers)
    except (OSError, ValueError):
        return
    try:
        results = pool.map(_run_fork_case, items)
        pool.close()
        pool.join()
    except BaseException:
        pool.terminate()
        pool.join()
        raise
    for key, outcome in results:
        _FORK_RESULTS[key] = outcome


class Router(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        _run_cases_in_fork_pool(cls)

    def setUp(self) -> None:
        if not getattr(self, "_running_in_pool", False) and (type(self).__name__, self._testMethodName) in _FORK_RESULTS:
            return
        self.tmp = tempfile.TemporaryDirectory()
        self.repo = Path(self.tmp.name)
        git(self.repo, "init", "-q")
        workflow = self.repo / ".github/workflows/cmux-tui-spec.yml"
        workflow.parent.mkdir(parents=True)
        workflow.write_text(WORKFLOW)
        (self.repo / "README.md").write_text("base\n")
        git(self.repo, "add", "-A")
        git(self.repo, "commit", "-qm", "base")
        self.base = git(self.repo, "rev-parse", "HEAD")

    def tearDown(self) -> None:
        if hasattr(self, "tmp"):
            self.tmp.cleanup()

    def change(self, files: dict[str, str]) -> str:
        for name, text in files.items():
            path = self.repo / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text)
        git(self.repo, "add", "-A")
        git(self.repo, "commit", "-qm", "change")
        return git(self.repo, "rev-parse", "HEAD")

    def route(self, *args: str) -> tuple[int, str, str]:
        output = self.repo / "github-output"
        output.write_text("")
        env = dict(os.environ, GITHUB_OUTPUT=str(output))
        result = subprocess.run(
            [sys.executable, str(SCRIPT), "--repo", str(self.repo),
             "--workflow", ".github/workflows/cmux-tui-spec.yml", *args],
            capture_output=True, text=True, env=env, check=False, timeout=60)
        return result.returncode, output.read_text(), result.stdout + result.stderr

    @_fork_case
    def test_a_change_outside_the_paths_skips_the_jobs(self) -> None:
        head = self.change({"README.md": "docs\n", "webviews/src/app.tsx": "x\n", "skills/cmux-browser": "f\n"})
        code, out, log = self.route("--base", self.base, "--head", head)
        self.assertEqual(code, 0, log)
        self.assertEqual(out, "run=false\n")

    @_fork_case
    def test_a_change_to_any_path_glob_runs_the_jobs(self) -> None:
        for name in ("cmux-tui/crates/acpmux/src/lib.rs", ".github/workflows/cmux-tui-spec.yml",
                     "skills/cmux-browser/references/x.md", "docs/remote-agents-and-cloud.md",
                     "skills/cmux/SKILL.md"):
            with self.subTest(name=name):
                text = WORKFLOW + "# edited\n" if name.endswith("cmux-tui-spec.yml") else f"{name}\n"
                head = self.change({name: text})
                code, out, log = self.route("--base", self.base, "--head", head)
                self.assertEqual(code, 0, log)
                self.assertEqual(out, "run=true\n")

    @_fork_case
    def test_a_single_star_does_not_cross_a_folder(self) -> None:
        head = self.change({"skills/cmux/extra/SKILL.md": "x\n"})
        self.assertEqual(self.route("--base", self.base, "--head", head)[1], "run=false\n")

    @_fork_case
    def test_a_deleted_file_on_a_path_runs_the_jobs(self) -> None:
        self.change({"cmux-tui/Cargo.toml": "x\n"})
        base = git(self.repo, "rev-parse", "HEAD")
        git(self.repo, "rm", "-q", "cmux-tui/Cargo.toml")
        git(self.repo, "commit", "-qm", "delete")
        head = git(self.repo, "rev-parse", "HEAD")
        self.assertEqual(self.route("--base", base, "--head", head)[1], "run=true\n")

    @_fork_case
    def test_no_base_runs_the_jobs(self) -> None:
        # A push or a dispatch (no pull request base), or a base the checkout lacks: run, never skip.
        head = self.change({"README.md": "docs\n"})
        self.assertEqual(self.route("--base", "", "--head", head)[1], "run=true\n")
        self.assertEqual(self.route("--base", "0" * 40, "--head", head)[1], "run=true\n")
        code, out, _ = self.route("--base", "1" * 40, "--head", head)
        self.assertEqual((code, out), (0, "run=true\n"))

    @_fork_case
    def test_a_workflow_without_push_paths_fails_loudly(self) -> None:
        workflow = self.repo / ".github/workflows/cmux-tui-spec.yml"
        workflow.write_text(WORKFLOW.replace("    paths:\n", "    no-paths:\n"))
        head = self.change({"README.md": "docs\n"})
        code, out, log = self.route("--base", self.base, "--head", head)
        self.assertNotEqual(code, 0)
        self.assertIn("push paths", log)
        self.assertEqual(out, "")


if __name__ == "__main__":
    unittest.main()
