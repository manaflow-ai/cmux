#!/usr/bin/env python3
"""The ios-live disk trim and the cargo targets of a running pair (scripts/ios-live/host.sh, pair_floor).

A pair kept up for days: its DerivedData leftovers were gone after one trim, and every later trim freed nothing while its
checkout still held the cargo targets of its last build. Under the floor those go too, a day after the pair was last built.
Fixtures (the fake home, disk and pair) are IosLiveDiskCap's, from test_ios_live_build_slots.py.
"""
from __future__ import annotations

import fcntl
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import test_ios_live_build_slots as slots  # noqa: E402

PAIR_TARGETS = ("src/cmux-tui/target", "src/cmux-next-ios/rust/target", "src/Native/OptChat/optchat-chief/target",
                "src/cmux-tui/crates/cmux-rd-host/target")


class PairTargetsTrim(unittest.TestCase):
    def setUp(self) -> None:
        self.disk = slots.IosLiveDiskCap("test_no_room_holds_free_cold_slots_and_an_old_take_skips_them")
        self.addCleanup(self.disk.doCleanups)
        self.addCleanup(self.disk.tearDown)
        self.disk.setUp()
        self.free = self.disk.tmp / "free"

    def pair(self, n: int, idle_h: float = 0) -> Path:
        d = self.disk.pair(n, idle_h=idle_h)
        for rel in PAIR_TARGETS:
            (d / rel / "app").mkdir(parents=True, exist_ok=True)
            (d / rel / "app/unit").write_text("built\n")
        return d

    def test_under_the_floor_an_idle_running_pair_loses_its_cargo_targets(self) -> None:
        self.free.write_text("30\n")  # under the 40 GiB floor
        idle, fresh, busy = self.pair(1, idle_h=30), self.pair(2), self.pair(3, idle_h=30)
        lock = open(busy / "lease" / "drive.lock", "w")  # a pair-up build runs
        self.addCleanup(lock.close)
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        out = self.disk.trim(self.free)
        for rel in PAIR_TARGETS:
            self.assertFalse((idle / rel).exists(), f"idle pair 1 kept {rel}:\n{out}")
            self.assertTrue((fresh / rel).exists(), f"pair 2, built today, lost {rel}:\n{out}")
            self.assertTrue((busy / rel).exists(), f"pair 3 (building) lost {rel}:\n{out}")
        for kept in ("mac-dd/Build/Products/Debug/app", "dd/Build/Products/Demo-iphonesimulator/app",
                     "src/cmux-next-ios/App.swift", "sims/phone", "state.json"):
            self.assertTrue((idle / kept).exists(), f"pair 1 lost {kept}:\n{out}")
        self.assertIn("pair 1: removed src/cmux-tui/target (under the floor, last built 30 h ago)", out)

    def test_over_the_floor_the_cargo_targets_stay(self) -> None:
        self.free.write_text("50\n")  # under the 75 GiB mark, over the 40 GiB floor
        d = self.pair(1, idle_h=30)
        out = self.disk.trim(self.free)
        for rel in PAIR_TARGETS:
            self.assertTrue((d / rel).exists(), f"pair 1 lost {rel} over the floor:\n{out}")


if __name__ == "__main__":
    unittest.main()
