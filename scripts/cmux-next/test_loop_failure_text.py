#!/usr/bin/env python3
"""loop.py: a failed keep-warm rebuild's error keeps its exit line and first compiler error, not only the tail.

A slot Mac, 2026-12-14: 40 failed keep-warm rebuilds logged a cargo error cut to its last 2000 chars, a page of
"warning: unnecessary qualification" with neither "cargo build exited N" nor the error that failed the build.
Run: python3 scripts/cmux-next/test_loop_failure_text.py
"""
import importlib.util
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("cmux_next_loop", HERE / "loop.py")
loop = importlib.util.module_from_spec(spec)
spec.loader.exec_module(loop)

WARN = "warning: unnecessary qualification\n   --> crates/x/src/lib.rs:1:1\n    |\n"
FIRST = "error[E0599]: no method named `frobnicate` found for struct `Pane`"
WHERE = "crates/cmux-tui-core/src/pane.rs:42:9"
LAST = "error: could not compile `cmux-tui-core`"
STDERR = WARN * 40 + f"{FIRST}\n  --> {WHERE}\n" + WARN * 200 + LAST + "\n"


class CargoJobError(unittest.TestCase):
    """The daemons' cargo build fails beside the app build; CargoJob.error is what keep-warm.log records."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.saved = loop.cargo_build

        def failing(p, state):
            raise RuntimeError(f"cargo build exited 101: {STDERR}")
        loop.cargo_build = failing
        job = loop.CargoJob({"cache": Path(self.tmp.name)}, {})
        job.thread.join(10)
        self.error = job.error

    def tearDown(self):
        loop.cargo_build = self.saved
        self.tmp.cleanup()

    def test_keeps_exit_line(self):
        self.assertTrue(self.error.startswith("cargo build exited 101"), self.error[:200])

    def test_keeps_first_error(self):
        self.assertIn(FIRST, self.error)
        self.assertIn(WHERE, self.error)

    def test_keeps_tail_within_limit(self):
        self.assertIn(LAST, self.error)
        self.assertLessEqual(len(self.error), 2000)


class RunError(unittest.TestCase):
    """run(check=True) of a failing command: its RuntimeError names the first error too."""

    def test_names_first_error(self):
        prog = f"import sys; sys.stderr.write({STDERR!r}); sys.exit(101)"
        with self.assertRaises(RuntimeError) as cm:
            loop.run([sys.executable, "-c", prog])
        msg = str(cm.exception)
        self.assertIn("exited 101", msg)
        self.assertIn(FIRST, msg)
        self.assertIn(LAST, msg)


class ShortText(unittest.TestCase):
    def test_short_text_unchanged(self):
        job_err = "live code build failed: seed"
        self.assertEqual(loop.failure_text(job_err), job_err)
        self.assertLessEqual(len(loop.failure_text("x" * 50000, 300)), 300)


if __name__ == "__main__":
    unittest.main()
