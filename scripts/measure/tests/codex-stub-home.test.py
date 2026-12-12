#!/usr/bin/env python3
"""codex-stub-home.py pick-home: where a step's stub Codex lives.

A move reads the Codex transcript under $HOME/.codex/sessions (cloud-ts move-git.ts findTranscript), so the stub's
Codex goes in $HOME/.codex unless that folder holds a real login or config. The .sh scripts used to call any
auth.json or config.toml there a real one, so the stub's own files from an earlier run on the same user
(cmuxci-gui-01's home persists: runs 48453062037, 48533421420 wrote it) sent every later run to a scratch folder,
and the move failed "no codex transcript for session ... under /Users/cmuxci-gui-01" (run 48553792792).
The checks: an empty or missing ~/.codex and one holding only the stub's sign-in are taken; a real sign-in, a
config without the stub's sign-in, or an unreadable auth.json keep the scratch folder.
Run: python3 -I scripts/measure/tests/codex-stub-home.test.py
"""
import importlib.util
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
SCRIPT = HERE.parent / "codex-stub-home.py"
spec = importlib.util.spec_from_file_location("csh", SCRIPT)
csh = importlib.util.module_from_spec(spec)
spec.loader.exec_module(csh)


def pick(home: Path, work: Path) -> str:
    r = subprocess.run([sys.executable, "-I", str(SCRIPT), "pick-home", str(home), str(work)], capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    return r.stdout.strip()


class PickHome(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.home, self.work = self.tmp / "home", self.tmp / "work"
        self.home.mkdir()
        self.codex = self.home / ".codex"
        self.scratch = str(self.work / "codex-home")

    def test_no_codex_folder_is_taken(self):
        self.assertEqual(pick(self.home, self.work), str(self.codex))

    def test_the_stubs_own_files_from_an_earlier_run_are_taken(self):
        self.codex.mkdir()
        (self.codex / "auth.json").write_text(csh.auth_json())
        (self.codex / "config.toml").write_text('model_provider = "stub"\n')
        self.assertEqual(pick(self.home, self.work), str(self.codex))

    def test_a_real_sign_in_is_never_touched(self):
        self.codex.mkdir()
        (self.codex / "auth.json").write_text(json.dumps({"tokens": {"account_id": "acct_real"}}))
        self.assertEqual(pick(self.home, self.work), self.scratch)

    def test_a_config_without_the_stubs_sign_in_is_kept(self):
        self.codex.mkdir()
        (self.codex / "config.toml").write_text('model = "gpt-5"\n')
        self.assertEqual(pick(self.home, self.work), self.scratch)

    def test_an_unreadable_sign_in_is_kept(self):
        self.codex.mkdir()
        (self.codex / "auth.json").write_text("{not json")
        self.assertEqual(pick(self.home, self.work), self.scratch)


if __name__ == "__main__":
    unittest.main()
