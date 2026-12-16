#!/usr/bin/env python3
"""Unit tests for scripts/cmux-next/loop.py single-SSH remote() fast path and wait_healthy() polling."""
from __future__ import annotations

import importlib.util
import subprocess
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("loop", ROOT / "scripts/cmux-next/loop.py")
loop = importlib.util.module_from_spec(SPEC)
assert SPEC and SPEC.loader
SPEC.loader.exec_module(loop)


class LoopRemoteFastPathTests(unittest.TestCase):
    def test_remote_runs_in_single_ssh_call_when_script_already_cached(self):
        calls = []

        def fake_run(argv, **kw):
            calls.append((argv, kw))
            return subprocess.CompletedProcess(argv, 0, '{"ok": true}\n', "")

        with mock.patch("subprocess.run", side_effect=fake_run):
            res = loop.remote("slot-host", ["status", "--json"], check=True, timeout=30)

        self.assertEqual(res.returncode, 0)
        self.assertEqual(res.stdout, '{"ok": true}\n')
        self.assertEqual(len(calls), 1, "steady-state RPC must use exactly 1 ssh invocation")
        argv, kw = calls[0]
        self.assertEqual(argv[0], "ssh")
        self.assertIn("slot-host", argv)
        self.assertIn(f"exit {loop.MISSING_REMOTE_SCRIPT}", argv[-1])
        self.assertIsNone(kw.get("input"))

    def test_remote_uploads_and_retries_only_on_missing_script_exit(self):
        calls = []

        def fake_run(argv, **kw):
            calls.append((argv, kw))
            if len(calls) == 1:
                return subprocess.CompletedProcess(argv, loop.MISSING_REMOTE_SCRIPT, "", "")
            if len(calls) == 2:
                # Upload call receives open file handle as stdin.
                self.assertIsNotNone(kw.get("stdin"))
                return subprocess.CompletedProcess(argv, 0, b"", b"")
            return subprocess.CompletedProcess(argv, 0, '{"installed": true}\n', "")

        with mock.patch("subprocess.run", side_effect=fake_run):
            res = loop.remote("cold-host", ["health", "--slot", "a"], check=True, timeout=30)

        self.assertEqual(res.returncode, 0)
        self.assertEqual(res.stdout, '{"installed": true}\n')
        self.assertEqual(len(calls), 3)
        self.assertIn("mkdir -p ~/.cache/cmux-loop", calls[1][0][-1])
        self.assertNotIn(f"exit {loop.MISSING_REMOTE_SCRIPT}", calls[2][0][-1])

    def test_remote_returns_unreachable_on_timeout_when_check_false(self):
        def fake_run(argv, **kw):
            raise subprocess.TimeoutExpired(argv, 10)

        with mock.patch("subprocess.run", side_effect=fake_run):
            res = loop.remote("down-host", ["status"], check=False, timeout=10)

        self.assertEqual(res.returncode, loop.UNREACHABLE)
        self.assertIn("no answer", res.stderr)

    def test_remote_raises_when_check_true_and_remote_fails(self):
        def fake_run(argv, **kw):
            return subprocess.CompletedProcess(argv, 1, "", "boom")

        with mock.patch("subprocess.run", side_effect=fake_run):
            with self.assertRaises(subprocess.CalledProcessError) as ctx:
                loop.remote("slot-host", ["status"], check=True)
        self.assertEqual(ctx.exception.returncode, 1)

    def test_wait_healthy_polls_at_200ms_interval(self):
        sleeps = []
        answers = [{"ok": False}, {"ok": False}, {"ok": True}]

        with (
            mock.patch.object(loop, "health", side_effect=lambda p, s: answers.pop(0)),
            mock.patch("time.sleep", side_effect=lambda s: sleeps.append(s)),
        ):
            res = loop.wait_healthy({}, "a", deadline_s=10)

        self.assertTrue(res["ok"])
        self.assertEqual(sleeps, [0.2, 0.2])


    def test_remote_uploads_and_retries_when_ssh_zeroes_missing_exit_code(self):
        """Hosts whose SSH shell zeroes exit codes (zero-exit SSH shells) still trigger upload via stdout sentinel."""
        calls = []
        sentinel = getattr(loop, "MISSING_REMOTE_SENTINEL", "__CMUX_LOOP_MISSING_SCRIPT__")

        def fake_run(argv, **kw):
            calls.append((argv, kw))
            if len(calls) == 1:
                # SSH zeroed exit 86 to 0, leaving only the sentinel on stdout.
                return subprocess.CompletedProcess(argv, 0, f"{sentinel}\n", "")
            if len(calls) == 2:
                self.assertIsNotNone(kw.get("stdin"))
                return subprocess.CompletedProcess(argv, 0, b"", b"")
            return subprocess.CompletedProcess(argv, 0, '{"installed": true}\n', "")

        with mock.patch("subprocess.run", side_effect=fake_run):
            res = loop.remote("zero-exit-host", ["status", "--json"], check=False, timeout=30)

        self.assertEqual(res.returncode, 0)
        self.assertEqual(res.stdout, '{"installed": true}\n')
        self.assertEqual(len(calls), 3, "zeroed-exit host must still install and retry via sentinel")
        self.assertIn("[ ! -s ", calls[0][0][-1], "fast_cmd must use -s so 0-byte cached files self-heal")
        self.assertIn(sentinel, calls[0][0][-1])


if __name__ == "__main__":
    unittest.main()
