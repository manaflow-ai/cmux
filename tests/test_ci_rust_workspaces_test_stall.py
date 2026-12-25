#!/usr/bin/env python3
"""rust-workspaces.py run ends a hung test binary red after a silence, instead of waiting out the job's timeout.

cmux-next-ios/rust's services_over_webrtc and roaming.rs's blackout tests printed "has been running for over 60
seconds" and then nothing until the 45-minute job timeout cancelled them (jobs 141040688725, 141077610801,
141103478077, 141220251141; 2026-11-28/29)."""
from __future__ import annotations

import functools
import importlib.util
import io
import multiprocessing
import os
from pathlib import Path
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("rust_workspaces", ROOT / ".github/scripts/rust-workspaces.py")
rw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(rw)


def fake_cargo(script: str) -> list[str]:
    return [sys.executable, "-c", script]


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


class TestStall(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if cls is TestStall:
            _run_cases_in_fork_pool(cls)

    def run_it(self, script: str, stall: str) -> tuple[int, str, float]:
        out = io.StringIO()
        start = time.monotonic()
        with tempfile.TemporaryDirectory() as cwd, mock.patch.object(sys, "stderr", out), \
                mock.patch("sys.stdout", out):
            rc, _ = rw.run_cargo(fake_cargo(script), Path(cwd), {"RUST_WORKSPACES_TEST_STALL_S": stall,
                                                                  "PATH": "/usr/bin:/bin"})
        return rc, out.getvalue(), time.monotonic() - start

    @_fork_case
    def test_a_silent_test_binary_ends_red_naming_the_hung_test(self) -> None:
        script = ("import time,sys\n"
                  "print('     Running tests/roaming.rs (target/debug/deps/roaming-1)', flush=True)\n"
                  "print('test fast ... ok', flush=True)\n"
                  "print('test wireguard_link_survives_a_30s_blackout has been running for over 60 seconds', flush=True)\n"
                  "print('test settles has been running for over 60 seconds', flush=True)\n"
                  "print('test settles ... ok', flush=True)\n"
                  "time.sleep(60)\n")
        rc, out, took = self.run_it(script, "1.5")
        self.assertEqual(rc, 124)
        self.assertLess(took, 20)
        self.assertIn("rust-workspaces test hang", out)
        self.assertIn("wireguard_link_survives_a_30s_blackout", out)
        self.assertNotIn("still running: wireguard_link_survives_a_30s_blackout, settles", out)

    @_fork_case
    def test_a_quiet_compile_before_any_test_binary_is_not_cut(self) -> None:
        script = ("import time\n"
                  "print('   Compiling big v0.1.0', flush=True)\n"
                  "time.sleep(2.5)\n"
                  "print('     Running tests/a.rs (target/debug/deps/a-1)', flush=True)\n"
                  "print('test a ... ok', flush=True)\n")
        rc, out, _ = self.run_it(script, "1")
        self.assertEqual(rc, 0)
        self.assertNotIn("test hang", out)

    @_fork_case
    def test_exit_code_passes_through(self) -> None:
        rc, _, _ = self.run_it("import sys; print('     Running x', flush=True); sys.exit(101)", "5")
        self.assertEqual(rc, 101)

    @_fork_case
    def test_stale_lock_refusals_are_still_collected(self) -> None:
        line = rw.STALE_LOCK_HINT
        out = io.StringIO()
        with tempfile.TemporaryDirectory() as cwd, mock.patch.object(sys, "stderr", out):
            rc, refusals = rw.run_cargo(fake_cargo(f"import sys; sys.stderr.write({line!r} + '\\n'); sys.exit(101)"),
                                        Path(cwd), {"PATH": "/usr/bin:/bin"})
        self.assertEqual(rc, 101)
        self.assertEqual(len(refusals), 1)

    @_fork_case
    def test_default_deadline_is_well_past_the_slowest_green_binary(self) -> None:
        self.assertGreaterEqual(rw.test_stall_s({}), 600)
        self.assertEqual(rw.test_stall_s({"RUST_WORKSPACES_TEST_STALL_S": "bad"}), rw.TEST_STALL_S)


if __name__ == "__main__":
    unittest.main()
