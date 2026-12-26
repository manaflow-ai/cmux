#!/usr/bin/env python3
"""Parity and mock-safety tests for optchat-chief/measure Wave 1 optimizations."""

from __future__ import annotations

import datetime as dt
import http.server
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import unittest
from unittest import mock

import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind, a macOS Local Network ask: tests/test_python_http_server_no_lookup.py

MEASURE_DIR = str(Path(__file__).resolve().parent)
if MEASURE_DIR not in sys.path:
    sys.path.insert(0, MEASURE_DIR)

import chief_digest
import chief_health
import chief_loop_stats
import first_turn_cost
import team_eval


class TeamEvalPerfTests(unittest.TestCase):
    def test_spend_meter_incremental_and_skip_unchanged(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            proj = Path(tmp) / "projects" / "p1"
            proj.mkdir(parents=True)
            f = proj / "a.jsonl"
            f.write_text(
                json.dumps({"type": "user", "message": {"content": "hi"}}) + "\n"
                + json.dumps({"type": "assistant", "message": {"id": "m1", "model": "claude-opus-5-5", "usage": {"input_tokens": 1000, "output_tokens": 200}}}) + "\n",
                encoding="utf-8",
            )
            m = team_eval.LiveMeter([tmp])
            u1 = m.usd()
            self.assertGreater(u1, 0.0)
            self.assertEqual(m.usd(), u1)
            with open(f, "a", encoding="utf-8") as fh:
                fh.write(json.dumps({"type": "assistant", "message": {"id": "m2", "model": "claude-opus-5-5", "usage": {"input_tokens": 500, "output_tokens": 100}}}) + "\n")
            u2 = m.usd()
            self.assertGreater(u2, u1)

    def test_acpmux_ratelimit_and_leak_hits(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            ev = Path(tmp) / "sessions" / "s1" / "events"
            ev.mkdir(parents=True)
            (ev / "001.jsonl").write_text(
                json.dumps({"kind": "stdout", "at": 1, "msg": {"text": "noise"}}) + "\n"
                + json.dumps({"kind": "stderr", "at": 2, "msg": {"text": '"anthropic-ratelimit-unified-5h-utilization": "0.42"'}}) + "\n",
                encoding="utf-8",
            )
            readings = team_eval.acpmux_ratelimit(tmp)
            self.assertEqual(len(readings), 1)
            self.assertAlmostEqual(readings[0]["5h_utilization"], 0.42)
            task = {"reference_pr": 12345, "reference": "abcdef1234567890"}
            hits = team_eval.leak_hits([("a", "fixed #12345"), ("b", "ts=123456"), ("c", "sha abcdef123")], task)
            self.assertEqual(hits, [{"where": "a", "needle": "12345"}, {"where": "c", "needle": "abcdef123"}])

    def test_lock_holders_linux_and_mock_safety(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            lock = Path(tmp) / "test.lock"
            with open(lock, "wb") as fh:
                fh.write(b"x")
                fh.flush()
                if sys.platform.startswith("linux"):
                    self.assertIn(os.getpid(), team_eval.lock_holders(str(lock)))
                fake = subprocess.CompletedProcess([], 0, stdout="4242\n", stderr="")
                with mock.patch.object(team_eval.subprocess, "run", return_value=fake) as mrun:
                    self.assertEqual(team_eval.lock_holders(str(lock)), [4242])
                    mrun.assert_called_once()


class FirstTurnCostKeepAliveTests(unittest.TestCase):
    def test_count_reuses_keep_alive_connection_and_respects_mock(self) -> None:
        conns = []

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"
            def log_message(self, *_):
                pass
            def do_POST(self):
                conns.append(self.client_address)
                n = int(self.headers.get("Content-Length", "0"))
                _ = self.rfile.read(n)
                body = json.dumps({"input_tokens": 1234}).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

        srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        t = threading.Thread(target=srv.serve_forever, daemon=True)
        t.start()
        try:
            with tempfile.TemporaryDirectory() as tmp:
                for i in range(6):
                    head = {"method": "POST", "path": "/v1/messages", "headers": {"anthropic-version": "2023-06-01"}}
                    body = {"model": "claude-opus-5-5", "messages": [{"role": "user", "content": f"hi {i}"}],
                            "tools": [{"name": "mcp__cmux__ping"}]}
                    (Path(tmp) / f"{i:02d}.req.json").write_bytes(
                        (json.dumps(head) + "\n" + json.dumps(body)).encode()
                    )
                url = f"http://127.0.0.1:{srv.server_address[1]}"
                buf = io.StringIO()
                with mock.patch.object(sys, "stdout", buf):
                    rc = first_turn_cost.count(tmp, url, limit=5000, timeout=10)
                self.assertEqual(rc, 0)
                self.assertEqual(len(conns), 6)
                self.assertEqual(len(set(conns)), 1)

                mock_calls = []

                class FakeResp(io.BytesIO):
                    def __enter__(self): return self
                    def __exit__(self, *a): pass

                def fake_urlopen(req, timeout=None):
                    mock_calls.append(req.full_url)
                    return FakeResp(b'{"input_tokens": 777}')

                with mock.patch.object(first_turn_cost.urllib.request, "urlopen", side_effect=fake_urlopen), \
                     mock.patch.object(sys, "stdout", io.StringIO()):
                    rc2 = first_turn_cost.count(tmp, url, limit=5000, timeout=10)
                self.assertEqual(rc2, 0)
                self.assertEqual(len(mock_calls), 6)
        finally:
            srv.shutdown()
            srv.server_close()


class HealthLoopDigestTests(unittest.TestCase):
    def test_from_traces_and_loop_stats_and_digest(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tr = Path(tmp) / "traces"
            tr.mkdir()
            (tr / "2026-12-25.jsonl").write_text(
                json.dumps({"ev": "delta", "ts": 1000, "text": "x"}) + "\n"
                + json.dumps({"ev": "turn.end", "ts": 2000, "status": "ok", "ms": 500, "ttft_ms": 100}) + "\n"
                + json.dumps({"ev": "tool", "ts": 2100, "name": "bad", "error": {"prefix": "No such tool"}}) + "\n",
                encoding="utf-8",
            )
            res = chief_health.from_traces(str(tr), 1500)
            self.assertEqual(res["turns"], 1)
            self.assertEqual(res["tool_calls"], 1)
            self.assertEqual(res["no_such_tool"], 1)

            loaded = list(chief_loop_stats.load([str(tr / "2026-12-25.jsonl")], chief_loop_stats._WANTED_EV_TOKENS))
            self.assertEqual([e["ev"] for e in loaded], ["turn.end", "tool"])
            self.assertEqual(chief_loop_stats.trigger({"sources": [], "messages": [{"text": "[a12] done"}]}), "report")

            hlog = Path(tmp) / "host.log"
            hlog.write_text(
                "2026-12-25 10:00:00.123 info unrelated\n"
                "2026-12-25 10:00:01.500 optchat-chief: turn t1: the message could not reach the running turn\n",
                encoding="utf-8",
            )
            fails = chief_digest.steer_failures(str(hlog), dt.timezone.utc)
            self.assertEqual(len(fails), 1)
            self.assertEqual(fails[0], dt.datetime(2026, 12, 25, 10, 0, 1, 500000, tzinfo=dt.timezone.utc))


if __name__ == "__main__":
    unittest.main()
