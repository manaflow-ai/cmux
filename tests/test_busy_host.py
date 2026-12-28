#!/usr/bin/env python3
"""tests/busy_host.py: a host stall is charged, not counted as the code's time (timing-on-a-busy-host).

A real SIGSTOP of this whole process stands in for the stalled runner of cmux#83455's run 49337719580."""
from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
import json
import os
import subprocess
import sys
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(Path(__file__).resolve().parent))
import busy_host  # noqa: E402


def _usable_cpus() -> int:
    ci_dir = str(ROOT / "scripts" / "ci")
    if ci_dir not in sys.path:
        sys.path.insert(0, ci_dir)
    try:
        import ci_process_tree  # by name: one module object per file (tests/test_script_module_loads.py)
        return ci_process_tree.usable_cpus()
    except (ImportError, AttributeError):
        return os.cpu_count() or 4


_CHILD_CASES = {
    "frozen_process": (
        "import json, os, subprocess, sys, time\n"
        "sys.path.insert(0, sys.argv[1])\n"
        "import busy_host\n"
        "with busy_host.StallWatch() as watch:\n"
        "    freezer = subprocess.Popen(['sh', '-c', f'sleep 0.15; kill -STOP {os.getpid()}; sleep 1.0; kill -CONT {os.getpid()}'], stdin=subprocess.DEVNULL)\n"
        "    freezer.wait(timeout=30)\n"
        "    time.sleep(0.15)\n"
        "print(json.dumps({'elapsed': watch.elapsed(), 'stalled': watch.stalled, 'running': watch.running()}))\n"
    ),
    "stall_not_hang": (
        "import json, os, subprocess, sys\n"
        "sys.path.insert(0, sys.argv[1])\n"
        "import busy_host\n"
        "freezer = subprocess.Popen(['sh', '-c', f'sleep 0.15; kill -STOP {os.getpid()}; sleep 1.0; kill -CONT {os.getpid()}'], stdin=subprocess.DEVNULL)\n"
        "done = busy_host.run(['sleep', '1.3'], hang_guard=0.8, capture_output=True, text=True)\n"
        "freezer.wait(timeout=30)\n"
        "print(json.dumps({'returncode': done.returncode}))\n"
    ),
    "quiet_wait": (
        "import json, sys, time\n"
        "sys.path.insert(0, sys.argv[1])\n"
        "import busy_host\n"
        "with busy_host.StallWatch() as watch:\n"
        "    time.sleep(0.6)\n"
        "print(json.dumps({'stalled': watch.stalled, 'running': watch.running()}))\n"
    ),
    "hung_command": (
        "import json, subprocess, sys, time\n"
        "sys.path.insert(0, sys.argv[1])\n"
        "import busy_host\n"
        "started = time.monotonic()\n"
        "timed_out = False\n"
        "try:\n"
        "    busy_host.run(['sleep', '30'], hang_guard=0.4, capture_output=True)\n"
        "except subprocess.TimeoutExpired:\n"
        "    timed_out = True\n"
        "print(json.dumps({'timed_out': timed_out, 'elapsed': time.monotonic() - started}))\n"
    ),
    "hung_children": (
        "import json, subprocess, sys, time\n"
        "sys.path.insert(0, sys.argv[1])\n"
        "import busy_host\n"
        "started = time.monotonic()\n"
        "timed_out = False\n"
        "try:\n"
        "    busy_host.run(['bash', '-c', 'sleep 30 & sleep 30; wait'], hang_guard=0.4, capture_output=True)\n"
        "except subprocess.TimeoutExpired:\n"
        "    timed_out = True\n"
        "print(json.dumps({'timed_out': timed_out, 'elapsed': time.monotonic() - started}))\n"
    ),
}

_PREWARMED: dict[str, dict] | None = None


def _run_child_case(name: str) -> tuple[str, dict]:
    proc = subprocess.run(
        [sys.executable, "-c", _CHILD_CASES[name], str(Path(__file__).resolve().parent)],
        capture_output=True, text=True, timeout=60, stdin=subprocess.DEVNULL,
    )
    if proc.returncode != 0:
        raise RuntimeError(f"busy_host child case {name} failed (rc={proc.returncode}): {proc.stdout}\n{proc.stderr}")
    return name, json.loads(proc.stdout.splitlines()[-1])


def _ensure_prewarmed() -> dict[str, dict]:
    global _PREWARMED
    if _PREWARMED is not None:
        return _PREWARMED
    order = ("frozen_process", "stall_not_hang", "quiet_wait", "hung_command", "hung_children")
    workers = min(5, max(2, _usable_cpus()))
    with ThreadPoolExecutor(max_workers=workers) as pool:
        _PREWARMED = dict(pool.map(_run_child_case, order))
    return _PREWARMED


def freeze_this_process(seconds: float) -> subprocess.Popen:
    """Stops this process (every thread, the ticker too) for `seconds`, as a paused VM or a starved host does."""
    return subprocess.Popen(["sh", "-c", f"sleep 0.3; kill -STOP {os.getpid()}; sleep {seconds}; kill -CONT {os.getpid()}"],
                            stdin=subprocess.DEVNULL)


class StallWatchCharges(unittest.TestCase):
    def test_a_frozen_process_is_charged_its_freeze(self):
        got = _ensure_prewarmed()["frozen_process"]
        self.assertGreaterEqual(got["elapsed"], 1.1)
        self.assertGreaterEqual(got["stalled"], 0.65, (got["elapsed"], got["stalled"]))
        # The bound still sees the time the code itself took: 0.6 s of sleeps, not 2.6 s.
        self.assertLess(got["running"], 0.9, (got["elapsed"], got["stalled"]))

    def test_a_quiet_wait_is_charged_nothing(self):
        # A sleep is time the code takes (a command that does not stop at its deadline): it stays on the bound.
        got = _ensure_prewarmed()["quiet_wait"]
        self.assertLess(got["stalled"], 0.35)
        self.assertGreaterEqual(got["running"], 0.35)


class HangGuardCountsRunningTime(unittest.TestCase):
    def test_a_hung_command_still_trips_its_guard(self):
        got = _ensure_prewarmed()["hung_command"]
        self.assertTrue(got["timed_out"])
        self.assertLess(got["elapsed"], 15)  # hang guard: 1 s of running time, not the command's 30 s

    def test_a_hung_commands_children_end_with_it(self):
        # cmux-infra#8302 F1: `bash -c` with a `sleep` under it, the shape of the pool runner. A kill of `bash` alone
        # left the sleep holding the pipes, and the drain after the kill waited on it, past the guard.
        got = _ensure_prewarmed()["hung_children"]
        self.assertTrue(got["timed_out"])
        self.assertLess(got["elapsed"], 15)  # hang guard: 1 s of running time, then the group's kill

    def test_a_stall_does_not_read_as_a_hang(self):
        # 2 s of the command's 2.5 s are this process frozen: 0.5 s of running time against a 1.5 s guard. Wall
        # time alone would trip it.
        got = _ensure_prewarmed()["stall_not_hang"]
        self.assertEqual(got["returncode"], 0)

    def test_input_and_output_pass_through(self):
        done = busy_host.run(["cat"], hang_guard=10, input="a\n" * 50000, capture_output=True, text=True)
        self.assertEqual((done.returncode, len(done.stdout)), (0, 100000))

    def test_timeout_is_refused(self):
        with self.assertRaises(TypeError):
            busy_host.run(["true"], hang_guard=1, timeout=1)


if __name__ == "__main__":
    unittest.main()
