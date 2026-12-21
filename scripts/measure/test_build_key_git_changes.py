#!/usr/bin/env python3
"""Real Git fixtures for immutable replay change inputs."""
from __future__ import annotations

import functools
import importlib.util
import json
import multiprocessing
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import unittest

SCRIPT = Path(__file__).with_name("build-key-git-changes.py")
spec = importlib.util.spec_from_file_location("git_changes", SCRIPT)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)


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


class GitChangesTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        _run_cases_in_fork_pool(cls)

    def setUp(self):
        if not getattr(self, "_running_in_pool", False) and (type(self).__name__, self._testMethodName) in _FORK_RESULTS:
            return
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.repo = Path(self.tmp.name)
        self.git("init", "-q")
        self.git("config", "user.name", "Fixture")
        self.git("config", "user.email", "fixture@example.invalid")
        self.git("config", "commit.gpgsign", "false")
        (self.repo / "nested").mkdir()
        (self.repo / "nested" / "a.rs").write_text("one\n")
        (self.repo / "old.rs").write_text("old\n")
        (self.repo / "Cargo.toml").write_text("[workspace]\n")
        self.base = self.commit()

    def git(self, *args):
        return subprocess.check_output(["git", "-C", str(self.repo), *args], stderr=subprocess.PIPE, timeout=60).decode().strip()

    def commit(self):
        self.git("add", "-A")
        self.git("commit", "-qm", "fixture", "--allow-empty")
        return self.git("rev-parse", "HEAD")

    @_fork_case
    def test_exact_tree_and_dirty_checkout_are_separate(self):
        path = self.repo / "nested" / "a.rs"
        path.write_text("two\n")
        target = self.commit()
        path.write_text("dirty\n")
        (self.repo / "untracked.rs").write_text("dirty\n")
        result = mod.compare(self.repo / "nested", self.base, target)
        self.assertEqual(result["changes"], ["$ROOT/nested/a.rs"])
        self.assertEqual(result["graph_change_hints"], [])
        self.assertEqual(result["baseline_commit"], self.base)
        self.assertEqual(result["target_commit"], target)
        self.assertEqual(path.read_text(), "dirty\n")
        self.assertEqual(mod.compare(self.repo, target, target)["changes"], [])

    @_fork_case
    def test_rename_deletion_and_unusual_paths(self):
        (self.repo / "old.rs").rename(self.repo / "new name\n雪.rs")
        (self.repo / "nested" / "a.rs").unlink()
        target = self.commit()
        changes = mod.compare(self.repo, self.base, target)["changes"]
        self.assertEqual(changes, ["$ROOT/nested/a.rs", "$ROOT/new name\n雪.rs", "$ROOT/old.rs"])

    @_fork_case
    def test_manifest_and_gitlink_are_hints(self):
        (self.repo / "Cargo.toml").write_text("[workspace]\nresolver = \"2\"\n")
        first = self.commit()
        self.git("update-index", "--add", "--cacheinfo", "160000," + self.base + ",vendor")
        self.git("commit", "-qm", "gitlink")
        target = self.git("rev-parse", "HEAD")
        result = mod.compare(self.repo, self.base, target)
        self.assertEqual(result["graph_change_hints"], ["$ROOT/Cargo.toml", "$ROOT/vendor"])
        self.assertEqual(mod.compare(self.repo, first, target)["changes"], ["$ROOT/vendor"])

    @_fork_case
    def test_cli_replay_compatible_and_fail_closed(self):
        (self.repo / "nested" / "a.rs").write_text("two\n")
        target = self.commit()
        cmd = [sys.executable, str(SCRIPT), self.base, target, "--repo", str(self.repo)]
        result = subprocess.run(cmd, check=True, capture_output=True, text=True, timeout=60)
        self.assertEqual(json.loads(result.stdout), ["$ROOT/nested/a.rs"])
        result = subprocess.run(cmd + ["--report"], check=True, capture_output=True, text=True, timeout=60)
        self.assertEqual(json.loads(result.stdout)["target_commit"], target)
        cmd[2] = "missing-commit"
        result = subprocess.run(cmd, capture_output=True, text=True, timeout=60)
        self.assertEqual((result.returncode, result.stdout), (2, ""))


if __name__ == "__main__":
    unittest.main()
