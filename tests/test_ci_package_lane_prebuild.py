#!/usr/bin/env python3
"""package-test-lane.sh prebuild-one: a compile step never passes without compiling.

2026-10-04 false green: lanes gave prebuild-one a package PATH
(Packages/macOS/CmuxNext); the script looked it up as a NAME, printed
"Prebuild skipped ... (not found)" and exited 0 with nothing compiled. A
build failure also exited 0. A fake `swift` records the calls.
"""

from __future__ import annotations

import functools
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

FAKE_SWIFT = """#!/bin/bash
echo "swift $*" >> "$FAKE_SWIFT_LOG"
if [ -n "${FAKE_SWIFT_FAIL:-}" ]; then echo "error: compile failed"; exit 1; fi
echo "Build complete!"
"""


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


class PrebuildOneTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls._shared_tmp = Path(tempfile.mkdtemp(prefix="lane-prebuild-shared-"))
        cls.addClassCleanup(shutil.rmtree, cls._shared_tmp, True)
        cls._shared_repo = cls._shared_tmp / "cmux"
        (cls._shared_repo / "scripts").mkdir(parents=True)
        shutil.copytree(ROOT / "scripts/ci", cls._shared_repo / "scripts/ci")
        pkg = cls._shared_repo / "Packages/macOS/Pkg"
        pkg.mkdir(parents=True)
        (pkg / "Package.swift").write_text("// swift-tools-version: 6.0\n")
        (cls._shared_repo / "Packages/macOS/NotAPackage").mkdir()
        cls._shared_bin = cls._shared_tmp / "bin"
        cls._shared_bin.mkdir()
        (cls._shared_bin / "swift").write_text(FAKE_SWIFT)
        (cls._shared_bin / "swift").chmod(0o755)
        if cls is PrebuildOneTest:
            _run_cases_in_fork_pool(cls)

    def setUp(self):
        if not getattr(self, "_running_in_pool", False) and (type(self).__name__, self._testMethodName) in _FORK_RESULTS:
            return
        self.tmp = Path(tempfile.mkdtemp(prefix="lane-prebuild-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.repo = self._shared_repo
        self.calls = self.tmp / "swift.log"
        self.env = {**os.environ, "HOME": str(self.tmp), "GIT_CONFIG_GLOBAL": str(self.tmp / ".gitconfig"),
                    "PATH": f"{self._shared_bin}:{os.environ['PATH']}", "FAKE_SWIFT_LOG": str(self.calls),
                    "RUNNER_TEMP": str(self.tmp)}

    def prebuild(self, package, **env):
        log = self.tmp / "prebuild.log"
        return subprocess.run(["bash", "scripts/ci/package-test-lane.sh", "prebuild-one", package, str(log)],
                              cwd=self.repo, env={**self.env, **env}, capture_output=True, text=True, timeout=120)

    def swift_calls(self):
        return self.calls.read_text() if self.calls.exists() else ""

    @_fork_case
    def test_an_unknown_package_fails_without_compiling(self):
        for package in ("NoSuchPackage", "Packages/macOS/NoSuch", "Packages/macOS/NotAPackage", "../outside"):
            with self.subTest(package=package):
                done = self.prebuild(package)
                self.assertNotEqual(done.returncode, 0, f"{package}: {done.stdout}{done.stderr}")
                self.assertIn("not found", done.stdout + done.stderr)
        self.assertEqual(self.swift_calls(), "")

    @_fork_case
    def test_a_package_path_or_name_compiles_that_package(self):
        for package in ("Packages/macOS/Pkg", "Pkg"):
            with self.subTest(package=package):
                done = self.prebuild(package)
                self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        # The binary-module guard (swiftpm-binary-module-guard.sh) resolves the package first; count the builds.
        builds = [line for line in self.swift_calls().splitlines() if line.startswith("swift build ")]
        self.assertEqual(sum("--package-path Packages/macOS/Pkg" in line for line in builds), 2, self.swift_calls())

    @_fork_case
    def test_a_build_failure_fails_the_step(self):
        done = self.prebuild("Pkg", FAKE_SWIFT_FAIL="1")
        self.assertNotEqual(done.returncode, 0, done.stdout + done.stderr)


if __name__ == "__main__":
    sys.exit(unittest.main())
