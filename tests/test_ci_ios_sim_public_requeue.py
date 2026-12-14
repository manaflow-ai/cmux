#!/usr/bin/env python3
"""scripts/ci/ios_sim_public.py gives a requeued step its own run budget.

Kit run 46252208967: step 79149d2e31466a8f551a648d ran, was requeued at 1277 s, ran again at 1486 s, and the client
gave up at 2400 s from submit while the retry ran; Linux finished it 6 min later and the job had no verdict. This
runs the real client against a local route that runs, requeues, runs again and finishes, with budgets in seconds.
"""

from __future__ import annotations

import http.server
import json
import os
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind, a macOS Local Network ask: tests/test_python_http_server_no_lookup.py
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind (Local Network prompt): tools/test_python_http_server_no_lookup.py

ROOT = Path(__file__).resolve().parents[1]
CLIENT = ROOT / "scripts" / "ci" / "ios_sim_public.py"


class Handler(http.server.BaseHTTPRequestHandler):
    # The route's state by wall time since the submit, not by poll count: on a loaded runner each poll costs more than
    # its 0.1 s, and a count-based schedule stretched a 1.2 s run past the 2 s budget (cmux#81847's land gate, 2026-12-12).
    schedule: list[tuple[str, float]] = []
    started = 0.0

    def log_message(self, *args) -> None:
        pass

    def _json(self, body: dict) -> None:
        data = json.dumps(body).encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self) -> None:  # the OIDC token request
        self._json({"value": "tok"})

    def do_POST(self) -> None:
        op = json.loads(self.rfile.read(int(self.headers.get("Content-Length") or 0)))["op"]
        if op == "submit":
            Handler.started = time.monotonic()
            self._json({"step": "s" * 24, "state": "running"})
            return
        at, state = time.monotonic() - Handler.started, Handler.schedule[-1][0]
        for name, seconds in Handler.schedule:
            if at < seconds:
                state = name
                break
            at -= seconds
        self._json({"state": state, **({"exit_code": 0} if state == "done" else {})})


class RequeueTest(unittest.TestCase):
    def setUp(self) -> None:
        self.srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=self.srv.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True).start()
        base = f"http://127.0.0.1:{self.srv.server_address[1]}"
        self.env = {**os.environ, "CMUX_IOS_SIM_PUBLIC": f"{base}/github/ios-sim",
                    "ACTIONS_ID_TOKEN_REQUEST_URL": f"{base}/token", "ACTIONS_ID_TOKEN_REQUEST_TOKEN": "b"}
        self.tmp = tempfile.TemporaryDirectory()

    def tearDown(self) -> None:
        self.srv.shutdown()
        self.srv.server_close()
        self.tmp.cleanup()

    def run_client(self, *budget: str) -> subprocess.CompletedProcess:
        return subprocess.run([sys.executable, "-I", str(CLIENT), "run", "--products", "p", "--out",
                               str(Path(self.tmp.name) / "r.tgz"), "--poll", "0.1", *budget],
                              env=self.env, capture_output=True, text=True, timeout=60)

    def test_a_requeued_step_gets_a_fresh_run_budget(self) -> None:
        # 1.2 s running, 0.6 s queued, 1.2 s running, then done: 2.4 s running in all, over one 2 s budget, while each
        # run stays under it. The 0.8 s left per run is room for the polls' own calls (two requests each, a token and
        # the poll) on a loaded runner: with 0.3 s it went red there (cmux-infra#2577's guard run).
        Handler.schedule = [("running", 1.2), ("queued", 0.6), ("running", 1.2), ("done", 0)]
        r = self.run_client("--timeout", "2", "--queue-timeout", "1", "--total", "30")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("done, exit 0", r.stdout)

    def test_one_run_past_its_budget_has_no_verdict(self) -> None:
        Handler.schedule = [("running", 4.0), ("done", 0)]
        r = self.run_client("--timeout", "1", "--queue-timeout", "1", "--total", "30")
        self.assertEqual(r.returncode, 3, r.stdout + r.stderr)
        self.assertIn("running for 1.0 s", r.stderr)

    def test_requeues_stop_at_the_total(self) -> None:
        Handler.schedule = [("running", 0.5), ("queued", 0.5)] * 20 + [("done", 0)]
        r = self.run_client("--timeout", "1", "--queue-timeout", "1", "--total", "2")
        self.assertEqual(r.returncode, 3, r.stdout + r.stderr)
        self.assertIn("in all", r.stderr)

    def test_a_long_queue_is_a_queue_timeout(self) -> None:
        Handler.schedule = [("queued", 4.0), ("done", 0)]
        r = self.run_client("--timeout", "5", "--queue-timeout", "1", "--total", "30")
        self.assertEqual(r.returncode, 4, r.stdout + r.stderr)


if __name__ == "__main__":
    unittest.main()
