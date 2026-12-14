#!/usr/bin/env python3
"""tests/busy_host.py: a host stall is charged, not counted as the code's time (timing-on-a-busy-host).

A real SIGSTOP of this whole process stands in for the stalled runner of cmux#83455's run 49337719580."""

import os
import subprocess
import sys
import time
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import busy_host  # noqa: E402


def freeze_this_process(seconds: float) -> subprocess.Popen:
    """Stops this process (every thread, the ticker too) for `seconds`, as a paused VM or a starved host does."""
    return subprocess.Popen(["sh", "-c", f"sleep 0.3; kill -STOP {os.getpid()}; sleep {seconds}; kill -CONT {os.getpid()}"],
                            stdin=subprocess.DEVNULL)


class StallWatchCharges(unittest.TestCase):
    def test_a_frozen_process_is_charged_its_freeze(self):
        with busy_host.StallWatch() as watch:
            freezer = freeze_this_process(2)
            freezer.wait(timeout=30)  # hang guard: the freezer ends 2.3 s after it starts
            time.sleep(0.3)
        self.assertGreaterEqual(watch.elapsed(), 2.0)
        self.assertGreaterEqual(watch.stalled, 1.5, (watch.elapsed(), watch.stalled))
        # The bound still sees the time the code itself took: 0.6 s of sleeps, not 2.6 s.
        self.assertLess(watch.running(), 1.5, (watch.elapsed(), watch.stalled))

    def test_a_quiet_wait_is_charged_nothing(self):
        # A sleep is time the code takes (a command that does not stop at its deadline): it stays on the bound.
        with busy_host.StallWatch() as watch:
            time.sleep(1.0)
        self.assertLess(watch.stalled, 0.5)
        self.assertGreaterEqual(watch.running(), 0.5)


class HangGuardCountsRunningTime(unittest.TestCase):
    def test_a_hung_command_still_trips_its_guard(self):
        started = time.monotonic()
        with self.assertRaises(subprocess.TimeoutExpired):
            busy_host.run(["sleep", "30"], hang_guard=1, capture_output=True)
        self.assertLess(time.monotonic() - started, 15)  # hang guard: 1 s of running time, not the command's 30 s

    def test_a_hung_commands_children_end_with_it(self):
        # cmux-infra#8302 F1: `bash -c` with a `sleep` under it, the shape of the pool runner. A kill of `bash` alone
        # left the sleep holding the pipes, and the drain after the kill waited on it, past the guard.
        started = time.monotonic()
        with self.assertRaises(subprocess.TimeoutExpired):
            busy_host.run(["bash", "-c", "sleep 30 & sleep 30; wait"], hang_guard=1, capture_output=True)
        self.assertLess(time.monotonic() - started, 15)  # hang guard: 1 s of running time, then the group's kill

    def test_a_stall_does_not_read_as_a_hang(self):
        # 2 s of the command's 2.5 s are this process frozen: 0.5 s of running time against a 1.5 s guard. Wall
        # time alone would trip it.
        freezer = freeze_this_process(2)
        done = busy_host.run(["sleep", "2.5"], hang_guard=1.5, capture_output=True, text=True)
        freezer.wait(timeout=30)  # hang guard: the freezer ends 2.3 s after it starts
        self.assertEqual(done.returncode, 0)

    def test_input_and_output_pass_through(self):
        done = busy_host.run(["cat"], hang_guard=10, input="a\n" * 50000, capture_output=True, text=True)
        self.assertEqual((done.returncode, len(done.stdout)), (0, 100000))

    def test_timeout_is_refused(self):
        with self.assertRaises(TypeError):
            busy_host.run(["true"], hang_guard=1, timeout=1)


if __name__ == "__main__":
    unittest.main()
