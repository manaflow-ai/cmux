#!/usr/bin/env python3
"""loop.py budget_profile: over its cap on the last LIVE_BUILDS builds' units, it keeps only the newest build's.

A slot Mac, 2026-12-12: slot-a's cargo try/ sat at 17.1 GiB over a 6 GiB lean budget, every keep-warm pass logging
"over 6 GiB on the last 3 builds' own units; kept", its fastest writer at +17.2 GB/day.
Run: python3 scripts/cmux-next/test_loop_profile_budget.py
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

MIB = 1 << 20


def unit(d: Path, name: str, mib: int, at: float) -> None:
    d.mkdir(parents=True, exist_ok=True)
    f = d / name
    f.write_bytes(os.urandom(64) * (mib * MIB // 64))
    os.utime(f, (at, at))


class BuildDbCap(unittest.TestCase):
    """trim_build_db: a seat's XCBuildData goes when build.db is over its cap and no build runs."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.seat = Path(self.tmp.name) / "dd-live"
        self.xcb = self.seat / "Build/Intermediates.noindex/XCBuildData"
        unit(self.xcb, "build.db", 3, time.time())
        self.saved = (loop.builds_running, loop.held)
        self.addCleanup(lambda: setattr(loop, "builds_running", self.saved[0]) or setattr(loop, "held", self.saved[1]))
        loop.held = lambda _p: False

    def test_over_the_cap_xcbuilddata_goes(self):
        loop.builds_running = lambda: False
        report = []
        loop.trim_build_db(self.seat, report, cap_gb=2 * MIB / loop.GIB)
        self.assertFalse(self.xcb.exists())
        self.assertTrue((self.seat / "Build/Intermediates.noindex").is_dir())
        self.assertIn("why", report[0])

    def test_under_the_cap_or_while_building_it_stays(self):
        loop.builds_running = lambda: False
        loop.trim_build_db(self.seat, [], cap_gb=4 * MIB / loop.GIB)
        self.assertTrue((self.xcb / "build.db").exists())
        loop.builds_running = lambda: True
        report = []
        loop.trim_build_db(self.seat, report, cap_gb=2 * MIB / loop.GIB)
        self.assertTrue((self.xcb / "build.db").exists())
        self.assertEqual(report[0]["skipped"], "a build is running")


class OverCapOnLiveUnits(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.p = {"cargo": self.root / "cargo-target"}
        self.prof = loop.cargo_out(self.p)
        self.prof.mkdir(parents=True)

    def build(self, at: float, names, mib: int) -> None:
        for n in names:
            unit(self.prof / "deps", n, mib, at)

    def test_over_the_cap_only_the_newest_builds_units_stay(self):
        now = time.time()
        marks = [now - 300, now - 200, now - 100]
        for i, at in enumerate(marks):  # three builds, each with its own 4 MiB of units
            self.build(at, [f"lib{i}a-{i:016x}.rlib", f"lib{i}b-{i + 8:016x}.rlib"], 2)
        (self.prof / loop.LIVE_STAMP).write_text("".join(f"{m}\n" for m in marks))
        report = []
        freed = loop.budget_profile(self.p, report, cap_gb=5 * MIB / loop.GIB)
        left = sorted(f.name for f in (self.prof / "deps").iterdir())
        self.assertGreater(freed, 0)
        self.assertEqual(left, ["lib2a-0000000000000002.rlib", "lib2b-000000000000000a.rlib"], left)

    def test_under_the_cap_the_last_builds_all_stay(self):
        now = time.time()
        marks = [now - 300, now - 200, now - 100]
        for i, at in enumerate(marks):
            self.build(at, [f"lib{i}-{i:016x}.rlib"], 1)
        self.build(now - 3600, ["old-00000000000000ff.rlib"], 3)
        (self.prof / loop.LIVE_STAMP).write_text("".join(f"{m}\n" for m in marks))
        loop.budget_profile(self.p, [], cap_gb=4 * MIB / loop.GIB)
        left = sorted(f.name for f in (self.prof / "deps").iterdir())
        self.assertNotIn("old-00000000000000ff.rlib", left)
        self.assertEqual(len(left), 3, "the last three builds' units fit the cap and all stay")

    def test_a_hard_linked_unit_counts_once_and_under_the_cap_stays(self):
        # rustc links an object of incremental/ into deps/ (and the fleet's dedupe links identical files): one file's
        # blocks, which a per-link sum counted twice and read as over the cap (a slot Mac, 2026-12-14: du 13.2 GiB,
        # the loop's sum 46.5 GiB, 11.7 GiB of units dropped every pass).
        now = time.time()
        self.build(now - 3600, ["libold-00000000000000aa.rlib"], 3)
        inc = self.prof / "incremental" / "old-1"
        inc.mkdir(parents=True)
        os.link(self.prof / "deps" / "libold-00000000000000aa.rlib", inc / "s-old.o")
        (self.prof / loop.LIVE_STAMP).write_text(f"{now - 60}\n")
        report = []
        freed = loop.budget_profile(self.p, report, cap_gb=4 * MIB / loop.GIB)
        self.assertEqual(freed, 0, report)
        self.assertTrue((self.prof / "deps" / "libold-00000000000000aa.rlib").exists())
        self.assertTrue((inc / "s-old.o").exists())


if __name__ == "__main__":
    unittest.main()
