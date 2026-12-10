#!/usr/bin/env python3
"""bench_memory.launch falls back to a direct child when `open` starts no app process (a fleet step outside the
account's GUI launchd session: step 819e703d on cmux34, 2026-11-29), and records how it launched. A run that asks
for `open` (CMUX_BENCH_LAUNCH=open) keeps it and fails as before. Off macOS the libproc handles are stubs."""

from __future__ import annotations

import ctypes
import os
import plistlib
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
if sys.platform == "darwin":
    import bench_memory as bm  # noqa: E402
else:
    with mock.patch.object(ctypes, "CDLL", mock.MagicMock()):
        import bench_memory as bm  # noqa: E402


class OpenFallback(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.bundle = os.path.join(self.tmp.name, "cmux DEV.app")
        os.makedirs(os.path.join(self.bundle, "Contents", "MacOS"))
        with open(os.path.join(self.bundle, "Contents", "Info.plist"), "wb") as f:
            plistlib.dump({"CFBundleExecutable": "cmux DEV"}, f)
        self.binary = os.path.join(self.bundle, "Contents", "MacOS", "cmux DEV")
        self.table = []

    def tearDown(self):
        self.tmp.cleanup()

    def run_launch(self, env_mode=None):
        popen = mock.MagicMock()
        popen.side_effect = lambda *a, **k: (self.table.append((4242, 1, self.binary)), mock.MagicMock(pid=4242, poll=lambda: None))[1]
        env = {k: v for k, v in os.environ.items() if k != "CMUX_BENCH_LAUNCH"}
        if env_mode:
            env["CMUX_BENCH_LAUNCH"] = env_mode
        with mock.patch.dict(os.environ, env, clear=True), \
             mock.patch.object(bm, "OPEN_START_S", 20), \
             mock.patch.object(bm, "bundle_pids", return_value=set()), \
             mock.patch.object(bm, "end_leftovers"), mock.patch.object(bm, "clear_saved_state"), \
             mock.patch.object(bm, "is_shipped", return_value=False), \
             mock.patch.object(bm, "end_bundle"), \
             mock.patch.object(bm, "process_table", side_effect=lambda: list(self.table)), \
             mock.patch.object(bm, "control_socket", side_effect=lambda b, pid, dirs: "/tmp/s.sock" if pid else None), \
             mock.patch.object(bm.subprocess, "run") as run, \
             mock.patch.object(bm.subprocess, "Popen", popen), \
             mock.patch.object(bm.time, "sleep"), \
             mock.patch.object(bm.time, "monotonic", side_effect=iter(range(0, 10**6, 5)).__next__), \
             mock.patch.object(bm, "_direct_launch", False), mock.patch.object(bm, "_webkit_before", set()):
            got = bm.launch(self.bundle, {})
            return got, run, popen, bm._direct_launch, bm.launch_how

    def test_open_that_starts_nothing_falls_back_to_direct(self):
        (pid, sock, _), run, popen, direct, how = self.run_launch()
        self.assertEqual(run.call_args[0][0][0], "open")
        self.assertEqual(popen.call_args[0][0], [self.binary])
        self.assertEqual((pid, sock, direct, how), (4242, "/tmp/s.sock", True, "direct-after-open"))

    def test_open_that_starts_the_app_stays_open(self):
        self.table.append((4343, 1, self.binary))  # `open` started it
        (pid, _, _), _, popen, direct, how = self.run_launch()
        popen.assert_not_called()
        self.assertEqual((pid, direct, how), (4343, False, "open"))

    def test_a_run_that_asks_for_open_does_not_fall_back(self):
        with self.assertRaises(SystemExit):
            self.run_launch("open")

    def test_direct_asked_is_direct(self):
        (_, _, _), run, popen, direct, how = self.run_launch("direct")
        run.assert_not_called()
        self.assertEqual((direct, how), (True, "direct"))


if __name__ == "__main__":
    unittest.main()
