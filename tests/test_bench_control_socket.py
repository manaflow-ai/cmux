#!/usr/bin/env python3
"""Side socket discovery shared by hot-apply-nightly.py, ext-reload-nightly.py,
look-keys-readback.py, hot-verify.py and try-pr-live-code.sh.

The regression uses a real private control.sock outside the legacy cmux-*.sock scans.
"""
import json
import os
from pathlib import Path
import socket
import sys
import tempfile
import threading
import unittest
import warnings
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts/cmux-next"))
import bench_launch as bench


class RpcDeadlineTests(unittest.TestCase):
    def invoke(self, timeout):
        # Each socket operation succeeds inside its own timeout, but their combined time
        # can exceed the caller's total RPC budget. No real clock or app is needed.
        now = 0.0
        socket_timeout = None
        chunks = iter((b'{"ok":true,"result":', b'{"pid":42}}\n'))
        conn = mock.MagicMock()

        def set_timeout(seconds):
            nonlocal socket_timeout
            socket_timeout = seconds

        def advance(seconds):
            nonlocal now
            if socket_timeout is not None and seconds > socket_timeout:
                now += socket_timeout
                raise socket.timeout("timed out")
            now += seconds

        def recv(_size):
            advance(2.0)
            return next(chunks)

        conn.settimeout.side_effect = set_timeout
        conn.connect.side_effect = lambda _path: advance(1.0)
        conn.sendall.side_effect = lambda _data: advance(1.0)
        conn.recv.side_effect = recv
        conn.__enter__.return_value = conn
        with mock.patch.object(bench.time, "monotonic", side_effect=lambda: now), \
                mock.patch.object(bench.socket, "socket", return_value=conn):
            reply = bench.rpc_at("/fixture/child.sock", "system.identify", timeout=timeout)
        return reply, now

    def test_rpc_stops_at_one_deadline_across_connect_send_and_reads(self):
        reply, elapsed = self.invoke(5.0)
        self.assertTrue(reply.get("unreachable"), reply)
        self.assertEqual(elapsed, 5.0)

    def test_rpc_accepts_a_chunked_reply_inside_its_deadline(self):
        reply, elapsed = self.invoke(8.0)
        self.assertEqual(reply, {"pid": 42})
        self.assertEqual(elapsed, 6.0)

    def test_none_keeps_blocking_mode(self):
        self.assertEqual(self.invoke(None), ({"pid": 42}, 6.0))

    def test_exhausted_budget_stops_before_another_read(self):
        reply, elapsed = self.invoke(4.0)
        self.assertTrue(reply.get("unreachable"), reply)
        self.assertEqual(elapsed, 4.0)


class ControlSocketTests(unittest.TestCase):
    def setUp(self):
        self.folder = tempfile.TemporaryDirectory(prefix="bcs-", dir="/tmp")
        self.addCleanup(self.folder.cleanup)
        self.root = Path(self.folder.name)
        env = mock.patch.dict(os.environ, {"HOME": str(self.root), "TMPDIR": str(self.root)}, clear=True)
        env.start()
        self.addCleanup(env.stop)
        home = mock.patch.object(bench, "account_home", return_value=str(self.root))
        home.start()
        self.addCleanup(home.stop)
        glob_patch = mock.patch.object(bench.glob, "glob", return_value=[])
        self.glob = glob_patch.start()
        self.addCleanup(glob_patch.stop)

    def serve(self, name, pid, envelope=None):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        server.bind(str(path))
        server.listen(4)
        server.settimeout(0.1)
        stopped = threading.Event()

        def answer():
            while not stopped.is_set():
                try:
                    conn, _ = server.accept()
                except socket.timeout:
                    continue
                except OSError:
                    break
                with conn:
                    conn.settimeout(1)
                    request = json.loads(conn.recv(4096))
                    reply = {"ok": True, "result": {"pid": pid}}
                    if request["method"] != "system.identify":
                        reply = {"ok": False, "error": "unexpected method"}
                    conn.sendall((json.dumps(reply if envelope is None else envelope) + "\n").encode())

        thread = threading.Thread(target=answer, daemon=True)
        thread.start()

        def close():
            stopped.set()
            server.close()
            thread.join(timeout=2)

        self.addCleanup(close)
        return str(path)

    def test_private_named_socket(self):
        path = self.serve("side/control.sock", 4242)
        self.assertEqual(bench.control_socket_for_pid(4242, path), path)
        self.glob.assert_not_called()

    def test_exported_side_socket(self):
        path = self.serve("side/control.sock", 4242)
        for key in ("CMUX_SOCKET_PATH", "CMUX_NEXT_SOCKET_PATH"):
            with self.subTest(key=key), mock.patch.dict(os.environ, {key: path}):
                self.assertEqual(bench.control_socket_for_pid(4242), path)
        self.glob.assert_not_called()

    def test_authoritative_named_foreign_pid_is_refused_without_scan(self):
        path = self.serve("side/control.sock", 9999)
        self.assertIsNone(bench.control_socket_for_pid(4242, path, named_authoritative=True))
        self.glob.assert_not_called()

    def test_unresponsive_named_socket_keeps_legacy_fallback(self):
        named = self.root / "stale.sock"
        named.touch()
        own = self.serve("cmux-old.sock", 4242)
        self.glob.side_effect = lambda pattern: [own] if pattern == "/tmp/cmux-*.sock" else []
        with warnings.catch_warnings(record=True) as caught:
            warnings.simplefilter("always", ResourceWarning)
            self.assertEqual(bench.control_socket_for_pid(4242, str(named)), own)
        self.assertFalse([warning for warning in caught if issubclass(warning.category, ResourceWarning)])

    def test_inherited_foreign_socket_does_not_select_another_app(self):
        foreign = self.serve("foreign/control.sock", 9999)
        own = self.serve("cmux-old.sock", 4242)
        self.glob.side_effect = lambda pattern: [own] if pattern == "/tmp/cmux-*.sock" else []
        with mock.patch.dict(os.environ, {"CMUX_SOCKET_PATH": foreign}):
            self.assertEqual(bench.control_socket_for_pid(4242), own)

    def test_malformed_envelope_does_not_hide_a_valid_socket(self):
        bad = self.serve("cmux-bad.sock", 9999, envelope=[])
        own = self.serve("cmux-good.sock", 4242)
        self.glob.side_effect = lambda pattern: [bad, own] if pattern == "/tmp/cmux-*.sock" else []
        self.assertEqual(bench.control_socket_for_pid(4242), own)

    def test_private_tmpdir_short_path(self):
        path = self.serve("cmux-side-abc.sock", 4242)
        pattern = str(self.root / "cmux-side-*.sock")
        self.glob.side_effect = lambda query: [path] if query == pattern else []
        self.assertEqual(bench.control_socket_for_pid(4242), path)

    def test_missing_named_path_falls_back_to_account_home(self):
        path = self.serve(".local/state/cmux/cmux-old.sock", 4242)
        pattern = str(self.root / ".local/state/cmux/*.sock")
        self.glob.side_effect = lambda query: [path] if query == pattern else []
        self.assertEqual(bench.control_socket_for_pid(4242, str(self.root / "missing.sock")), path)

    def test_inherited_foreign_pid_is_never_accepted(self):
        path = self.serve("side/control.sock", 9999)
        with mock.patch.dict(os.environ, {"CMUX_SOCKET_PATH": path}):
            self.assertIsNone(bench.control_socket_for_pid(4242))


if __name__ == "__main__":
    unittest.main()
