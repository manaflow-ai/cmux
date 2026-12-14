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


class KeepWarmDiskWatch(unittest.TestCase):
    def test_under_the_stop_bound_the_own_build_tree_is_stopped(self):
        child = subprocess.Popen(["sleep", "30"])
        orig = (loop.DISK_STOP_GB, loop.ALARM_LOG)
        with tempfile.TemporaryDirectory() as tmp:
            loop.DISK_STOP_GB, loop.ALARM_LOG = 10.0, Path(tmp) / "disk-alarm.jsonl"
            try:
                with loop.DiskWatch(interval=0.05, free=lambda: 4.5) as watch:
                    child.wait(timeout=10)
            finally:
                loop.DISK_STOP_GB, loop.ALARM_LOG = orig
                if child.poll() is None:
                    child.kill()
            self.assertEqual(watch.tripped, 4.5)
            self.assertNotEqual(child.returncode, 0, "the build under keep-warm was stopped")
            self.assertIn("stop bound", (Path(tmp) / "disk-alarm.jsonl").read_text())

    def test_with_room_nothing_is_stopped(self):
        stopped: list = []
        with loop.DiskWatch(interval=0.02, free=lambda: loop.DISK_STOP_GB + 50, kill=lambda: stopped.append(1)) as w:
            time.sleep(0.2)
        self.assertIsNone(w.tripped)
        self.assertEqual(stopped, [])

    def test_the_stop_bound_is_half_the_floor_but_never_under_the_fleet_floor(self):
        with patch.dict(os.environ, {"LOOP_DISK_FLOOR_GB": "20"}, clear=False):
            os.environ.pop("LOOP_DISK_STOP_GB", None)
            orig = (loop.DISK_FLOOR_GB, loop.DISK_STOP_GB)
            try:
                loop.apply_size_bounds()
                self.assertEqual(loop.DISK_STOP_GB, loop.FLEET_FLOOR_GB)  # a 20 GiB floor gave a 10 GiB stop
                os.environ["LOOP_DISK_FLOOR_GB"] = "80"
                loop.apply_size_bounds()
                self.assertEqual(loop.DISK_STOP_GB, 40.0)
            finally:
                loop.DISK_FLOOR_GB, loop.DISK_STOP_GB = orig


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

            with patch.object(loop, "tree_bytes", return_value=1), patch.object(loop, "free_gb", return_value=100), \
                    patch.object(loop, "run", side_effect=failed_copy):
                self.assertFalse(loop.clone_derived_data(source, target))

            self.assertFalse(staged.exists())
            self.assertFalse(target.exists())

    def test_clone_refuses_when_copy_would_break_the_disk_floor(self):
        with tempfile.TemporaryDirectory() as tmp:
            source = Path(tmp) / "source"
            source.mkdir()
            target = Path(tmp) / "snapshots/base"
            with patch.object(loop, "tree_bytes", return_value=8 * loop.GIB), \
                    patch.object(loop, "free_gb", return_value=loop.DISK_FLOOR_GB + 7.5), \
                    patch.object(loop, "run") as run:
                self.assertFalse(loop.clone_derived_data(source, target))
            run.assert_not_called()

    def test_failed_replacement_keeps_the_previous_base_snapshot(self):
        with tempfile.TemporaryDirectory() as tmp:
            cache = Path(tmp)
            seat = cache / "dd-debug"
            seat.mkdir()
            old = cache / "snapshots/base-dd-debug-old"
            old.mkdir(parents=True)
            state = {"build": "debug", "built_sha": "new"}
            with patch.object(loop, "git", return_value="new"), \
                    patch.object(loop, "tree_bytes", return_value=1), \
                    patch.object(loop, "clone_derived_data", return_value=False):
                loop.snapshot_base({"cache": cache, "dd_debug": seat}, state)
            self.assertTrue(old.is_dir())
            self.assertNotIn("base_snapshot", state)


class DiskAdmission(unittest.TestCase):
    def test_admission_trims_then_allows_with_room(self):
        calls = []
        phases = {}
        state = {}
        with patch.object(loop, "trim_slot", side_effect=lambda p, report: calls.append("slot")), \
                patch.object(loop, "trim_shared", side_effect=lambda slots, report: calls.append("shared")), \
                patch.object(loop, "free_gb", return_value=loop.DISK_FLOOR_GB + 1):
            result = loop.require_disk_room({"slot": "a"}, state, phases, owner="test")
        self.assertEqual(calls, ["slot", "shared"])
        self.assertFalse(result["low"])
        self.assertEqual(state["disk"], result)
        self.assertIn("disk", phases)

    def test_admission_refuses_after_trimming_below_floor(self):
        alarm = []
        phases = {}
        state = {}
        with patch.object(loop, "trim_slot"), patch.object(loop, "trim_shared"), \
                patch.object(loop, "free_gb", return_value=loop.DISK_FLOOR_GB - 1), \
                patch.object(loop, "disk_alarm", side_effect=lambda free, report: alarm.append(free)):
            with self.assertRaises(loop.DiskAdmissionRefused):
                loop.require_disk_room({"slot": "a"}, state, phases, owner="test")
        self.assertEqual(alarm, [loop.DISK_FLOOR_GB - 1])
        self.assertTrue(state["disk"]["low"])


    def test_keep_warm_admits_between_stop_bound_and_floor_and_refuses_below_stop_bound(self):
        # A lean 228 GiB Mac mini at 37-39.3 GiB free logged "building anyway" above DISK_STOP_GB (30),
        # then require_disk_room refused it under DISK_FLOOR_GB (40), leaving the slot permanently unhealthy.
        alarm = []
        phases = {}
        state = {}
        between = loop.DISK_STOP_GB + 1
        with patch.object(loop, "trim_slot"), patch.object(loop, "trim_shared"), \
                patch.object(loop, "free_gb", return_value=between), \
                patch.object(loop, "disk_alarm", side_effect=lambda free, report: alarm.append(free)):
            result = loop.require_disk_room({"slot": "a"}, state, phases, owner=loop.KEEP_WARM_OWNER)
        self.assertTrue(result["low"])
        self.assertEqual(alarm, [between])
        with patch.object(loop, "trim_slot"), patch.object(loop, "trim_shared"), \
                patch.object(loop, "free_gb", return_value=loop.DISK_STOP_GB - 1), \
                patch.object(loop, "disk_alarm"):
            with self.assertRaises(loop.DiskAdmissionRefused):
                loop.require_disk_room({"slot": "a"}, state, phases, owner=loop.KEEP_WARM_OWNER)


if __name__ == "__main__":
    unittest.main()
