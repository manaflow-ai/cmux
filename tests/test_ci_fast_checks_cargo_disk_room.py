#!/usr/bin/env python3
"""scripts/ci/cargo-disk-room.py prunes cargo's target dir when the disk is short (runs 47678376512, 47680304968)."""
from __future__ import annotations

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "ci" / "cargo-disk-room.py"
WORKFLOW = ROOT / ".github" / "workflows" / "fast-checks.yml"


class CargoDiskRoom(unittest.TestCase):
    def run_script(self, want, hard):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        target = Path(tmp.name) / "target"
        (target / "debug" / "incremental").mkdir(parents=True)
        (target / "debug" / "incremental" / "a").write_text("x")
        (target / "debug" / "deps").mkdir()
        (target / "debug" / "deps" / "b").write_text("x")
        env = {**os.environ, "CARGO_TARGET_DIR": str(target), "CARGO_DISK_ROOM_GIB": str(want),
               "CARGO_DISK_ROOM_HARD_GIB": str(hard)}
        done = subprocess.run(["python3", "-I", str(SCRIPT)], env=env, capture_output=True, text=True)
        self.assertEqual(done.returncode, 0, done.stderr)
        return target, done.stdout

    def test_plenty_of_room_prunes_nothing(self):
        target, out = self.run_script(0, 0)
        self.assertTrue((target / "debug" / "incremental" / "a").exists())
        self.assertIn("nothing pruned", out)

    def test_short_prunes_incremental_only(self):
        target, out = self.run_script(10**9, 0)
        self.assertFalse((target / "debug" / "incremental").exists())
        self.assertTrue((target / "debug" / "deps" / "b").exists())
        self.assertIn("pruned incremental", out)

    def test_very_short_removes_the_target_dir(self):
        target, out = self.run_script(10**9, 10**9)
        self.assertFalse(target.exists())
        self.assertIn("pruned whole target dir", out)

    def test_workflow_runs_it_and_turns_incremental_off(self):
        text = WORKFLOW.read_text()
        self.assertIn("scripts/ci/cargo-disk-room.py", text)
        self.assertIn("env.setdefault('CARGO_INCREMENTAL', '0')", text)


if __name__ == "__main__":
    unittest.main()
