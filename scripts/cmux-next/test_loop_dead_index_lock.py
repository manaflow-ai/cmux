#!/usr/bin/env python3
"""A slot's dead .git/index.lock (a git killed mid-write) is moved aside before the next git, so a lease does not fail.

2026-12-15, a fleet Mac: a 0-byte index.lock with no git process failed the next lease's checkout until a person
moved it.
Run: python3 scripts/cmux-next/test_loop_dead_index_lock.py
"""
import importlib.util
import os
import tempfile
import time
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("cmux_next_loop", HERE / "loop.py")
loop = importlib.util.module_from_spec(spec)
spec.loader.exec_module(loop)


def checkout_with_lock(d: str, age_s: float) -> tuple[Path, Path]:
    co = Path(d) / "slot-a"
    (co / ".git").mkdir(parents=True)
    lock = co / ".git" / "index.lock"
    lock.write_bytes(b"")
    old = time.time() - age_s
    os.utime(lock, (old, old))
    return co, lock


class DeadIndexLock(unittest.TestCase):
    def test_an_old_lock_nobody_holds_is_moved_aside(self):
        with tempfile.TemporaryDirectory() as d:
            co, lock = checkout_with_lock(d, 600)
            aside = loop.clear_dead_index_lock(co, is_open=lambda _p: False)
            self.assertFalse(lock.exists())
            self.assertTrue(aside and aside.exists())

    def test_a_held_or_fresh_lock_stays(self):
        with tempfile.TemporaryDirectory() as d:
            co, lock = checkout_with_lock(d, 600)
            self.assertIsNone(loop.clear_dead_index_lock(co, is_open=lambda _p: True))
            self.assertTrue(lock.exists())
        with tempfile.TemporaryDirectory() as d:
            co, lock = checkout_with_lock(d, 1)
            self.assertIsNone(loop.clear_dead_index_lock(co, is_open=lambda _p: False))
            self.assertTrue(lock.exists())

    def test_no_lock_is_nothing(self):
        with tempfile.TemporaryDirectory() as d:
            co = Path(d) / "slot-a"
            (co / ".git").mkdir(parents=True)
            self.assertIsNone(loop.clear_dead_index_lock(co, is_open=lambda _p: False))

    def test_a_worktree_gitdir_is_followed(self):
        with tempfile.TemporaryDirectory() as d:
            real = Path(d) / "repo.git" / "worktrees" / "slot-a"
            real.mkdir(parents=True)
            co = Path(d) / "slot-a"
            co.mkdir()
            (co / ".git").write_text(f"gitdir: {real}\n")
            lock = real / "index.lock"
            lock.write_bytes(b"")
            os.utime(lock, (time.time() - 600, time.time() - 600))
            self.assertIsNotNone(loop.clear_dead_index_lock(co, is_open=lambda _p: False))
            self.assertFalse(lock.exists())

    def test_lsof_answers_for_a_real_unheld_file(self):
        with tempfile.TemporaryDirectory() as d:
            path = Path(d) / "index.lock"
            path.write_bytes(b"")
            if not any((Path(x) / "lsof").exists() for x in os.environ.get("PATH", "").split(os.pathsep)):
                self.skipTest("no lsof here")
            self.assertFalse(loop.lock_open(path))
            with path.open("rb"):
                self.assertTrue(loop.lock_open(path))


if __name__ == "__main__":
    unittest.main()
