#!/usr/bin/env python3
"""A stand-in `agy acp` for acpmux tests (`src/hub/antigravity_stop_hub_tests.rs`).

It names itself Antigravity ACP Server and holds every prompt open after one "working" chunk, as
agy does while its subagents run. Like agy, it serves the language server's
CancelCascadeInvocation on a loopback HTTP port and writes that port in its log,
FAKE_AGY_LOGS/acp-server-<time>-<pid>.log. FAKE_AGY_NO_LOG=1 writes no log, as an agy acpmux
cannot reach. Each cancel it gets is appended to FAKE_AGY_RECORD, as `main_only <json body>` or
`session/cancel`. session/cancel answers the open prompt `cancelled`, as agy's tree stop does; the
main-only cancel leaves it open.
"""
import json
import os
import sys
import threading
from http.server import BaseHTTPRequestHandler, HTTPServer

RECORD = os.environ["FAKE_AGY_RECORD"]
LOCK = threading.Lock()


def record(line):
    with LOCK, open(RECORD, "a") as f:
        f.write(line + "\n")


def send(msg):
    with LOCK:
        sys.stdout.write(json.dumps(msg) + "\n")
        sys.stdout.flush()


class LanguageServer(BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", "0"))).decode()
        if self.path.endswith("/CancelCascadeInvocation"):
            record("main_only " + body)
            code, out = 200, b"{}"
        else:
            code, out = 404, b"{}"
        self.send_response(code)
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)

    def log_message(self, *args):
        pass


server = HTTPServer(("127.0.0.1", 0), LanguageServer)
threading.Thread(target=server.serve_forever, daemon=True).start()
if os.environ.get("FAKE_AGY_NO_LOG") != "1":
    logs = os.environ["FAKE_AGY_LOGS"]
    os.makedirs(logs, exist_ok=True)
    with open(os.path.join(logs, "acp-server-20261210_000000-%d.log" % os.getpid()), "w") as f:
        f.write("I1210 server.go:1478] Language server listening on random port at 1 for HTTPS (gRPC)\n")
        f.write("I1210 server.go:1486] Language server listening on random port at %d for HTTP\n"
                % server.server_port)

STEER_MODE = os.environ.get("FAKE_AGY_STEER") == "1"
pending = []
seen = []
for line in sys.stdin:
    try:
        msg = json.loads(line)
    except ValueError:
        continue
    method, mid = msg.get("method"), msg.get("id")
    if method == "initialize":
        info = {"name": "Antigravity ACP Server", "version": "0-test"}
        send({"jsonrpc": "2.0", "id": mid, "result": {
            "protocolVersion": 1, "agentInfo": info, "agentCapabilities": {"loadSession": False}}})
    elif method == "session/new":
        send({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": "agy-1"}})
    elif method == "session/prompt":
        blocks = msg.get("params", {}).get("prompt", [])
        text = " ".join(b.get("text", "") for b in blocks if isinstance(b, dict) and b.get("type") == "text").strip()
        seen.append(text)
        if STEER_MODE and pending:
            # Mirror real `agy acp` mid-turn steering: immediately resolve the earlier open
            # prompt with `end_turn` and keep the running turn open under the newest prompt.
            while pending:
                send({"jsonrpc": "2.0", "id": pending.pop(0), "result": {"stopReason": "end_turn"}})
            record("steer " + text)
        pending.append(mid)
        if STEER_MODE and "FINISH" in text:
            reply = "done:" + ",".join(seen)
            update = {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": reply}}
            send({"jsonrpc": "2.0", "method": "session/update",
                  "params": {"sessionId": "agy-1", "update": update}})
            send({"jsonrpc": "2.0", "id": pending.pop(), "result": {"stopReason": "end_turn"}})
            seen.clear()
        else:
            update = {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "working"}}
            send({"jsonrpc": "2.0", "method": "session/update",
                  "params": {"sessionId": "agy-1", "update": update}})
    elif method == "session/cancel":
        record("session/cancel")
        while pending:
            send({"jsonrpc": "2.0", "id": pending.pop(), "result": {"stopReason": "cancelled"}})
    elif mid is not None and "result" not in msg and "error" not in msg:
        send({"jsonrpc": "2.0", "id": mid, "result": {}})
