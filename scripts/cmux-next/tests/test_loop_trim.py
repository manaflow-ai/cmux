#!/usr/bin/env python3
"""Disk retention for the warm loop's build caches.

    python3 -m unittest scripts/cmux-next/tests/test_loop_trim.py
"""
import importlib.util
import os
import subprocess
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import patch

SCRIPT = Path(__file__).resolve().parent.parent / "loop.py"
spec = importlib.util.spec_from_file_location("cmux_loop", SCRIPT)
loop = importlib.util.module_from_spec(spec)
spec.loader.exec_module(loop)


class TrimStaleDeps(unittest.TestCase):
    def test_over_the_cap_the_own_profile_drops_only_stale_deps(self):
        with tempfile.TemporaryDirectory() as tmp:
            target = Path(tmp) / "cargo-target"
            deps = target / "try" / "deps"
            deps.mkdir(parents=True)
            old = time.time() - 7 * 3600
            for i in range(3):
                f = deps / f"libold-{i:016x}.rlib"
                f.write_bytes(b"x" * 4096)
                os.utime(f, (old, old))
            fresh = deps / "libfresh-0000000000000001.rlib"
            fresh.write_bytes(b"y" * 4096)
            report: list = []
            orig = (loop.CARGO_CAP_GB, loop.cargo_out)
            loop.CARGO_CAP_GB = 0  # every byte is over the cap
            loop.cargo_out = lambda p: p["cargo"] / "try"
            try:
                loop.trim_cargo({"cargo": target}, report)
            finally:
                loop.CARGO_CAP_GB, loop.cargo_out = orig
            self.assertEqual(sorted(p.name for p in deps.iterdir()), [fresh.name])
            self.assertEqual([p.name for p in (target / "try").iterdir()], ["deps"], "no aside folder is left")
            self.assertTrue(any("deps artifacts" in r.get("why", "") for r in report), report)

    def test_under_the_cap_nothing_moves(self):
        with tempfile.TemporaryDirectory() as tmp:
            target = Path(tmp) / "cargo-target"
            deps = target / "try" / "deps"
            deps.mkdir(parents=True)
            f = deps / "libold-0000000000000000.rlib"
            f.write_bytes(b"x")
            os.utime(f, (0, 0))
            report: list = []
            orig = loop.cargo_out
            loop.cargo_out = lambda p: p["cargo"] / "try"
            try:
                loop.trim_cargo({"cargo": target}, report)
            finally:
                loop.cargo_out = orig
            self.assertTrue(f.exists())
            self.assertEqual(report, [])


class DerivedDataSnapshots(unittest.TestCase):
    def test_snapshot_admission_keeps_the_previous_base_if_source_is_over_budget(self):
        with tempfile.TemporaryDirectory() as tmp:
            cache = Path(tmp)
            seat = cache / "dd-debug"
            seat.mkdir()
            old = cache / "snapshots/base-dd-debug-old"
            old.mkdir(parents=True)
            state = {"build": "debug", "built_sha": "new"}

            with patch.object(loop, "git", return_value="new"), \
                    patch.object(loop, "tree_bytes", return_value=17 * loop.GIB), \
                    patch.object(loop, "SNAPSHOT_CAP_GB", 16), \
                    patch.object(loop, "clone_derived_data") as clone:
                loop.snapshot_base({"cache": cache, "dd_debug": seat}, state)

            clone.assert_not_called()
            self.assertTrue(old.is_dir())
            self.assertNotIn("base_snapshot", state)

    def test_failed_clone_does_not_publish_partial_derived_data(self):
        with tempfile.TemporaryDirectory() as tmp:
            cache = Path(tmp)
            source = cache / "source"
            source.mkdir()
            target = cache / "target"
            staged = cache / ".derived-data-stage"
            staged.mkdir()
            (staged / "stale").touch()

            def failed_copy(argv, **kwargs):
                self.assertFalse(staged.exists())
                Path(argv[-1]).mkdir()
                return subprocess.CompletedProcess(argv, 1)

            with patch.object(loop, "run", side_effect=failed_copy):
                self.assertFalse(loop.clone_derived_data(source, target))

            self.assertFalse(staged.exists())
            self.assertFalse(target.exists())


if __name__ == "__main__":
    unittest.main()
