#!/usr/bin/env python3
"""refuse_stray_processes.workspace_root: widen to _work on Actions runners, stay inside workspace elsewhere."""
from __future__ import annotations

import importlib.util
import os
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("refuse_stray_processes", ROOT / "scripts/ci/refuse_stray_processes.py")
MOD = importlib.util.module_from_spec(SPEC)
sys.modules["refuse_stray_processes"] = MOD
SPEC.loader.exec_module(MOD)


class WorkspaceRootTests(unittest.TestCase):
    def test_actions_runner_workspace_widens_to_work_dir(self):
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp) / "_work"
            ws = work / "cmux"
            ws.mkdir(parents=True)
            self.assertEqual(MOD.workspace_root(str(ws)), os.path.realpath(str(work)))
            self.assertEqual(MOD.workspace_root(str(ws) + "/"), os.path.realpath(str(work)))

    def test_standalone_workspace_stays_scoped_and_ignores_sibling_services(self):
        with tempfile.TemporaryDirectory() as tmp:
            vol = Path(tmp) / "runner-vol"
            ws = vol / "ws"
            sibling = vol / "rust-builder" / "src"
            ws.mkdir(parents=True)
            sibling.mkdir(parents=True)
            root = MOD.workspace_root(str(ws))
            self.assertEqual(root, os.path.realpath(str(ws)))

            P = MOD.Proc
            table = {
                1: P(0, "launchd", False, "/"),
                100: P(1, "bash step.sh", True, str(ws)),
                200: P(100, "python3 refuse_stray_processes.py", True, str(ws)),
                300: P(1, "cargo build -p acpmux", False, os.path.realpath(str(sibling))),
                400: P(1, "detached-helper", False, os.path.realpath(str(ws / "build"))),
                500: P(1, "tracked-helper", True, os.path.realpath(str(sibling))),
            }
            self.assertEqual(MOD.strays(table, 200, [root]), [400, 500])


if __name__ == "__main__":
    unittest.main()
