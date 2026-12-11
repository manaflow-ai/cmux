#!/usr/bin/env python3
"""ci/run started by a python3 older than 3.11 re-execs under a newer one, or stops at once saying so.

A CI Mac whose python3 was /usr/bin/python3 3.9 failed every named step with `ModuleNotFoundError: tomllib`
in scripts/ci/ci_steps.py (2026-12-10).
These cases fake the old version, so they run on any host.
"""

from __future__ import annotations

import importlib.machinery
import importlib.util
import io
import os
import stat
import tempfile
import unittest
from contextlib import redirect_stderr
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def load_ci_run():
    loader = importlib.machinery.SourceFileLoader("ci_run_entry", str(ROOT / "ci" / "run"))
    spec = importlib.util.spec_from_loader("ci_run_entry", loader)
    module = importlib.util.module_from_spec(spec)
    loader.exec_module(module)
    return module


def executable(folder: Path, name: str) -> Path:
    path = folder / name
    path.write_text("#!/bin/sh\n")
    path.chmod(path.stat().st_mode | stat.S_IXUSR)
    return path


class CiRunPython(unittest.TestCase):
    def setUp(self):
        self.ci_run = load_ci_run()
        self.ci_run.EXTRA_DIRS = ()
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.bin = Path(self.tmp.name)

    def test_new_enough_python_runs_in_place(self):
        calls = []
        self.ci_run.ensure_python((3, 11), execv=lambda *a: calls.append(a), environ={"PATH": str(self.bin)})
        self.assertEqual(calls, [])

    def test_old_python_reexecs_under_a_newer_one_on_path(self):
        executable(self.bin, "python3")
        newer = executable(self.bin, "python3.13")
        calls, environ = [], {"PATH": str(self.bin)}
        self.ci_run.ensure_python((3, 9), execv=lambda exe, argv: calls.append((exe, argv)), environ=environ)
        self.assertEqual(len(calls), 1)
        exe, argv = calls[0]
        self.assertEqual(exe, str(newer))
        self.assertEqual(argv[0], str(newer))
        self.assertTrue(any(a.endswith(os.path.join("ci", "run")) for a in argv[1:]))
        self.assertEqual(environ.get(self.ci_run.LOOP_GUARD), "1")

    def test_old_python_with_none_newer_stops_with_a_clear_message(self):
        executable(self.bin, "python3")
        err = io.StringIO()
        with redirect_stderr(err), self.assertRaises(SystemExit) as stop:
            self.ci_run.ensure_python((3, 9), execv=lambda *a: self.fail("exec'd"), environ={"PATH": str(self.bin)})
        self.assertEqual(stop.exception.code, 2)
        self.assertIn("needs Python 3.11 or newer", err.getvalue())
        self.assertIn("this is 3.9", err.getvalue())

    def test_reexec_never_loops(self):
        executable(self.bin, "python3.13")
        environ = {"PATH": str(self.bin), self.ci_run.LOOP_GUARD: "1"}
        with redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
            self.ci_run.ensure_python((3, 9), execv=lambda *a: self.fail("exec'd twice"), environ=environ)


if __name__ == "__main__":
    unittest.main()
