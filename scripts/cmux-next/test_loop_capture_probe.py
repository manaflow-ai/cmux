#!/usr/bin/env python3
"""A slot whose side app has no Screen Recording grant reads `no-capture`, and no lease picks it.

2026-12-14, a fleet Mac: both slots read `free` while `computer-use status` in their app said
permissions.screen_capture denied; a lease got slot b and every screenshot failed "the screen_capture permission is
not granted".
Run: python3 scripts/cmux-next/test_loop_capture_probe.py
"""
import importlib.util
import json
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("cmux_next_loop", HERE / "loop.py")
loop = importlib.util.module_from_spec(spec)
spec.loader.exec_module(loop)


def status_json(grant: str) -> str:
    return json.dumps({"engine": "cmux Computer Use", "mode": "fullAccess",
                       "permissions": {"accessibility": grant, "input": grant, "screen_capture": grant}})


class CaptureVerdict(unittest.TestCase):
    def test_reads_the_screen_capture_grant(self):
        self.assertTrue(loop.capture_verdict(status_json("granted"))["ok"])
        self.assertFalse(loop.capture_verdict(status_json("denied"))["ok"])
        not_running = json.dumps({"engine": "cmux Computer Use", "mode": "not_running", "reason": "not running"})
        self.assertIsNone(loop.capture_verdict(not_running))
        self.assertIsNone(loop.capture_verdict("usage: side-instance.sh ..."))

    def test_a_denial_holds_for_its_ttl_and_a_grant_never_bars(self):
        now = 1_000_000.0
        denied = {"ok": False, "ts": now - 60, "detail": "denied"}
        self.assertEqual(loop.no_capture(denied, now), "denied")
        self.assertIsNone(loop.no_capture({**denied, "ts": now - loop.CAPTURE_DENIED_TTL_S - 1}, now))
        self.assertIsNone(loop.no_capture({"ok": True, "ts": now, "detail": "granted"}, now))
        self.assertIsNone(loop.no_capture(None, now))

    def test_probe_keeps_its_answer_on_the_host(self):
        with tempfile.TemporaryDirectory() as d:
            p = {"cache": Path(d) / "slot-b"}
            done = subprocess.CompletedProcess([], 0, status_json("denied"), "")
            with mock.patch.object(loop, "side", return_value=done):
                got = loop.capture_probe(p, "b")
            self.assertFalse(got["ok"])
            self.assertEqual(loop.read_capture(p)["ok"], False)
            self.assertTrue(loop.no_capture(loop.read_capture(p)))

    def test_a_failed_shot_for_want_of_the_grant_is_kept(self):
        with tempfile.TemporaryDirectory() as d:
            p = {"cache": Path(d) / "slot-b"}
            msg = "the screen_capture permission is not granted; on a Mac open Computer Use setup"
            done = subprocess.CompletedProcess([], 1, "", msg)
            with mock.patch.object(loop, "capture_refusal", return_value=None), \
                    mock.patch.object(loop, "side", return_value=done):
                out = loop.shot(p, "b", str(Path(d) / "x.png"))
            self.assertFalse(out["ok"])
            self.assertFalse(loop.read_capture(p)["ok"])


class NoCapturePhase(unittest.TestCase):
    def test_a_no_capture_slot_is_not_free_and_not_chosen(self):
        s = {"slot": "b", "ready": True, "running": True, "state": loop.NO_CAPTURE, "no_capture": "denied"}
        self.assertEqual(loop.slot_phase(s), (loop.NO_CAPTURE, "denied"))
        self.assertFalse(loop.slot_is_free(s))
        free = {"slot": "a", "ready": True, "running": True, "state": "free"}
        self.assertEqual(loop.choose([s, free], None)["slot"], "a")
        self.assertIsNone(loop.choose([s], None))


if __name__ == "__main__":
    unittest.main()
