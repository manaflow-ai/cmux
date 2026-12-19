"""`hot-verify.py look --readback` shoots an app as it ships, with no change put in.

2026-11-29: cmux#64286 (pinned workspace rows show their pin) merged on a stuck-check override before its
cmux/ui-proof look ran, and the fleet then dropped its look as merged ("gate look: #64286 merged", step 39530b30).
A look at NIGHTLY's own commit has no layer and no build, so command_look returned "nothing to look at" with no
shot: no merged change could be read back on screen. --readback (scripts/measure/nightly-look.sh) takes that path.

    python3 tests/test_hot_verify_readback_look.py
"""
from __future__ import annotations

import os
import sys
import importlib.util
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
# tests/script_module.py, loaded by path: one module object per script file across test files.
_script_module_spec = importlib.util.spec_from_file_location(
    "_script_module", __import__("pathlib").Path(__file__).resolve().parents[1] / "tests" / "script_module.py")
_script_module = importlib.util.module_from_spec(_script_module_spec)
_script_module_spec.loader.exec_module(_script_module)
hv = _script_module.load(ROOT / "scripts/cmux-next/hot-verify.py", "hot_verify_readback")

HEAD = "d" * 40


class Readback(unittest.TestCase):
    def run_look(self, planned: dict, readback: bool):
        with tempfile.TemporaryDirectory() as tmp:
            args = SimpleNamespace(out=tmp, repo=str(ROOT), side="t", app="/x.app", source=f"sha:{HEAD}", pr=None,
                                   head_app=None, readback=readback, watch=False)
            looked = mock.Mock(return_value=hv.EXIT_LOOKED)
            with mock.patch.object(hv, "real_app", return_value=Path("/x.app")), \
                    mock.patch.object(hv, "app_info", return_value={"commit": HEAD}), \
                    mock.patch.object(hv, "plan", return_value=planned), \
                    mock.patch.object(hv, "look", looked), \
                    mock.patch.object(hv.sys, "platform", "darwin"), \
                    mock.patch.object(hv, "marker", return_value="m"), \
                    mock.patch.object(hv, "Side", return_value=mock.Mock(stop=lambda: [])), \
                    mock.patch.object(hv, "finish", side_effect=lambda out, r, p, b, code: code):
                try:
                    code = hv.command_look(args)
                except hv.Usage:
                    code = "usage"
            return code, looked.called

    def test_no_change_without_readback_shoots_nothing(self):
        code, looked = self.run_look({"head": HEAD, "layers": [], "needs_build": False, "build": [], "notes": [], "source": "sha"},
                                     readback=False)
        self.assertEqual((code, looked), (hv.EXIT_LOOKED, False))

    def test_readback_shoots_the_app_as_it_ships(self):
        _, looked = self.run_look({"head": HEAD, "layers": [], "needs_build": False, "build": [], "notes": [], "source": "sha"},
                                  readback=True)
        self.assertTrue(looked)

    def test_readback_refuses_a_change(self):
        code, looked = self.run_look({"head": HEAD, "layers": ["web"], "needs_build": False, "build": [],
                                      "notes": [], "source": "sha"}, readback=True)
        self.assertFalse(looked)
        self.assertNotEqual(code, hv.EXIT_LOOKED)


if __name__ == "__main__":
    unittest.main()
