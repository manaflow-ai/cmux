#!/usr/bin/env python3
"""Parity and mock-safety tests for cmux-next-ios/verify/ Wave 2 optimizations."""
from __future__ import annotations

import http.server
import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import threading
import types
import unittest
from pathlib import Path
from unittest import mock

import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind, a macOS Local Network ask: tests/test_python_http_server_no_lookup.py

VERIFY_DIR = Path(__file__).resolve().parents[1]


def _load(name: str, rel: str):
    path = VERIFY_DIR / rel
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    assert spec and spec.loader
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


class _KeepAliveJSONServer:
    def __init__(self):
        self.connections = 0
        self.requests = 0
        parent = self

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def setup(self):
                parent.connections += 1
                super().setup()

            def _reply(self):
                parent.requests += 1
                n = int(self.headers.get("Content-Length") or "0")
                if n:
                    self.rfile.read(n)
                code = 400 if self.path.endswith("/err") else 200
                body = json.dumps({"ok": code == 200, "path": self.path, "n": parent.requests}).encode()
                self.send_response(code)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def do_GET(self):  # noqa: N802
                self._reply()

            def do_POST(self):  # noqa: N802
                self._reply()

            def log_message(self, *args):
                pass

        class Server(http.server.ThreadingHTTPServer):
            daemon_threads = True
            request_queue_size = 64

        self.server = Server(("127.0.0.1", 0), Handler)
        self.url = f"http://127.0.0.1:{self.server.server_address[1]}"
        self.thread = threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.005}, daemon=True)
        self.thread.start()

    def close(self):
        self.server.shutdown()
        self.server.server_close()


class IosVerifyWave2Tests(unittest.TestCase):
    def test_replay_run_keep_alive_pool_and_mock_safety(self):
        rr = _load("replay_run_w2", "push-matrix/replay_run.py")
        srv = _KeepAliveJSONServer()
        try:
            with mock.patch.object(rr, "BASE", srv.url):
                for i in range(10):
                    code, data = rr.call("GET", f"/v1/check/{i}", "tok")
                    self.assertEqual(code, 200)
                    self.assertTrue(data["ok"])
                code, err = rr.call("POST", "/v1/err", "tok", {"x": 1})
                self.assertEqual(code, 400)
                self.assertFalse(err["ok"])
            self.assertEqual(srv.requests, 11)
            self.assertEqual(srv.connections, 1)
        finally:
            rr._HTTP_POOL.close()
            srv.close()

        # Mock-safety on urllib.request.urlopen
        class _FakeResp:
            status = 200

            def __enter__(self):
                return self

            def __exit__(self, *a):
                pass

            def read(self):
                return b'{"mocked": true}'

        with mock.patch.object(rr.urllib.request, "urlopen", return_value=_FakeResp()):
            code, data = rr.call("GET", "/mock", "tok")
        self.assertEqual((code, data), (200, {"mocked": True}))

        # captured() pre-filter parity
        with tempfile.TemporaryDirectory() as tmp:
            cap = Path(tmp) / "cap.jsonl"
            cap.write_text(
                json.dumps({"status": 500, "item": {"id": "a"}}) + "\n"
                + json.dumps({"status": 200}) + "\n"
                + json.dumps({"status": 200, "item": {"id": "ok"}}) + "\n",
                encoding="utf-8",
            )
            with mock.patch.object(rr, "CAPTURE", str(cap)):
                rows = rr.captured()
            self.assertEqual(len(rows), 1)
            self.assertEqual(rows[0]["item"]["id"], "ok")

    def test_surface_checks_hostd_pids_and_mock_safety(self):
        sc = _load("surface_checks_w2", "scripts/surface-checks.py")
        self.assertIsInstance(sc.hostd_pids("com.cmuxterm.app.debug.nope"), list)
        fake = subprocess.CompletedProcess(["pgrep"], 0, stdout="123\n456\n", stderr="")
        with mock.patch.object(sc.subprocess, "run", return_value=fake):
            self.assertEqual(sc.hostd_pids("com.cmuxterm.app.debug.x"), [123, 456])

    def test_browser_track_bench_proc_env_and_analyze_parity(self):
        btb = _load("btb_w2", "scripts/browser-track-bench.py")
        env_txt = btb._proc_env_text(os.getpid())
        self.assertIsInstance(env_txt, str)
        if sys.platform == "linux":
            self.assertIn("PATH=", env_txt)
        fake_mac = types.SimpleNamespace(hostd_pids=lambda: [os.getpid()])
        bench = btb.Bench(types.SimpleNamespace(seconds=5, offset_ms=0.0), lambda _m: None)
        with mock.patch.object(btb, "_proc_env_text", return_value="FOO=1 CMUX_MOBILE_FOO=bar CMUX_MOBILE_BAR=baz"):
            self.assertEqual(bench.hostd_env(fake_mac), {"CMUX_MOBILE_FOO": "bar", "CMUX_MOBILE_BAR": "baz"})

    def test_agentqa_aq_app_pid_mock_safety(self):
        aq = _load("aq_w2", "agentqa/aq.py")
        with mock.patch.object(aq, "load", return_value={"udid": "NO-SUCH-UDID-W2"}):
            self.assertIsNone(aq.app_pid())
        fake = subprocess.CompletedProcess(["pgrep"], 0, stdout="321\n", stderr="")
        with mock.patch.object(aq, "load", return_value={"udid": "U"}), \
                mock.patch.object(aq.subprocess, "run", return_value=fake):
            self.assertEqual(aq.app_pid(), 321)

    def test_termq_run_latest_json_and_question_filter(self):
        tq_run = _load("termq_run_w2", "push-matrix/termq_run.py")
        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp)
            (d / "01.json").write_text("{}")
            (d / "02.json").write_text("{}")
            (d / "ignore.txt").write_text("x")
            self.assertEqual(tq_run._latest_json_in(str(d)), str(d / "02.json"))

    def test_termqa_tq_pkill_helper_mock_safety(self):
        tq = _load("tq_w2", "termqa/tq.py")
        tq._pkill_int_matching("definitely-not-a-real-recordVideo-marker-w2")
        calls = []
        with mock.patch.object(tq.subprocess, "run", side_effect=lambda *a, **k: calls.append(a)):
            tq._pkill_int_matching("io TEST recordVideo")
        self.assertEqual(len(calls), 1)


if __name__ == "__main__":
    unittest.main()
