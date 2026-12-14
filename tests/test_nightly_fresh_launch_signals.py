#!/usr/bin/env python3
"""nightly-fresh-launch runs its cleanup when a caller's timeout or a closed ssh signals it.

A run killed by SIGTERM or SIGHUP skipped every finally block: the app copy it launched kept running under
launchd and its /tmp/cmux-nfl-* root stayed (a fleet mini, 2026-12-09..12-13, three copies, 38 processes).
exit_on_signals turns those signals into SystemExit so each round's finally stops its app and deletes its root.
"""
from __future__ import annotations

import os
import signal
import subprocess
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path

NFL = Path(__file__).resolve().parents[1] / "scripts" / "measure" / "nightly-fresh-launch.py"


class SignalsRunFinally(unittest.TestCase):
    def run_until_signal(self, signum: int) -> tuple[int, bool]:
        with tempfile.TemporaryDirectory() as raw:
            marker = Path(raw) / "cleaned"
            code = textwrap.dedent(f"""
                import importlib.util, os, signal, sys, time
                spec = importlib.util.spec_from_file_location("nfl_under_test", {str(NFL)!r})
                mod = importlib.util.module_from_spec(spec)
                spec.loader.exec_module(mod)
                mod.exit_on_signals()
                try:
                    os.kill(os.getpid(), {int(signum)})
                    time.sleep(5)
                finally:
                    open({str(marker)!r}, "w").close()
            """)
            done = subprocess.run([sys.executable, "-c", code], capture_output=True, timeout=30)
            return done.returncode, marker.exists()

    def test_sigterm_runs_the_finally_block(self) -> None:
        code, cleaned = self.run_until_signal(signal.SIGTERM)
        self.assertTrue(cleaned)
        self.assertEqual(code, 128 + signal.SIGTERM)

    def test_sighup_runs_the_finally_block(self) -> None:
        code, cleaned = self.run_until_signal(signal.SIGHUP)
        self.assertTrue(cleaned)
        self.assertEqual(code, 128 + signal.SIGHUP)


if __name__ == "__main__":
    unittest.main()
