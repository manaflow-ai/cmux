#!/usr/bin/env python3
"""Initial lease receipts use real lease files/locks; Mac work and time are simulated."""
import argparse
from contextlib import ExitStack, redirect_stdout
import importlib.util
import io
import json
import multiprocessing
import signal
from pathlib import Path
import tempfile
import time
import unittest
from unittest import mock

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/cmux-next/loop.py"
spec = importlib.util.spec_from_file_location("initial_lease_loop", SCRIPT)
loop = importlib.util.module_from_spec(spec)
spec.loader.exec_module(loop)
REAL_TIME, REAL_MONOTONIC = time.time, time.monotonic


class InitialLease(unittest.TestCase):
    def setUp(self):
        self.stack = ExitStack()
        self.addCleanup(self.stack.close)
        root = Path(self.stack.enter_context(tempfile.TemporaryDirectory()))
        self.p = {"cache": root, "checkout": root / "checkout"}
        self.clock = 10000.0
        self.sha = "a" * 40
        self.args = argparse.Namespace(slot="a", id="fixture:a:first", holder="first", branch="fixture",
                                       pr=None, sha=self.sha, release=False, ttl=1200)
        self.mocks = {}
        for name, value in {"slot_paths": self.p, "load_state": {"ready": True}, "side_root": None,
                            "slot_unmet": [], "preempt_keep_warm": None, "fetch_target": (self.sha, "fixture"),
                            "health": {"ok": True}, "shot": {"ok": True}, "app_commit": self.sha,
                            "web_up": True}.items():
            self.mocks[name] = self.stack.enter_context(mock.patch.object(loop, name, return_value=value))
        self.apply = self.stack.enter_context(mock.patch.object(loop, "remote_apply", side_effect=self.applied))
        self.stack.enter_context(mock.patch.object(loop.time, "time", side_effect=lambda: self.clock))
        self.stack.enter_context(mock.patch.object(loop.time, "monotonic", side_effect=lambda: self.clock))

    def applied(self, args):
        print(json.dumps({"ok": True, "rung": "rebuild"}))
        return 0

    def invoke(self):
        argv = [str(SCRIPT), "remote", "lease", "--slot", "a", "--id", self.args.id,
                "--holder", self.args.holder, "--branch", self.args.branch, "--sha", self.sha,
                "--ttl", str(self.args.ttl)]
        self.output = io.StringIO()
        with mock.patch.object(loop.sys, "argv", argv), redirect_stdout(self.output):
            code = loop.main()
        return code, json.loads(self.output.getvalue().strip().splitlines()[-1])

    def replace(self, same_id=False):
        replacement = {"id": self.args.id if same_id else "fixture:a:second", "holder": "second",
                       "taken_at": self.clock + 1, "expires_at": self.clock + 2400, "sha": "b" * 40}
        with loop.LeaseLock(self.p):
            loop.write_lease(self.p, replacement)
        return replacement

    def test_live_initial_lease_succeeds_with_current_receipt(self):
        code, out = self.invoke()
        self.assertEqual(code, 0)
        self.assertTrue(out["ok"])
        self.assertEqual(out["lease"], loop.live_lease(self.p))

    def test_renewal_during_fetch_is_preserved_in_final_receipt(self):
        def fetch(*args):
            self.clock += 100
            with redirect_stdout(io.StringIO()):
                self.assertEqual(loop.remote_renew(argparse.Namespace(slot="a", lease=self.args.id, ttl=2400)), 0)
            return self.sha, "fixture"
        self.mocks["fetch_target"].side_effect = fetch
        code, out = self.invoke()
        self.assertEqual(code, 0)
        self.assertTrue(out["ok"])
        self.assertEqual(out["lease"], loop.live_lease(self.p))
        self.assertEqual(out["lease"]["expires_at"], 12500)

    def test_failure_before_claiming_does_not_clear_existing_lease(self):
        existing = self.replace(same_id=True)
        self.mocks["slot_unmet"].side_effect = RuntimeError("setup probe failed")
        code, out = self.invoke()
        self.assertEqual(code, 1)
        self.assertFalse(out["ok"])
        self.assertEqual(loop.read_lease(self.p), existing)

    def test_1301_second_initial_build_cannot_succeed_with_1200_second_lease(self):
        def build(args):
            self.clock += 1301
            return self.applied(args)
        self.apply.side_effect = build
        code, out = self.invoke()
        self.assertEqual(code, 1)
        self.assertFalse(out["ok"])
        self.assertIn("lost", out["error"])
        self.mocks["health"].assert_not_called()
        self.assertIsNone(loop.live_lease(self.p))

    def test_client_lease_reports_remote_expiry_as_failure(self):
        def build(args):
            self.clock += 1301
            return self.applied(args)
        def transport(host, op, **kwargs):
            output = io.StringIO()
            with mock.patch.object(loop.sys, "argv", [str(SCRIPT), "remote", *op]), redirect_stdout(output):
                code = loop.main()
            return loop.subprocess.CompletedProcess(op, code, output.getvalue(), "")
        self.apply.side_effect = build
        slots = [{"host": "fixture", "slot": "a", "ready": True, "lease": None}]
        self.stack.enter_context(mock.patch.object(loop, "all_slots", return_value=slots))
        self.stack.enter_context(mock.patch.object(loop, "remote", side_effect=transport))
        argv = [str(SCRIPT), "lease", "--host", "fixture", "--sha", self.sha, "--holder", "first",
                "--ttl", "1200", "--json"]
        output = io.StringIO()
        with mock.patch.object(loop.sys, "argv", argv), redirect_stdout(output):
            code = loop.main()
        out = json.loads(output.getvalue())
        self.assertEqual(code, 1)
        self.assertFalse(out["ok"])
        self.assertIn("lost", out["error"])

    def test_fetch_cannot_resurrect_expired_lease(self):
        def fetch(*args):
            self.clock += 1200
            return self.sha, "fixture"
        self.mocks["fetch_target"].side_effect = fetch
        code, out = self.invoke()
        self.assertEqual(code, 1)
        self.assertFalse(out["ok"])
        self.apply.assert_not_called()

    def test_fetch_cannot_overwrite_replacement_even_with_same_id(self):
        for same_id in (False, True):
            with self.subTest(same_id=same_id):
                loop.write_lease(self.p, None)
                def fetch(*args):
                    self.replacement = self.replace(same_id)
                    return self.sha, "fixture"
                self.mocks["fetch_target"].side_effect = fetch
                code, out = self.invoke()
                self.assertEqual(code, 1)
                self.assertFalse(out["ok"])
                self.assertEqual(loop.read_lease(self.p), self.replacement)
        self.apply.assert_not_called()

    def test_fetch_failure_does_not_drop_replacement(self):
        def fetch(*args):
            self.replacement = self.replace()
            raise RuntimeError("fetch failed")
        self.mocks["fetch_target"].side_effect = fetch
        code, out = self.invoke()
        self.assertEqual(code, 1)
        self.assertFalse(out["ok"])
        self.assertEqual(loop.read_lease(self.p), self.replacement)

    def test_busy_failure_does_not_drop_replacement(self):
        def busy(args):
            self.replacement = self.replace()
            raise loop.SlotBusy("busy", {"owner": "push"})
        self.apply.side_effect = busy
        code, out = self.invoke()
        self.assertEqual(code, loop.EXIT_NONE_FREE)
        self.assertFalse(out["ok"])
        self.assertEqual(loop.read_lease(self.p), self.replacement)

    def test_replacement_during_build_prevents_health_and_success(self):
        def build(args):
            self.replacement = self.replace()
            return self.applied(args)
        self.apply.side_effect = build
        code, out = self.invoke()
        self.assertEqual(code, 1)
        self.assertFalse(out["ok"])
        self.assertEqual(loop.read_lease(self.p), self.replacement)
        self.mocks["health"].assert_not_called()

    def test_loss_during_capture_prevents_final_success(self):
        def capture(*args):
            self.replacement = self.replace()
            return {"ok": True}
        self.mocks["shot"].side_effect = capture
        code, out = self.invoke()
        self.assertEqual(code, 1)
        self.assertFalse(out["ok"])
        self.assertEqual(loop.read_lease(self.p), self.replacement)

    def test_expiry_during_capture_prevents_final_success(self):
        def capture(*args):
            self.clock += 1200
            return {"ok": True}
        self.mocks["shot"].side_effect = capture
        code, out = self.invoke()
        self.assertEqual(code, 1)
        self.assertFalse(out["ok"])
        self.assertIn("lost", out["error"])

    def test_apply_failure_keeps_only_short_failure_grace(self):
        def build(args):
            print(json.dumps({"ok": False, "error": "compile failed"}))
            return 1
        self.apply.side_effect = build
        code, out = self.invoke()
        self.assertEqual(code, 1)
        self.assertFalse(out["ok"])
        self.assertEqual(out["lease"], loop.read_lease(self.p))
        self.assertEqual(out["expires_at"], self.clock + loop.FAILED_LEASE_S)

    def test_sigterm_during_build_emits_no_receipt_and_leaves_claim_untouched(self):
        # A real process and signal, still only temporary files and simulated Mac work.
        self.stack.enter_context(mock.patch.object(loop.time, "time", REAL_TIME))
        self.stack.enter_context(mock.patch.object(loop.time, "monotonic", REAL_MONOTONIC))
        ctx = multiprocessing.get_context("fork")
        for replacement in (False, True):
            with self.subTest(replacement=replacement):
                loop.write_lease(self.p, None)
                parent, child = ctx.Pipe()
                def build(args):
                    child.send(loop.read_lease(self.p))
                    child.recv()  # Parent cancels only after the actual claim was written.
                    return self.applied(args)
                def run():
                    self.apply.side_effect = build
                    child.send(self.invoke())
                process = ctx.Process(target=run)
                process.start()
                try:
                    self.assertTrue(parent.poll(10), "initial lease never reached apply")
                    claimed = parent.recv()
                    expected = self.replace() if replacement else claimed
                    process.terminate()
                    process.join(10)
                    self.assertEqual(process.exitcode, -signal.SIGTERM)
                    self.assertFalse(parent.poll(), "cancelled lease emitted a final receipt")
                    self.assertEqual(loop.read_lease(self.p), expected)
                finally:
                    if process.is_alive():
                        process.kill()
                        process.join(10)
                    parent.close()
                    child.close()

    def test_cancellation_propagates_without_receipt_or_deleting_replacement(self):
        for exception in (KeyboardInterrupt(), SystemExit(130)):
            for replacement in (False, True):
                with self.subTest(exception=type(exception).__name__, replacement=replacement):
                    loop.write_lease(self.p, None)
                    def cancel(args):
                        self.cancel_claim = loop.read_lease(self.p)
                        if replacement:
                            self.replacement = self.replace(same_id=True)
                        raise exception
                    self.apply.side_effect = cancel
                    with self.assertRaises(type(exception)):
                        self.invoke()
                    self.assertEqual(self.output.getvalue(), "")
                    self.assertEqual(loop.read_lease(self.p), self.replacement if replacement else self.cancel_claim)


if __name__ == "__main__":
    unittest.main()
