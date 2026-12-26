#!/usr/bin/env python3
"""scripts/ios-live/host.sh: a slot nobody used for 14 days gives its builds and checkouts back (disk_py idle, idle_tick).

2026-12-26: slots unused for 17 to 20 days still held about 19 GiB on one Mac. The disk trim starts only when the volume
is nearly full, and its parked phase needs one unbroken day under the disk cap's hold.
The fake home and disk are IosLiveDiskCap's, from test_ios_live_build_slots.py.
"""
from __future__ import annotations

import fcntl
import json
import os
import subprocess
import sys
import time
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import test_ios_live_build_slots as slots  # noqa: E402

HEAVY = ("dd", "test-dd", "test-src", "src")
DAY = 86400


class IdleSlots(unittest.TestCase):
    def setUp(self) -> None:
        self.disk = slots.IosLiveDiskCap("test_no_room_holds_free_cold_slots_and_an_old_take_skips_them")
        self.addCleanup(self.disk.doCleanups)
        self.addCleanup(self.disk.tearDown)
        self.disk.setUp()
        # No simulator of a scratch slot runs; pgrep's 1 is "none", as on a Mac.
        self.pgrep("exit 1")

    def pgrep(self, body: str) -> None:
        tool = self.disk.tmp / "bin" / "pgrep"
        tool.write_text(f"#!/bin/sh\n{body}\n")
        tool.chmod(0o755)

    def slot(self, n: int, days: float, *, lease_days: float | None = None, owner: str = "agent-a") -> Path:
        """Slot N with everything in it, its folders DAYS old and, when given, its last lease LEASE_DAYS old."""
        d = self.disk.slot(n)
        env = dict(os.environ, GIT_CONFIG_NOSYSTEM="1", GIT_AUTHOR_NAME="t", GIT_AUTHOR_EMAIL="t@t", GIT_COMMITTER_NAME="t",
                   GIT_COMMITTER_EMAIL="t@t")
        for rel in HEAVY:
            (d / rel / "cmux-tui/target").mkdir(parents=True)
            (d / rel / "cmux-tui/target/unit").write_text("built")
        for rel in ("src", "test-src"):
            (d / rel / ".gitignore").write_text("target\n")
            for cmd in (["init", "-q"], ["add", "-A"], ["commit", "-q", "-m", "x"]):
                subprocess.run(["git", "-C", str(d / rel), *cmd], check=True, capture_output=True, env=env)
        self.disk.up(n)
        if lease_days is not None:
            with open(self.disk.root / "leases.jsonl", "a") as f:
                f.write(json.dumps({"event": "take", "slot": str(n), "owner": owner, "ts": time.time() - lease_days * DAY}) + "\n")
        self.age(d, days)
        return d

    @staticmethod
    def age(d: Path, days: float) -> None:
        t = time.time() - days * DAY
        for rel in ("state.json", *HEAVY):
            os.utime(d / rel, (t, t))

    def idle(self) -> str:
        p = self.disk.host("_disk-trim", "idle", FAKE_DF_FREE="900")
        return p.stdout + p.stderr

    def left(self, d: Path) -> list[str]:
        return [rel for rel in HEAVY if (d / rel).exists()]

    def test_a_slot_unused_for_14_days_goes_with_plenty_of_room(self) -> None:
        old = self.slot(1, 20, lease_days=15)
        used = self.slot(2, 20, lease_days=13)  # its builds are old, but someone had it 13 days ago
        kept_warm = self.slot(3, 1, lease_days=40)  # the warm keeper builds it at the tip
        mine = self.slot(4, 20, lease_days=1, owner="ios-live-disk-cap")  # a hold of the cap is no use
        out = self.idle()
        self.assertEqual([self.left(d) for d in (old, used, kept_warm, mine)], [[], list(HEAVY), list(HEAVY), []], out)
        self.assertIn("slot 1: removed test-src (not used for 15 days)", out)
        self.assertTrue((old / "state.json").exists() and (old / "lease").is_dir(), out)

    def test_the_slot_used_last_stays_however_old(self) -> None:
        a, b = self.slot(1, 40), self.slot(2, 30)
        out = self.idle()
        self.assertEqual([self.left(a), self.left(b)], [[], list(HEAVY)], out)

    def test_a_slot_in_use_stays(self) -> None:
        self.slot(4, 1)
        held, building = self.slot(1, 40), self.slot(2, 40)
        self.disk.hold(1, "leo", since=int(time.time()) - 30 * DAY)
        lock = open(building / "lease/drive.lock", "w")
        self.addCleanup(lock.close)
        fcntl.flock(lock, fcntl.LOCK_EX)
        out = self.idle()
        self.assertEqual([self.left(held), self.left(building)], [list(HEAVY)] * 2, out)
        lock.close()
        for answer in ("echo 4242", "exit 3"):  # a simulator runs; pgrep cannot say
            self.pgrep(answer)
            out = self.idle()
            self.assertEqual(self.left(building), list(HEAVY), out)
            self.assertIn("its simulator runs", out)

    def test_a_checkout_with_changes_of_its_own_stays(self) -> None:
        self.slot(2, 1)
        d = self.slot(1, 40)
        (d / "test-src/NewUITests.swift").write_text("// pushed nowhere")
        self.age(d, 40)
        out = self.idle()
        self.assertEqual(self.left(d), ["test-src"], out)
        self.assertTrue((d / "test-src/NewUITests.swift").exists())
        self.assertFalse((d / "test-src/cmux-tui/target").exists(), out)
        self.assertIn("slot 1: kept test-src (not used for 40 days): 1 changed files", out)

    def test_the_supervisor_looks_once_a_day(self) -> None:
        self.slot(2, 1)
        d = self.slot(1, 40)
        self.disk.supervise(900)
        end = time.time() + 30
        while self.left(d) and time.time() < end:
            time.sleep(0.1)
        self.assertEqual(self.left(d), [])
        again = self.slot(3, 40)
        self.disk.supervise(900)
        time.sleep(1)
        self.assertEqual(self.left(again), list(HEAVY))

    def test_a_slot_whose_build_went_is_not_taken_as_warm(self) -> None:
        (self.slot(1, 1) / "state.json").write_text(json.dumps({"base": slots.TIP, "dd_base": slots.TIP}))
        (self.slot(2, 1) / "state.json").write_text(json.dumps({"base": slots.TIP, "dd_base": slots.TIP}))
        (self.disk.slot(1) / "dd").rename(self.disk.tmp / "gone")
        self.assertEqual(self.disk.host("slot-take", "agent-x", "20", FAKE_DF_FREE="900", IOS_LIVE_SUPERVISE="0").stdout.split()[-1], "2")


if __name__ == "__main__":
    unittest.main()
