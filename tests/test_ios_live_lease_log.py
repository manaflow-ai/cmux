#!/usr/bin/env python3
"""host.sh keeps an append-only lease history in ROOT/leases.jsonl (take, beat, release, expired).

ios-live kept no record of who held which slot when, so peak demand on the slot hosts could not be measured.
Each event is one JSON line with ts, slot, owner and event; a refused take writes nothing.
"""
from __future__ import annotations

import json
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

HOST_SH = Path(__file__).resolve().parents[1] / "scripts" / "ios-live" / "host.sh"


class IosLiveLeaseLog(unittest.TestCase):
    def setUp(self) -> None:
        self.root = Path(tempfile.mkdtemp(prefix="ios-live-leaselog-"))
        self.addCleanup(shutil.rmtree, self.root, True)

    def host(self, *args: str, slot: str = "1", ok: bool = True) -> subprocess.CompletedProcess:
        # IOS_LIVE_MIN_FREE_GIB=0: no Data floor, so a test Mac with little disk free still takes slots here.
        env = dict(os.environ, HOME=str(self.root / "home"), IOS_LIVE_ROOT=str(self.root), IOS_LIVE_SLOT=slot,
                   IOS_LIVE_SUPERVISE="0", IOS_LIVE_SLOTS_PER_HOST="2", IOS_LIVE_MIN_FREE_GIB="0")
        env.pop("IOS_LIVE_PERSON", None)
        p = subprocess.run(["bash", str(HOST_SH), *args], env=env, capture_output=True, text=True, timeout=60)
        if ok:
            self.assertEqual(p.returncode, 0, p.stderr)
        return p

    def events(self) -> list[dict]:
        f = self.root / "leases.jsonl"
        return [json.loads(x) for x in f.read_text().splitlines()] if f.exists() else []

    def test_take_beat_release_and_refusal(self) -> None:
        self.host("lease", "take", "alice", "20")
        self.host("lease", "beat", "alice", "20")
        self.assertNotEqual(self.host("lease", "take", "bob", "20", ok=False).returncode, 0)
        self.host("lease", "release", "alice")
        ev = self.events()
        self.assertEqual([(e["event"], e["owner"], e["slot"]) for e in ev],
                         [("take", "alice", "1"), ("beat", "alice", "1"), ("release", "alice", "1")])
        for e in ev:
            self.assertIsInstance(e["ts"], int)

    def test_slot_take_logs_the_picked_slot(self) -> None:
        self.host("slot-take", "carol", "20", slot="")
        self.host("slot-take", "dave", "20", slot="")
        got = [(e["event"], e["owner"], e["slot"]) for e in self.events()]
        self.assertEqual(got, [("take", "carol", "1"), ("take", "dave", "2")])


if __name__ == "__main__":
    unittest.main()
