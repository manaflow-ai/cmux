#!/usr/bin/env python3
"""Under the fleet floor the coldest warm slot gives its build products back to CI; keep-warm rebuilds it only once
the higher keep-warm floor is free again.

    python3 -m unittest scripts/cmux-next/tests/test_loop_evict.py

Leo, 2026-12-13: "i think a lot of the m6s m4s m4 pros etc they can do more dev builds and have those warm".
"""
import importlib.util
import json
import os
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

SCRIPT = Path(__file__).resolve().parent.parent / "loop.py"


def load():
    spec = importlib.util.spec_from_file_location("cmux_loop_evict", SCRIPT)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class Evict(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.home = Path(self.tmp.name)
        keep = {k: v for k, v in os.environ.items() if not k.startswith("LOOP_")}
        self.env = mock.patch.dict(os.environ, {**keep, "HOME": str(self.home)}, clear=True)
        self.env.start()
        self.loop = load()

    def tearDown(self):
        self.env.stop()
        self.tmp.cleanup()

    def slot(self, name, used_at, lease=None):
        p = self.loop.slot_paths(name)
        for part in ("dd", "cargo", "build"):
            (p[part] / "x").mkdir(parents=True)
            (p[part] / "x/f").write_bytes(b"0" * 1000)
        p["checkout"].mkdir(parents=True)
        self.loop.save_state(p, {"slot": name, "ready": True, "stopped": {"ts": 1}, "last": {"ts": used_at,
                                                                                            "owner": "lease x"}})
        if lease:
            self.loop.lease_file(p).write_text(json.dumps(lease), encoding="utf-8")
        return p

    def test_the_coldest_unleased_slot_goes_first_and_only_until_the_floor(self):
        now = time.time()
        cold, warm, leased = self.slot("a", now - 9000), self.slot("b", now - 60), self.slot("c", now - 99999,
                                                                                            {"expires_at": now + 600})
        frees = iter([10.0, 10.0, 40.0, 40.0])  # under the floor; after slot a goes, over it
        report = []
        with mock.patch.object(self.loop, "last_use", side_effect=lambda p, s, l: s["last"]["ts"]):
            got = self.loop.evict_coldest([warm, cold, leased], report, free=lambda: next(frees), now=now)
        self.assertEqual(got, ["a"])
        self.assertFalse(cold["dd"].exists() or cold["cargo"].exists() or cold["build"].exists())
        self.assertTrue(cold["checkout"].exists())
        self.assertTrue(warm["dd"].exists() and leased["dd"].exists())
        self.assertEqual(self.loop.load_state(cold)["evicted"]["floor_gb"], self.loop.FLEET_FLOOR_GB)

    def test_over_the_floor_nothing_is_evicted(self):
        p = self.slot("a", 0)
        self.assertEqual(self.loop.evict_coldest([p], [], free=lambda: 500.0), [])
        self.assertTrue(p["dd"].exists())


if __name__ == "__main__":
    unittest.main()
