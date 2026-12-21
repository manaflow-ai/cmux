#!/usr/bin/env python3
"""prepush-gate.py never hangs a push: past its wall-clock limit it prints every thread's stack and refuses.

2026-10-28: pushes by a786, a796 and a808 hung inside the gate for 28-30 minutes (a child process that never
answered; the arch ratchet's cat-file pipe deadlock was one). A hang already blocks the push, so refusing it
with the stacks loosens no check and leaves the evidence. The test puts a `git` that never answers first on
PATH and requires the gate to exit inside the limit plus a margin.

  python3 scripts/cmux-next/tests/test_prepush_gate_watchdog.py
"""
from __future__ import annotations

import importlib.util
import multiprocessing
import os
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path

GATE = Path(__file__).resolve().parents[1] / "prepush-gate.py"
REPO = Path(__file__).resolve().parents[3]  # the checkout: the gate loads push_range.py from it

_FAKE_GIT_BIN: str | None = None
_SLOW_RESULTS: dict[str, dict] | None = None


def _load_gate_module():
    spec = importlib.util.spec_from_file_location("prepush_gate_under_test", GATE)
    gate = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = gate  # dataclasses look their module up by name
    spec.loader.exec_module(gate)
    return gate


def _usable_cpus() -> int:
    try:
        return len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        return os.cpu_count() or 1


def _run_slow_case(name: str) -> tuple[str, dict]:
    if name == "watchdog":
        assert _FAKE_GIT_BIN is not None
        env = dict(os.environ, PATH=f"{_FAKE_GIT_BIN}:{os.environ.get('PATH', '')}", CMUX_NEXT_GATE_LIMIT_SECONDS="2")
        env.pop("GITHUB_ACTIONS", None)
        child = subprocess.Popen(
            [sys.executable, "-I", str(GATE), "--repo", str(REPO), "--base", "A", "--head", "B"],
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            start_new_session=True,
        )
        timed_out = False
        err = ""
        try:
            _, err = child.communicate(timeout=30)
        except subprocess.TimeoutExpired:
            timed_out = True
            os.killpg(child.pid, 9)
            child.communicate()
        finally:
            try:
                os.killpg(child.pid, 9)  # the fake git this test started still sleeps in the child's own group
            except OSError:
                pass
            for stream in (child.stdout, child.stderr):
                if stream is not None:
                    stream.close()
        return name, {"timed_out": timed_out, "returncode": child.returncode, "err": err}

    prev_mod = sys.modules.get("prepush_gate_under_test")
    gate = _load_gate_module()
    try:
        if name == "busy":
            gate.cpu_busy_pct = lambda: 100.0
            loaded = gate.loaded_timeout(30)
            code, _ = gate.run([sys.executable, "-c", "import time; time.sleep(2)"], Path(tempfile.gettempdir()), timeout=1)
            return name, {"loaded": loaded, "code": code}
        if name == "idle":
            gate.cpu_busy_pct = lambda: 0.0
            loaded = gate.loaded_timeout(30)
            code, out = gate.run([sys.executable, "-c", "import time; time.sleep(5)"], Path(tempfile.gettempdir()), timeout=1)
            return name, {"loaded": loaded, "code": code, "out": out}
    finally:
        if prev_mod is None:
            sys.modules.pop("prepush_gate_under_test", None)
        else:
            sys.modules["prepush_gate_under_test"] = prev_mod
    raise AssertionError(f"unknown case: {name}")


def _get_slow_results() -> dict[str, dict]:
    global _SLOW_RESULTS, _FAKE_GIT_BIN
    if _SLOW_RESULTS is not None:
        return _SLOW_RESULTS
    cases = ("watchdog", "busy", "idle")
    with tempfile.TemporaryDirectory(prefix="prepush-watchdog-bin-") as tmp:
        fake = Path(tmp) / "bin"
        fake.mkdir()
        git_bin = fake / "git"
        git_bin.write_text("#!/bin/sh\nexec sleep 600\n")
        git_bin.chmod(0o755)
        prev_bin = _FAKE_GIT_BIN
        _FAKE_GIT_BIN = str(fake)
        try:
            workers = min(_usable_cpus(), len(cases), 3)
            if (
                workers >= 2
                and threading.active_count() == 1
                and getattr(sys.modules.get(__name__), "_run_slow_case", None) is _run_slow_case
            ):
                try:
                    ctx = multiprocessing.get_context("fork")
                    pool = ctx.Pool(processes=workers)
                    try:
                        items = pool.map(_run_slow_case, cases)
                        pool.close()
                        pool.join()
                    except BaseException:
                        pool.terminate()
                        pool.join()
                        raise
                except (OSError, ValueError):
                    items = [_run_slow_case(c) for c in cases]
            else:
                items = [_run_slow_case(c) for c in cases]
        finally:
            _FAKE_GIT_BIN = prev_bin
    _SLOW_RESULTS = dict(items)
    return _SLOW_RESULTS


class GateWatchdogTest(unittest.TestCase):
    def test_a_child_that_never_answers_refuses_the_push_with_the_stacks(self):
        d = _get_slow_results()["watchdog"]
        if d["timed_out"]:
            self.fail("prepush-gate hung past 30 s with a 2 s limit")
        self.assertNotEqual(d["returncode"], 0, "a gate that ran out of time must refuse the push")
        self.assertIn("ran past its 2s limit", d["err"])
        self.assertIn("Thread", d["err"], "the stacks of every thread name where it hung")


class GateLimitUnderLoadTest(unittest.TestCase):
    """2026-11-10: at load average 300-770 on 18 cores every gate ran to its 600 s and was refused, with nothing
    wrong in the push. The limit refuses a hang; a gate that shares each core with many others gets longer."""

    @classmethod
    def setUpClass(cls):
        cls.gate = _load_gate_module()
        cls.addClassCleanup(sys.modules.pop, "prepush_gate_under_test", None)

    def test_an_idle_mac_keeps_the_limit(self):
        self.assertEqual(self.gate.loaded_limit(600.0, 20.0), 600.0)
        self.assertEqual(self.gate.loaded_limit(600.0, 89.9), 600.0)
        self.assertEqual(self.gate.loaded_limit(600.0, None), 600.0)

    def test_a_busy_mac_gets_the_limit_stretched_up_to_its_ceiling(self):
        self.assertEqual(self.gate.loaded_limit(30.0, 95.0), 300.0)
        self.assertEqual(self.gate.loaded_limit(600.0, 100.0), self.gate.GATE_LIMIT_MAX_SECONDS)

    def test_the_cpu_read_is_a_percent_or_none(self):
        got = self.gate.cpu_busy_pct()
        self.assertTrue(got is None or 0.0 <= got <= 100.0, got)

    def test_a_check_on_a_busy_host_gets_its_timeout_stretched(self):
        # A 2 s command under run()'s 1 s timeout on a host with every core busy: slow, not hung.
        d = _get_slow_results()["busy"]
        self.assertEqual(d["loaded"], 300.0)
        self.assertEqual(d["code"], 0)

    def test_a_check_on_an_idle_host_keeps_its_timeout(self):
        d = _get_slow_results()["idle"]
        self.assertEqual(d["loaded"], 30)
        self.assertEqual((d["code"], d["out"]), (124, "timed out after 1s"))

    def test_a_set_limit_is_used_as_given(self):
        old = os.environ.get("CMUX_NEXT_GATE_LIMIT_SECONDS")
        os.environ["CMUX_NEXT_GATE_LIMIT_SECONDS"] = "2"
        try:
            self.assertEqual(self.gate.gate_limit(), 2.0)
        finally:
            if old is None:
                del os.environ["CMUX_NEXT_GATE_LIMIT_SECONDS"]
            else:
                os.environ["CMUX_NEXT_GATE_LIMIT_SECONDS"] = old


if __name__ == "__main__":
    unittest.main()
