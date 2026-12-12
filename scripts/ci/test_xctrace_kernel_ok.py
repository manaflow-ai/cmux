#!/usr/bin/env python3
"""xctrace-kernel-ok.sh keeps kernel-sampling Time Profiler recordings off the macOS releases that hung
under them (macOS 26.5.2, 2026-12-11) and allows them on 26.7 and later."""
from __future__ import annotations

import os
import subprocess
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent / "xctrace-kernel-ok.sh"


def run(version: str, **env: str) -> subprocess.CompletedProcess:
    full = {k: v for k, v in os.environ.items() if k != "CMUX_XCTRACE_KERNEL"}
    full.update(env)
    return subprocess.run(["bash", str(SCRIPT), version], capture_output=True, text=True, env=full, timeout=30)


class XctraceKernelOk(unittest.TestCase):
    def test_the_release_that_wedged_is_refused(self) -> None:
        done = run("26.5.2")
        self.assertEqual(done.returncode, 1)
        self.assertIn("26.5.2", done.stderr)

    def test_older_releases_are_refused(self) -> None:
        for version in ("26.6", "26", "15.7.1"):
            self.assertEqual(run(version).returncode, 1, version)

    def test_releases_that_ran_it_clean_are_allowed(self) -> None:
        for version in ("26.7", "26.7.1", "27.0", "27.0.1", "28.1"):
            self.assertEqual(run(version).returncode, 0, version)

    def test_unreadable_version_is_refused(self) -> None:
        self.assertEqual(run("unknown").returncode, 1)

    def test_overrides(self) -> None:
        self.assertEqual(run("26.5.2", CMUX_XCTRACE_KERNEL="1").returncode, 0)
        self.assertEqual(run("27.0", CMUX_XCTRACE_KERNEL="0").returncode, 1)


if __name__ == "__main__":
    unittest.main()
