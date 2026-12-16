#!/usr/bin/env python3
"""Workflow read mints take a CI pool token before the build controller's routing App (cmux#69728).

2026-11-29 ~20:40Z the controller's manaflow-ai pool held 932/5000, burning 192/min: workflow steps minting
vars.GLAEDA_ROUTE_APP_ID spent the hour the controller's receiver never counted. scripts/ci/pool-token-pick.sh picks the
CI pool token (CI_POOL_TOKEN_1/2) with the most core calls over POOL_FLOOR; the routing App mint runs only when none
qualifies. These tests run the script against a local rate_limit server and hold each converted step's shape.
"""
from __future__ import annotations

import http.server
import json
import os
import subprocess
import tempfile
import threading
import re
import unittest
from pathlib import Path
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind, a macOS Local Network ask: tests/test_python_http_server_no_lookup.py
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind (Local Network prompt): tools/test_python_http_server_no_lookup.py

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/pool-token-pick.sh"
WORKFLOWS = ROOT / ".github/workflows"
LEFT = {"tok-a": 4200, "tok-b": 4900, "tok-low": 300, "tok-late": 4000, "tok-soon": 3000}
RESET: dict[str, int] = {}


class _RateLimit(http.server.BaseHTTPRequestHandler):
    def do_GET(self):  # noqa: N802
        token = self.headers.get("Authorization", "").removeprefix("Bearer ")
        if token not in LEFT:
            self.send_response(401)
            self.end_headers()
            return
        body = json.dumps({"resources": {"core": {"limit": 5000, "remaining": LEFT[token], "reset": RESET.get(token, 1)},
                                         "graphql": {"remaining": 1}}, "rate": {"remaining": LEFT[token]}}, indent=2)
        self.send_response(200)
        self.end_headers()
        self.wfile.write(body.encode())

    def log_message(self, *_):
        pass


class PoolTokenPickTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), _RateLimit)
        threading.Thread(target=cls.server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True).start()

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()

    def pick(self, tokens: str, floor: str = "1000") -> str:
        with tempfile.NamedTemporaryFile("r") as out:
            env = {"PATH": os.environ["PATH"], "POOL_TOKENS": tokens, "POOL_FLOOR": floor, "GITHUB_OUTPUT": out.name,
                   "RATE_LIMIT_URL": f"http://127.0.0.1:{self.server.server_port}/rate_limit"}
            subprocess.run(["bash", str(SCRIPT)], env=env, check=True, capture_output=True, timeout=60)
            return out.read()

    def test_the_pool_token_with_the_most_core_calls_left_wins(self):
        self.assertEqual(self.pick("tok-a tok-b tok-low"), "token=tok-b\n")

    def test_an_hour_that_resets_soon_is_worth_less_than_its_count(self):
        import time
        now = int(time.time())
        RESET.update({"tok-soon": now + 3000, "tok-late": now + 300})
        try:
            self.assertIn("token=tok-late", self.pick("tok-soon tok-late"))
        finally:
            RESET.clear()

    def test_none_over_the_floor_or_unreadable_leaves_no_token_so_the_mint_runs(self):
        self.assertEqual(self.pick("tok-low revoked"), "")
        self.assertEqual(self.pick("tok-a tok-b", floor="4950"), "")
        self.assertEqual(self.pick(" "), "")  # secrets unset in a fork: both expand empty

    def test_each_converted_mint_runs_only_when_the_pool_gave_nothing(self):
        converted = 0
        for wf in sorted(WORKFLOWS.glob("*.yml")):
            text = wf.read_text()
            for chunk in text.split("- name: Take a CI pool token over the routing App (")[1:]:
                sid = chunk.split(")", 1)[0]
                converted += 1
                with self.subTest(workflow=wf.name, step=sid):
                    step = chunk.split("- name:", 1)[0]
                    # A step may reuse an earlier step's picker as a YAML alias (`run: *NAME`): check the anchored text.
                    alias = re.search(r"run: \*([\w-]+)", step)
                    if alias:
                        anchored = text.split(f"run: &{alias.group(1)} |", 1)
                        self.assertEqual(len(anchored), 2, f"no anchor {alias.group(1)}")
                        step += anchored[1].split("- name:", 1)[0]
                    # a job with no checkout before the step can't run the script, so it carries the picker inline,
                    # masked like the script's output
                    if "run: bash scripts/ci/pool-token-pick.sh" not in step:
                        self.assertIn('echo "::add-mask::$best"; echo "token=$best" >> "$GITHUB_OUTPUT"', step)
                        self.assertIn('-gt "$POOL_FLOOR"', step)
                    self.assertIn(f"steps.{sid}-pool.outputs.token == ''", text)
                    self.assertIn(f"id: {sid}-mint", text)
                    self.assertIn(f"MINT: ${{{{ steps.{sid}-mint.outputs.token }}}}", text)
                    self.assertIn(f"id: {sid}\n", text)
        self.assertGreaterEqual(converted, 8)


if __name__ == "__main__":
    unittest.main()
