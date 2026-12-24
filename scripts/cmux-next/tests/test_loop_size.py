#!/usr/bin/env python3
"""`loop setup --size lean` records a small-disk Mac's bounds for every later loop run there.

    python3 -m unittest scripts/cmux-next/tests/test_loop_size.py

A small-disk Mac cannot hold the full slot's bounds (a 60 GiB keep-warm floor, a 20 GB CAS, a dissociated checkout,
a 16 GB DerivedData snapshot); a lean slot's bounds are written once and read by every later run there.
"""
import importlib.util
import os
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest import mock

SCRIPT = Path(__file__).resolve().parent.parent / "loop.py"


def load():
    spec = importlib.util.spec_from_file_location("cmux_loop_size", SCRIPT)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class LoopSize(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.home = Path(self.tmp.name)
        keep = {k: v for k, v in os.environ.items() if not k.startswith("LOOP_")}
        self.env = mock.patch.dict(os.environ, {**keep, "HOME": str(self.home)}, clear=True)
        self.env.start()

    def tearDown(self):
        self.env.stop()
        self.tmp.cleanup()

    def test_lean_is_written_and_read_back_before_the_bounds(self):
        loop = load()
        self.assertEqual(loop.DISK_FLOOR_GB, 60.0)
        loop.write_host_env("lean", self.home / ".config/cmux-loop/env")
        again = load()  # a later run on this Mac: ssh call or keep-warm alike
        self.assertEqual((again.DISK_FLOOR_GB, again.CAS_CAP_GB, again.SNAPSHOT_CAP_GB), (40.0, 6.0, 0.0))
        self.assertEqual(again.INACTIVE_SEAT_KEEP_H, 0.0)  # the seat a lean slot is not on goes at once
        self.assertEqual(os.environ["LOOP_CLONE"], "shared")

    def test_an_explicit_variable_still_wins(self):
        load().write_host_env("lean", self.home / ".config/cmux-loop/env")
        os.environ["LOOP_DISK_FLOOR_GB"] = "33"
        self.assertEqual(load().DISK_FLOOR_GB, 33.0)

    def test_full_removes_the_file(self):
        loop = load()
        path = self.home / ".config/cmux-loop/env"
        loop.write_host_env("lean", path)
        loop.write_host_env("full", path)
        self.assertFalse(path.exists())

    def test_setup_re_reads_the_bounds_in_the_same_run(self):
        loop = load()
        os.environ.update(loop.SIZES["lean"])
        loop.apply_size_bounds()
        lean = loop.SIZES["lean"]
        self.assertEqual((loop.DISK_FLOOR_GB, loop.CARGO_CAP_GB),
                         (float(lean["LOOP_DISK_FLOOR_GB"]), float(lean["LOOP_CARGO_CAP_GB"])))
        self.assertNotEqual((loop.DISK_FLOOR_GB, loop.CARGO_CAP_GB), (60.0, 40.0))  # full's bounds

    def test_a_lean_clone_shares_the_fleet_mirror_objects(self):
        loop = load()
        mirror = self.home / "mirror.git"
        subprocess.run(["git", "init", "-q", "--bare", "-b", "feat-cmux-next", str(mirror)], check=True)
        work = self.home / "w"
        subprocess.run(["git", "init", "-q", "-b", "feat-cmux-next", str(work)], check=True)
        (work / "f").write_text("x")
        subprocess.run(["git", "-C", str(work), "-c", "user.email=a@b", "-c", "user.name=a", "add", "f"], check=True)
        subprocess.run(["git", "-C", str(work), "-c", "user.email=a@b", "-c", "user.name=a", "commit", "-qm", "c"],
                       check=True)
        subprocess.run(["git", "-C", str(work), "push", "-q", str(mirror), "feat-cmux-next"], check=True)
        os.environ["LOOP_CLONE"] = "shared"
        p = loop.slot_paths("a")
        with mock.patch.object(loop, "FLEET_MIRROR", str(mirror)):
            loop.ensure_checkout(p, None)
        alternates = p["checkout"] / ".git/objects/info/alternates"
        self.assertTrue(alternates.is_file())
        self.assertIn(str(mirror), alternates.read_text())


if __name__ == "__main__":
    unittest.main()
