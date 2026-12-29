#!/usr/bin/env python3
"""loop.py prune_stale_objects: codegen objects older builds of a unit left in deps/ go; the current build's stay.

A slot Mac, 2026-12-13: try/deps held 24.4 GiB, 19.0 GiB of it .rcgu.o in 168171 files, 16.6 GiB born before their
unit's newest rlib; touch_live_units' mark by unit hash kept every one, so budget_profile freed nothing.
Run: python3 scripts/cmux-next/test_loop_stale_objects.py
"""
from __future__ import annotations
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

H = "0123456789abcdef"


def write(f: Path, at: float | None = None) -> None:
    f.write_bytes(b"x" * 8192)
    if at is not None:
        os.utime(f, (at, at))  # APFS moves the birth time back with an older mtime


@unittest.skipUnless(hasattr(os.stat_result, "st_birthtime"), "needs birth times (macOS)")
class StaleObjects(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.prof = Path(tmp.name) / "try"
        self.deps = self.prof / "deps"
        self.deps.mkdir(parents=True)
        old = time.time() - 7200
        self.stale = self.deps / f"cmux_core-{H}.old_cgu.rcgu.o"
        write(self.stale, old)
        self.current = self.deps / f"cmux_core-{H}.new_cgu.rcgu.o"
        write(self.current)
        self.reused = self.deps / f"cmux_core-{H}.reused.rcgu.o"
        write(self.reused, old)
        (self.prof / "incremental").mkdir()
        os.link(self.reused, self.prof / "incremental" / "reused.o")
        self.orphan = self.deps / f"no_anchor-{H[::-1]}.cgu.rcgu.o"
        write(self.orphan, old)
        write(self.deps / f"libcmux_core-{H}.rlib")
        write(self.deps / f"cmux_core-{H}.d")
        os.utime(self.deps / f"cmux_core-{H}.d", (old, old))

    def test_drops_only_objects_born_before_the_units_newest_output(self):
        report = []
        freed = loop.prune_stale_objects(self.prof, report)
        self.assertFalse(self.stale.exists())
        for kept in (self.current, self.reused, self.orphan, self.deps / f"libcmux_core-{H}.rlib"):
            self.assertTrue(kept.exists(), kept)
        self.assertGreater(freed, 0)
        self.assertFalse(any(p.name.startswith(".stale-objects") for p in self.prof.iterdir()))

    def test_a_build_holding_the_profile_lock_vetoes(self):
        import fcntl
        lock = os.open(self.prof / ".cargo-lock", os.O_RDWR | os.O_CREAT)
        self.addCleanup(os.close, lock)
        fcntl.flock(lock, fcntl.LOCK_EX)
        pid = os.fork()
        if pid == 0:
            os._exit(0 if loop.prune_stale_objects(self.prof, []) == 0 and self.stale.exists() else 1)
        _, status = os.waitpid(pid, 0)
        self.assertEqual(os.waitstatus_to_exitcode(status), 0)


if __name__ == "__main__":
    unittest.main()
