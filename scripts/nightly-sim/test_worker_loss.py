#!/usr/bin/env python3
"""Exercise the actual nightly background build supervisor with a killed worker."""
from __future__ import annotations

import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time
import unittest

SCRIPT = Path(__file__).resolve().parents[2] / "scripts/ci/background_build.py"


class WorkerLoss(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="cmux-worker-loss-")
        self.addCleanup(self.tmp.cleanup)
        self.state = Path(self.tmp.name) / "state"

    def call(self, command, *args):
        return subprocess.run(
            [sys.executable, str(SCRIPT), command, "--state", str(self.state), "worker", *args],
            stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=8,
        )

    def start(self, code, *args):
        started = self.call("start", "--", sys.executable, "-c", code, *args)
        self.assertEqual(started.returncode, 0, started.stdout + started.stderr)

    def test_completed_work_joins(self):
        self.start("print('fixture complete')")
        joined = self.call("join", "--timeout", "3")
        self.assertEqual(joined.returncode, 0, joined.stdout + joined.stderr)
        self.assertEqual((self.state / "worker.status").read_text().strip(), "0")

    def test_nonzero_child_is_not_success(self):
        self.start("raise SystemExit(17)")
        joined = self.call("join", "--timeout", "3")
        self.assertNotEqual(joined.returncode, 0, joined.stdout)
        self.assertEqual((self.state / "worker.status").read_text().strip(), "17")

    def test_killed_group_has_no_success_receipt(self):
        ready = Path(self.tmp.name) / "ready"
        self.start("import pathlib, sys, time; pathlib.Path(sys.argv[1]).touch(); time.sleep(30)", str(ready))
        pid = int((self.state / "worker.pid").read_text())
        # Only the group started by this fixture, never a process discovered on the host.
        try:
            deadline = time.monotonic() + 3
            while not ready.exists() and time.monotonic() < deadline:
                time.sleep(0.02)
            self.assertTrue(ready.exists(), "child never reached the fault point")
        finally:
            os.killpg(pid, signal.SIGKILL)
        joined = self.call("join", "--timeout", "3")
        self.assertNotEqual(joined.returncode, 0, joined.stdout)
        self.assertIn("ended without a status", joined.stdout)
        self.assertFalse((self.state / "worker.status").exists())


if __name__ == "__main__":
    unittest.main()
