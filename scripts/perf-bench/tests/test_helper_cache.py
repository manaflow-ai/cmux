#!/usr/bin/env python3
"""The shared benchhelper cache may be reclaimed during a long measurement.

The helper is compiled again before the next helper call, so a cache sweep does
not turn later launch, terminate, or display rows into a session failure.
Run: python3 -I scripts/perf-bench/tests/test_helper_cache.py
"""
import os
import subprocess
import sys
import tempfile
import types
import unittest
from pathlib import Path

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, ".."))
_PROCS_STUB = None
try:
    import procs  # noqa: F401
except (ImportError, OSError):
    _PROCS_STUB = sys.modules["procs"] = types.ModuleType("procs")
try:
    import xbench  # noqa: E402
finally:
    if _PROCS_STUB is not None and sys.modules.get("procs") is _PROCS_STUB:
        del sys.modules["procs"]


class HelperCache(unittest.TestCase):
    def test_rebuilds_after_shared_cache_reclamation(self):
        with tempfile.TemporaryDirectory() as folder:
            real_run = xbench.subprocess.run
            compiles = []

            def run(argv, **kwargs):
                if argv[:2] == ["xcrun", "swiftc"]:
                    output = Path(argv[argv.index("-o") + 1])
                    output.write_text("#!/bin/sh" + chr(10) + "printf '%s" + chr(92) + "n' '{}'" + chr(10))
                    output.chmod(0o700)
                    compiles.append(output)
                    return subprocess.CompletedProcess(argv, 0)
                return real_run(argv, **kwargs)

            xbench.subprocess.run = run
            self.addCleanup(setattr, xbench.subprocess, "run", real_run)
            helper = xbench.Helper(folder)
            self.assertEqual(len(compiles), 1)
            os.unlink(helper.path)

            result = helper.run("displays")
            self.assertEqual(result.returncode, 0)
            self.assertEqual(result.stdout.strip(), "{}")
            self.assertEqual(len(compiles), 2)
            self.assertTrue(os.access(helper.path, os.X_OK))

    def test_wait_window_rebuilds_before_starting_the_watcher(self):
        with tempfile.TemporaryDirectory() as folder:
            real_run = xbench.subprocess.run
            compiles = []

            def run(argv, **kwargs):
                if argv[:2] == ["xcrun", "swiftc"]:
                    output = Path(argv[argv.index("-o") + 1])
                    output.write_text("#!/bin/sh" + chr(10) + "printf 'window 1 2 3" + chr(92) + "n'" + chr(10))
                    output.chmod(0o700)
                    compiles.append(output)
                    return subprocess.CompletedProcess(argv, 0)
                return real_run(argv, **kwargs)

            xbench.subprocess.run = run
            self.addCleanup(setattr, xbench.subprocess, "run", real_run)
            helper = xbench.Helper(folder)
            os.unlink(helper.path)

            watch = helper.wait_window("/tmp/app", 1)
            stdout, _ = watch.communicate(timeout=5)
            self.assertEqual(stdout.strip(), "window 1 2 3")
            self.assertEqual(len(compiles), 2)


if __name__ == "__main__":
    unittest.main()
