#!/usr/bin/env python3
"""scripts/ci/ios_sim_public.py names itself on the public route.

gh-events.cmux.com is behind Cloudflare, which answers urllib's default User-Agent with 403 "error code: 1010":
run 46240672308 (job 141285377954) read the route as down for that reason and fell back to the owned Mac. This runs
the real client's probe against a local OIDC issuer and route and checks the User-Agent the route receives.
"""

from __future__ import annotations

import http.server
import json
import os
import subprocess
import sys
import threading
import unittest
from pathlib import Path
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind, a macOS Local Network ask: tests/test_python_http_server_no_lookup.py
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind (Local Network prompt): tools/test_python_http_server_no_lookup.py

ROOT = Path(__file__).resolve().parents[1]
CLIENT = ROOT / "scripts" / "ci" / "ios_sim_public.py"


class Handler(http.server.BaseHTTPRequestHandler):
    seen: list[tuple[str, str]] = []

    def log_message(self, *args) -> None:
        pass

    def _send(self, code: int, body: bytes) -> None:
        self.send_response(code)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self) -> None:  # the OIDC token request
        self._send(200, json.dumps({"value": "tok"}).encode())

    def do_POST(self) -> None:  # the route: refuse urllib's default the way Cloudflare does
        self.rfile.read(int(self.headers.get("Content-Length") or 0))
        ua = self.headers.get("User-Agent", "")
        Handler.seen.append((self.path, ua))
        if ua.startswith("Python-urllib"):
            self._send(403, b"error code: 1010")
        else:
            self._send(200, json.dumps({"simsdk": True}).encode())


class UserAgentTest(unittest.TestCase):
    def setUp(self) -> None:
        Handler.seen = []
        self.srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=self.srv.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True).start()
        self.base = f"http://127.0.0.1:{self.srv.server_address[1]}"

    def tearDown(self) -> None:
        self.srv.shutdown()
        self.srv.server_close()

    def test_probe_sends_its_own_user_agent(self) -> None:
        env = {**os.environ, "CMUX_IOS_SIM_PUBLIC": f"{self.base}/github/ios-sim",
               "ACTIONS_ID_TOKEN_REQUEST_URL": f"{self.base}/token", "ACTIONS_ID_TOKEN_REQUEST_TOKEN": "b"}
        r = subprocess.run([sys.executable, "-I", str(CLIENT), "probe"], env=env, capture_output=True, text=True,
                           timeout=60)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(r.stdout.strip(), "true")
        self.assertEqual(Handler.seen, [("/github/ios-sim", "cmux-ios-sim-public")])


if __name__ == "__main__":
    unittest.main()
