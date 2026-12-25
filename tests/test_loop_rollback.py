#!/usr/bin/env python3
"""loop.py history / rollback / clone: a slot's earlier build back in seconds, and a push after a rollback.

Leo, 2026-12-10: "you can roll back and clone and whatever the thing really quickly. we want it to feel as ergonomic
as an electron app". side-instance.sh does the swap (tests/test_side_instance_history.py); here the slot side: the
verbs reach it, a rollback honours the lease and the slot lock, and the next push puts the slot's own build back
before it applies a rung (its base is still built_sha).
"""
import argparse
import importlib.util
import io
import json
import os
import subprocess
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest import mock

ROOT = os.path.realpath(os.path.join(os.path.dirname(__file__), ".."))
spec = importlib.util.spec_from_file_location("loop", os.path.join(ROOT, "scripts", "cmux-next", "loop.py"))
loop = importlib.util.module_from_spec(spec)
spec.loader.exec_module(loop)


class LoopRollback(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="loop-rollback-"))
        cache = self.tmp / "cache"
        self.p = {"cache": cache, "state": cache / "state.json", "lock": cache / "busy.lock",
                  "checkout": self.tmp / "checkout"}
        loop.save_state(self.p, {"slot": "a", "app": "/builds/warm-a.app", "built_sha": "b" * 40})
        patcher = mock.patch.object(loop, "slot_paths", return_value=self.p)
        patcher.start()
        self.addCleanup(patcher.stop)
        self.calls = []

    def fake_side(self, rc=0, out="warm-a: rolled back to aaaa1111 (built x) in 1.20 s\n"):
        def side(p, *args, check=True, timeout=600):
            self.calls.append(args)
            if args[0] == "path":
                return subprocess.CompletedProcess(args, 0, "/side/warm-a/cmux warm a.app\n", "")
            return subprocess.CompletedProcess(args, rc, out, "" if rc == 0 else "no earlier build")
        return side

    def remote(self, *argv) -> tuple[int, dict]:
        args = loop.build_parser().parse_args(["remote", *argv])
        buf = io.StringIO()
        with redirect_stdout(buf):
            code = args.fn(args)
        return code, json.loads(buf.getvalue().strip().splitlines()[-1])

    def test_parser_has_the_three_verbs(self):
        ap = loop.build_parser()
        a = ap.parse_args(["rollback", "--slot", "mac/a", "--to", "abcd123"])
        self.assertEqual((a.fn, a.verb, a.to), (loop.cmd_side, "rollback", "abcd123"))
        a = ap.parse_args(["clone", "--lease", "mac:a:1234", "fork-1", "--launch"])
        self.assertEqual((a.verb, a.new, a.launch), ("clone", "fork-1", True))
        self.assertEqual(ap.parse_args(["history", "--slot", "mac/a"]).verb, "history")

    def test_rollback_marks_the_slot_and_frees_its_lock(self):
        with mock.patch.object(loop, "side", self.fake_side()), \
             mock.patch.object(loop, "app_commit", return_value="aaaa1111"), \
             mock.patch.object(loop, "health", return_value={"ok": True}):
            code, out = self.remote("rollback", "--slot", "a")
        self.assertEqual(code, 0)
        self.assertTrue(out["ok"])
        self.assertIn("rolled back to aaaa1111", out["detail"])
        self.assertEqual(self.calls[0], ("rollback", "warm-a", "1"))
        state = loop.load_state(self.p)
        self.assertEqual(state["rolled_back"], "aaaa1111")
        self.assertFalse(state["busy"])

    def test_a_failed_rollback_leaves_the_slot_unmarked(self):
        with mock.patch.object(loop, "side", self.fake_side(rc=1, out="")), \
             mock.patch.object(loop, "app_commit", return_value="bbbb"):
            code, out = self.remote("rollback", "--slot", "a")
        self.assertEqual(code, 1)
        self.assertIn("no earlier build", out["error"])
        self.assertNotIn("rolled_back", loop.load_state(self.p))

    def test_a_leased_slot_rolls_back_only_for_its_holder(self):
        lease = {"id": "mac:a:1", "holder": "lane-x", "expires_at": 9e12}
        with mock.patch.object(loop, "live_lease", return_value=lease), \
             mock.patch.object(loop, "side", self.fake_side()) as side:
            code, out = self.remote("rollback", "--slot", "a")
        self.assertEqual(code, 5)
        self.assertIn("leased to lane-x", out["error"])
        self.assertEqual(self.calls, [])

    def test_a_remake_ends_the_rollback(self):
        state = {"slot": "a", "rolled_back": "aaaa1111", "build": "debug"}
        with mock.patch.object(loop, "side", self.fake_side()), \
             mock.patch.object(loop, "side_live_dir", return_value=self.tmp / "none"):
            loop.remake_side(self.p, state, "/builds/warm-a.app", "parked")
        self.assertNotIn("rolled_back", state)
        self.assertEqual([c[0] for c in self.calls], ["stop", "make", "seed-chat", "launch"])


if __name__ == "__main__":
    unittest.main()
