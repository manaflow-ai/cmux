#!/usr/bin/env python3
"""ts-check: a typecheck the host killed runs once more, alone, and a kill is never judged as new type errors.

cmux#78485 run 48714129846 (2026-12-11, job 149752774419): webviews' `bun run typecheck` on a 4x8 Namespace runner
printed "Linting could not start" with tsgolint SIGKILLed (node: `signal: 'SIGKILL'`) and no type error; the base
typechecked green, so the step failed with "2 error line(s) the base does not have". The rerun passed.
Run: python3 cmux/tests/test_ts_check_kill_retry.py -v
"""
from __future__ import annotations

import contextlib
import io
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
# Imported by name, never loaded by path (tests/test_script_module_loads.py).
if str(ROOT / "scripts/ci") not in sys.path:
    sys.path.insert(0, str(ROOT / "scripts/ci"))
import cmux_next_fast_gates as gates  # noqa: E402

KILLED = ("error: Linting could not start\nError running tsgolint: \"exit status: exit status: 1\"\n"
          "  signal: 'SIGKILL',\nerror: script \"typecheck\" exited with code 1\n")



_GIT_ENV_ON = False
_GIT_ENV_PATCH = None


def setUpModule():
    global _GIT_ENV_ON, _GIT_ENV_PATCH
    if _GIT_ENV_ON:
        return
    _GIT_ENV_PATCH = mock.patch.dict(os.environ, {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"})
    _GIT_ENV_PATCH.start()
    _GIT_ENV_ON = True


def tearDownModule():
    global _GIT_ENV_ON, _GIT_ENV_PATCH
    if not _GIT_ENV_ON:
        return
    if _GIT_ENV_PATCH is not None:
        _GIT_ENV_PATCH.stop()
        _GIT_ENV_PATCH = None
    _GIT_ENV_ON = False


class TsCheckKillRetry(unittest.TestCase):
    def test_a_kill_is_told_from_a_type_error(self):
        self.assertTrue(gates.ts_killed(1, KILLED))
        self.assertTrue(gates.ts_killed(137, ""))
        self.assertFalse(gates.ts_killed(2, "src/a.ts(3,5): error TS2322: x"))
        self.assertFalse(gates.ts_killed(124, KILLED))
        self.assertFalse(gates.ts_killed(0, KILLED))
        self.assertEqual(gates.ts_judge("webviews", (1, KILLED), (0, ""))[0], "fail")
        self.assertIn("killed", gates.ts_judge("webviews", (1, KILLED), (0, ""))[1])

    def _repo(self, tmp: str) -> str:
        git = lambda *a: subprocess.run(["git", "-C", tmp, "-c", "core.hooksPath=/dev/null", *a],
                                        check=True, capture_output=True, text=True)
        git("init", "-q")
        git("config", "user.email", "t@t")
        git("config", "user.name", "t")
        (Path(tmp) / "mux").mkdir()
        (Path(tmp) / "mux/package.json").write_text("{}", encoding="utf-8")
        (Path(tmp) / "mux/killed").write_text(KILLED, encoding="utf-8")
        git("add", "-A")
        git("commit", "-qm", "base")
        return git("rev-parse", "HEAD").stdout.strip()

    def test_killed_once_reruns_alone_and_passes(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = self._repo(tmp)
            spec = gates.TS_WORKSPACES["mux"]
            once = {"mux": (spec[0], ("true",), "if [ ! -e ran ]; then touch ran; cat killed; exit 1; fi", ())}
            with mock.patch.dict(gates.TS_WORKSPACES, once):
                self.assertEqual(gates.main(["ts-check", "--workspaces", "mux", "--base", base, "--repo", tmp]), 0)

    def test_killed_twice_fails_as_a_kill_and_skips_the_base(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = self._repo(tmp)
            spec = gates.TS_WORKSPACES["mux"]
            always = {"mux": (spec[0], ("true",), "echo run >> runs; cat killed; exit 1", ())}
            out = io.StringIO()
            with mock.patch.dict(gates.TS_WORKSPACES, always), contextlib.redirect_stdout(out):
                self.assertEqual(gates.main(["ts-check", "--workspaces", "mux", "--base", base, "--repo", tmp]), 1)
            self.assertIn("the host killed a tool twice", out.getvalue())
            self.assertNotIn("the base does not have", out.getvalue())
            self.assertEqual((Path(tmp) / "mux/runs").read_text().count("run"), 2, "one retry, no base run")


if __name__ == "__main__":
    unittest.main()
