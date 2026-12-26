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
from subprocess import CompletedProcess
from unittest.mock import patch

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


class AppBuildFailure(unittest.TestCase):
    # The live script can print dozens of errors followed by hundreds of log lines.
    # Retain the first actual Swift diagnostic, even with a long source path, through the
    # outer history truncation. Progress output on stdout may follow all stderr.
    SWIFT_ERROR = "View.swift:42:9: error: cannot find value"
    STDERR = WARN * 10 + "/nested" * 60 + "/" + SWIFT_ERROR + "\n" + WARN * 200

    def run_build(self, builder, code=1, stdout="", stderr=None):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            p = {"cache": root, "checkout": root, "build": root, "dd_debug": root}
            result = CompletedProcess([], code, stdout=stdout, stderr=self.STDERR if stderr is None else stderr)
            with patch.object(loop, "build_env", return_value={}), \
                    patch.object(loop, "low_priority", side_effect=lambda argv, _: argv), \
                    patch.object(loop, "run_marked", return_value=(result, [])):
                with self.assertRaises(RuntimeError) as cm:
                    builder(p, {"slot": "a"})
            return loop.failure_text(str(cm.exception))

    def test_live_build_keeps_first_swift_error_and_exit(self):
        err = self.run_build(loop.live_build_run, stdout=WARN * 40)
        self.assertTrue(err.startswith("live code build failed:"), err)
        self.assertIn("exited 1", err)
        self.assertIn(self.SWIFT_ERROR, err)
        self.assertLessEqual(len(err), loop.FAILURE_CHARS)

    def test_debug_build_keeps_first_swift_error_and_exit(self):
        err = self.run_build(loop.debug_build)
        self.assertTrue(err.startswith("Debug build failed:"), err)
        self.assertIn("exited 1", err)
        self.assertIn(self.SWIFT_ERROR, err)
        self.assertLessEqual(len(err), loop.FAILURE_CHARS)

    def test_debug_keeps_prefixed_errors_among_unrelated_output(self):
        diagnostic = "xcodebuild: error: code signing identity missing"
        err = self.run_build(loop.debug_build, stderr=diagnostic + "\n" + WARN * 200)
        self.assertIn(diagnostic, err)

    def test_direct_signal_exit_survives(self):
        err = self.run_build(loop.live_build_run, code=-9)
        self.assertIn("signal 9", err)

    def test_cargo_signal_exit_without_stderr_survives(self):
        result = CompletedProcess([], -9, stdout="", stderr="")
        with patch.object(loop, "git", return_value="a" * 40), \
                patch.object(loop, "budget_profile"), \
                patch.object(loop, "build_env", return_value={}), \
                patch.object(loop, "jobs", return_value=1), \
                patch.object(loop, "low_priority", side_effect=lambda argv, _: argv), \
                patch.object(loop, "run", return_value=result):
            with self.assertRaises(RuntimeError) as cm:
                loop.cargo_build({"checkout": Path(".")}, {}, force=True)
        self.assertTrue(str(cm.exception).startswith("cargo build exited -9"))
        self.assertIn("signal 9", str(cm.exception))


if __name__ == "__main__":
    unittest.main()
