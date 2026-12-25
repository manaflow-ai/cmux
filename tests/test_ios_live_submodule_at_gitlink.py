"""host.sh's submodule_at_gitlink puts a submodule at the superproject's gitlink, or fails loudly.

A pair (2026-12-12): `git submodule update --init --depth 1 ghostty-next` exited 0 and left ghostty-next at eec9bac4
while the tip's gitlink was 75b1fa09, so every pair build failed for three days. This test makes `git submodule
update` a silent no-op (submodule.sub.update=none) and checks that the function still lands on the gitlink by fetching
the sha by name, and that a gitlink the remote does not have fails with a message.
"""
from __future__ import annotations

import functools
import multiprocessing
import os
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
HOST_SH = ROOT / "scripts" / "ios-live" / "host.sh"


def function_source(name: str) -> str:
    text = HOST_SH.read_text(encoding="utf-8")
    m = re.search(rf"^{name}\(\) {{\n.*?^}}\n", text, re.S | re.M)
    assert m, f"{name} not in host.sh"
    return m.group(0)


ENV = dict(os.environ, GIT_CONFIG_NOSYSTEM="1", GIT_AUTHOR_NAME="t", GIT_AUTHOR_EMAIL="t@t", GIT_COMMITTER_NAME="t",
           GIT_COMMITTER_EMAIL="t@t", GIT_CONFIG_COUNT="1", GIT_CONFIG_KEY_0="protocol.file.allow",
           GIT_CONFIG_VALUE_0="always")


def git(cwd: Path, *args: str) -> str:
    return subprocess.run(["git", *args], cwd=cwd, env=ENV, check=True, capture_output=True, text=True, timeout=60).stdout.strip()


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


class SubmoduleAtGitlinkTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        _run_cases_in_fork_pool(cls)

    def setUp(self) -> None:
        if not getattr(self, "_running_in_pool", False) and (type(self).__name__, self._testMethodName) in _FORK_RESULTS:
            return
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.up = self.tmp / "up"
        self.up.mkdir()
        git(self.up, "init", "-q", "-b", "main")
        git(self.up, "config", "uploadpack.allowAnySHA1InWant", "true")
        (self.up / "f").write_text("a\n")
        git(self.up, "add", "f")
        git(self.up, "commit", "-q", "-m", "a")
        self.old = git(self.up, "rev-parse", "HEAD")
        self.sup = self.tmp / "sup"
        self.sup.mkdir()
        git(self.sup, "init", "-q", "-b", "main")
        git(self.sup, "submodule", "add", "-q", self.up.as_uri(), "sub")
        git(self.sup, "commit", "-q", "-m", "sub at a")
        # The upstream moves on and the superproject's gitlink follows; the checked-out submodule stays at a.
        (self.up / "f").write_text("b\n")
        git(self.up, "commit", "-q", "-am", "b")
        self.new = git(self.up, "rev-parse", "HEAD")
        git(self.sup, "update-index", "--cacheinfo", f"160000,{self.new},sub")
        git(self.sup, "commit", "-q", "-m", "sub at b")
        # The class: `git submodule update` exits 0 and moves nothing.
        git(self.sup, "config", "submodule.sub.update", "none")
        self.assertEqual(git(self.sup / "sub", "rev-parse", "HEAD"), self.old)

    def run_fn(self) -> subprocess.CompletedProcess:
        script = function_source("commit_here") + function_source("submodule_at_gitlink") + "\nsubmodule_at_gitlink sub\n"
        return subprocess.run(["bash", "-c", script], cwd=self.sup, env=ENV, capture_output=True, text=True, timeout=60)

    @_fork_case
    def test_silent_noop_update_is_caught_and_fetched_by_sha(self) -> None:
        done = self.run_fn()
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("fetching it by name", done.stderr)
        self.assertEqual(git(self.sup / "sub", "rev-parse", "HEAD"), self.new)
        self.assertEqual(git(self.sup, "status", "--short"), "")

    @_fork_case
    def test_local_gitlink_can_be_checked_out_without_remote(self) -> None:
        sub = self.sup / "sub"
        git(sub, "fetch", "-q", "origin", self.new)
        git(sub, "remote", "set-url", "origin", (self.tmp / "unavailable").as_uri())
        done = self.run_fn()
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(git(sub, "rev-parse", "HEAD"), self.new)

    @_fork_case
    def test_at_gitlink_already_is_quiet(self) -> None:
        self.assertEqual(self.run_fn().returncode, 0)
        done = self.run_fn()
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertNotIn("fetching", done.stderr)

    @_fork_case
    def test_gitlink_the_remote_lacks_fails_loudly(self) -> None:
        git(self.sup, "update-index", "--cacheinfo", f"160000,{'1' * 40},sub")
        done = self.run_fn()
        self.assertNotEqual(done.returncode, 0)
        self.assertIn("could not fetch", done.stderr)
        self.assertEqual(git(self.sup / "sub", "rev-parse", "HEAD"), self.old)


if __name__ == "__main__":
    unittest.main()
