#!/usr/bin/env python3
"""Unit tests for overlapping tool installs with independent steps in ci_steps.run_job (Wave 37)."""
from __future__ import annotations

import io
import shlex
import sys
import tempfile
import unittest
from pathlib import Path

CI = Path(__file__).resolve().parents[1] / "scripts" / "ci"
sys.path.insert(0, str(CI))
import ci_steps  # noqa: E402


class CiStepsToolOverlapTests(unittest.TestCase):
    def test_independent_step_overlaps_tool_install_and_dependent_step_waits(self) -> None:
        # Deterministic 2-way barrier: `tool (slowtool)` waits for `indep` to start before finishing,
        # proving `indep` ran concurrently with the tool download instead of blocking behind it,
        # while `dep` waits for `tool (slowtool)` to write its marker before running.
        with tempfile.TemporaryDirectory(prefix="cisteps-tool-ovl-") as td:
            root = Path(td)
            bdir = root / "barrier"
            bdir.mkdir()
            indep_started = bdir / "indep.started"
            tool_done = bdir / "tool.done"
            dep_saw_tool = bdir / "dep.ok"

            tool_script = root / "tool.py"
            tool_script.write_text(
                f"""import pathlib, time
p = pathlib.Path({str(indep_started)!r})
dl = time.monotonic() + 8.0
while not p.exists() and time.monotonic() < dl:
    time.sleep(0.02)
assert p.exists(), "indep did not start concurrently with tool"
pathlib.Path({str(tool_done)!r}).write_text("ready", encoding="utf-8")
""",
                encoding="utf-8",
            )
            indep_script = root / "indep.py"
            indep_script.write_text(
                f'import pathlib; pathlib.Path({str(indep_started)!r}).write_text("1", encoding="utf-8")\n',
                encoding="utf-8",
            )
            dep_script = root / "dep.py"
            dep_script.write_text(
                f'import pathlib; assert pathlib.Path({str(tool_done)!r}).exists(), "tool not ready"; '
                f'pathlib.Path({str(dep_saw_tool)!r}).write_text("ok", encoding="utf-8")\n',
                encoding="utf-8",
            )

            py = shlex.quote(sys.executable)
            s_indep = ci_steps.Step(name="indep", job="linux", run=f"{py} {shlex.quote(str(indep_script))}", timeout=30)
            s_dep = ci_steps.Step(
                name="dep", job="linux", run=f"{py} {shlex.quote(str(dep_script))}", needs=("slowtool",), timeout=30
            )
            table = ci_steps.Table(
                jobs={"linux": "ubuntu"},
                steps={"indep": s_indep, "dep": s_dep},
                tools={"slowtool": f"{py} {shlex.quote(str(tool_script))}"},
                setup={},
            )
            buf = io.StringIO()
            rc = ci_steps.run_job(table, "linux", None, out=buf, workers=2, root=root)
            self.assertEqual(rc, 0, buf.getvalue())
            self.assertTrue(indep_started.is_file())
            self.assertTrue(tool_done.is_file())
            self.assertTrue(dep_saw_tool.is_file())

    def test_failed_tool_skips_dependent_step_and_fails_job(self) -> None:
        with tempfile.TemporaryDirectory(prefix="cisteps-tool-fail-") as td:
            root = Path(td)
            dep_ran = root / "dep.ran"
            indep_ran = root / "indep.ran"
            indep_script = root / "indep.py"
            indep_script.write_text(
                f'import pathlib; pathlib.Path({str(indep_ran)!r}).write_text("1", encoding="utf-8")\n',
                encoding="utf-8",
            )
            dep_script = root / "dep.py"
            dep_script.write_text(
                f'import pathlib; pathlib.Path({str(dep_ran)!r}).write_text("1", encoding="utf-8")\n',
                encoding="utf-8",
            )
            py = shlex.quote(sys.executable)
            s_indep = ci_steps.Step(name="indep", job="linux", run=f"{py} {shlex.quote(str(indep_script))}", timeout=30)
            s_dep = ci_steps.Step(
                name="dep", job="linux", run=f"{py} {shlex.quote(str(dep_script))}", needs=("badtool",), timeout=30
            )
            table = ci_steps.Table(
                jobs={"linux": "ubuntu"},
                steps={"indep": s_indep, "dep": s_dep},
                tools={"badtool": "exit 1"},
                setup={},
            )
            buf = io.StringIO()
            rc = ci_steps.run_job(table, "linux", None, out=buf, workers=2, root=root)
            self.assertNotEqual(rc, 0, buf.getvalue())
            self.assertTrue(indep_ran.is_file())
            self.assertFalse(dep_ran.is_file())
            self.assertIn("tool (badtool) did not complete", buf.getvalue())


if __name__ == "__main__":
    unittest.main()
