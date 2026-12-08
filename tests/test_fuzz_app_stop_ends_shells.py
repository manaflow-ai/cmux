#!/usr/bin/env python3
"""Stopping the fuzz harness's app also ends the shells it left in the session's sandbox.

The app's pty shells are session leaders of their own, so SIGKILLing the app (stop, stop_all)
left them reparented to init with their ttys revoked; on build Macs, 2026-11-29, 9 of them
(cwd /private/tmp/cmux-fuzz-home-fuzz) spun at 99% CPU. end_processes_in ends this user's
processes working in the sandbox (a 0700 directory of ours alone) and nothing else.
"""

from __future__ import annotations

import os
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "dogfood" / "fuzz"))

from cmuxfuzz.app import AppSession, end_processes_in  # noqa: E402


def gone(proc: subprocess.Popen, timeout: float = 5.0) -> bool:
    try:
        proc.wait(timeout=timeout)
        return True
    except subprocess.TimeoutExpired:
        return False


class FuzzAppStopEndsShells(unittest.TestCase):
    def setUp(self) -> None:
        self.base = Path(tempfile.mkdtemp())
        self.sandbox = self.base / "cmux-fuzz-home-test"
        self.sandbox.mkdir(mode=0o700)
        (self.sandbox / "nested").mkdir()
        self.elsewhere = self.base / "elsewhere"
        self.elsewhere.mkdir()
        self.procs: list[subprocess.Popen] = []

    def tearDown(self) -> None:
        for proc in self.procs:
            if proc.poll() is None:
                proc.kill()
                proc.wait()
        subprocess.run(["rm", "-rf", "--", str(self.base)], check=False)

    def spawn(self, cwd: Path) -> subprocess.Popen:
        # A session leader of its own, as the app's pty shells are.
        proc = subprocess.Popen(["sleep", "300"], cwd=str(cwd), start_new_session=True)
        self.procs.append(proc)
        return proc

    def wait_cwd(self, *procs: subprocess.Popen) -> None:
        # The child's cwd is set before exec; give it that moment.
        time.sleep(0.2)

    def test_ends_processes_working_in_the_sandbox_only(self) -> None:
        shell = self.spawn(self.sandbox)
        nested = self.spawn(self.sandbox / "nested")
        bystander = self.spawn(self.elsewhere)
        self.wait_cwd()
        ended = end_processes_in(self.sandbox)
        self.assertIn(shell.pid, ended)
        self.assertIn(nested.pid, ended)
        self.assertNotIn(bystander.pid, ended)
        self.assertTrue(gone(shell))
        self.assertTrue(gone(nested))
        self.assertIsNone(bystander.poll())

    def test_a_sibling_directory_with_the_same_prefix_is_not_the_sandbox(self) -> None:
        sibling = self.base / "cmux-fuzz-home-test-2"
        sibling.mkdir()
        other = self.spawn(sibling)
        self.wait_cwd()
        self.assertNotIn(other.pid, end_processes_in(self.sandbox))
        self.assertIsNone(other.poll())

    def test_stop_ends_the_shells_the_app_left(self) -> None:
        session = AppSession.__new__(AppSession)
        session.sandbox = self.sandbox
        session._proc = None
        session.pid = None
        session.dismiss_reporters = lambda: None
        shell = self.spawn(self.sandbox)
        bystander = self.spawn(self.elsewhere)
        self.wait_cwd()
        session.stop()
        self.assertTrue(gone(shell))
        self.assertIsNone(bystander.poll())


if __name__ == "__main__":
    unittest.main()
