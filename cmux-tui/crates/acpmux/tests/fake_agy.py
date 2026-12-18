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
import time
from http.server import BaseHTTPRequestHandler, HTTPServer

RECORD = os.environ["FAKE_AGY_RECORD"]
LOCK = threading.Lock()
MAIN_ONLY_CALLS = 0
REFUSE_SECOND_MAIN_ONLY = os.environ.get("FAKE_AGY_REFUSE_SECOND_MAIN_ONLY") == "1"
FAIL_SECOND_MAIN_ONLY = os.environ.get("FAKE_AGY_FAIL_SECOND_MAIN_ONLY") == "1"
REFUSE_FIRST_THEN_ALREADY_CANCELING = (
    os.environ.get("FAKE_AGY_REFUSE_FIRST_THEN_ALREADY_CANCELING") == "1"
)
ALREADY_CANCELING = os.environ.get("FAKE_AGY_ALREADY_CANCELING") == "1"
REFUSE_MAIN_ONLY = os.environ.get("FAKE_AGY_REFUSE_MAIN_ONLY") == "1"
IGNORE_SESSION_CANCEL = os.environ.get("FAKE_AGY_IGNORE_SESSION_CANCEL") == "1"
MAIN_ONLY_DELAY_MS = int(os.environ.get("FAKE_AGY_MAIN_ONLY_DELAY_MS", "0"))
SESSION_CANCEL_DELAY_MS = int(os.environ.get("FAKE_AGY_SESSION_CANCEL_DELAY_MS", "0"))
STEER_ALREADY_READ = os.environ.get("FAKE_AGY_STEER_ALREADY_READ") == "1"
CHUNKED_STEPS = os.environ.get("FAKE_AGY_CHUNKED_STEPS") == "1"
STEPS = []


def record(line):
    with LOCK, open(RECORD, "a") as f:
        f.write(line + "\n")


def send(msg):
    with LOCK:
        sys.stdout.write(json.dumps(msg) + "\n")
        sys.stdout.flush()


class LanguageServer(BaseHTTPRequestHandler):
    def do_POST(self):
        global MAIN_ONLY_CALLS
        body = self.rfile.read(int(self.headers.get("Content-Length", "0"))).decode()
        if self.path.endswith("/CancelCascadeInvocation"):
            if MAIN_ONLY_DELAY_MS > 0:
                time.sleep(MAIN_ONLY_DELAY_MS / 1000.0)
            with LOCK:
                MAIN_ONLY_CALLS += 1
                call_num = MAIN_ONLY_CALLS
            record("main_only " + body)
            if REFUSE_MAIN_ONLY or (FAIL_SECOND_MAIN_ONLY and call_num >= 2) or (
                REFUSE_FIRST_THEN_ALREADY_CANCELING and call_num == 1
            ):
                code = 500
                out = b'{"code":"internal","message":"language server unavailable"}'
            elif (
                ALREADY_CANCELING
                or (REFUSE_SECOND_MAIN_ONLY and call_num >= 2)
                or (REFUSE_FIRST_THEN_ALREADY_CANCELING and call_num >= 2)
            ):
                code = 412
                out = b'{"code":"failed_precondition","message":"executor is already canceling"}'
            else:
                code, out = 200, b"{}"
        elif self.path.endswith("/GetCascadeTrajectorySteps"):
            with LOCK:
                payload = json.dumps({"steps": list(STEPS)}).encode()
            if CHUNKED_STEPS:
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Transfer-Encoding", "chunked")
                self.end_headers()
                mid = max(1, len(payload) // 2)
                for part in (payload[:mid], payload[mid:]):
                    if part:
                        self.wfile.write(f"{len(part):x}\r\n".encode() + part + b"\r\n")
                self.wfile.write(b"0\r\n\r\n")
                return
            code, out = 200, payload
        elif self.path.endswith("/DeleteQueuedUserInputStep"):
            req = json.loads(body or "{}")
            idx = req.get("stepIndex")
            with LOCK:
                if (
                    isinstance(idx, int)
                    and 0 <= idx < len(STEPS)
                    and STEPS[idx].get("type") == "CORTEX_STEP_TYPE_USER_INPUT"
                    and STEPS[idx].get("status") == "CORTEX_STEP_STATUS_QUEUED"
                ):
                    removed = STEPS.pop(idx)
                    ui = removed.get("userInput") or {}
                    text = ui.get("userResponse", "")
                    if text in seen:
                        seen.remove(text)
                    deleted_text = text
                    code, out = 200, b"{}"
                else:
                    deleted_text = None
                    code = 412
                    out = b'{"code":"failed_precondition","message":"step is not queued"}'
            if deleted_text is not None:
                record("delete_queued " + deleted_text)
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
        with LOCK:
            seen.append(text)
            if STEER_MODE and pending:
                status = "CORTEX_STEP_STATUS_DONE" if STEER_ALREADY_READ else "CORTEX_STEP_STATUS_QUEUED"
                STEPS.append({
                    "type": "CORTEX_STEP_TYPE_USER_INPUT",
                    "status": status,
                    "userInput": {
                        "userResponse": text,
                        "items": [{"text": text}],
                        "isQueuedMessage": True,
                    },
                })
            else:
                STEPS.append({
                    "type": "CORTEX_STEP_TYPE_USER_INPUT",
                    "status": "CORTEX_STEP_STATUS_DONE",
                    "userInput": {"userResponse": text, "items": [{"text": text}]},
                })
        if STEER_MODE and pending:
            # Mirror real `agy acp` mid-turn steering: immediately resolve the earlier open
            # prompt with `end_turn` and keep the running turn open under the newest prompt.
            while pending:
                send({"jsonrpc": "2.0", "id": pending.pop(0), "result": {"stopReason": "end_turn"}})
            record("steer " + text)
        pending.append(mid)
        if STEER_MODE and "FINISH" in text:
            with LOCK:
                reply = "done:" + ",".join(seen)
                seen.clear()
                STEPS.clear()
            update = {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": reply}}
            send({"jsonrpc": "2.0", "method": "session/update",
                  "params": {"sessionId": "agy-1", "update": update}})
            send({"jsonrpc": "2.0", "id": pending.pop(), "result": {"stopReason": "end_turn"}})
        else:
            update = {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "working"}}
            send({"jsonrpc": "2.0", "method": "session/update",
                  "params": {"sessionId": "agy-1", "update": update}})
    elif method == "session/cancel":
        record("session/cancel")
        if IGNORE_SESSION_CANCEL:
            continue
        to_cancel = list(pending)
        pending.clear()
        def finish_cancel(ids):
            if SESSION_CANCEL_DELAY_MS > 0:
                time.sleep(SESSION_CANCEL_DELAY_MS / 1000.0)
            for req_id in ids:
                send({"jsonrpc": "2.0", "id": req_id, "result": {"stopReason": "cancelled"}})
        if SESSION_CANCEL_DELAY_MS > 0:
            threading.Thread(target=finish_cancel, args=(to_cancel,), daemon=True).start()
        else:
            finish_cancel(to_cancel)
    elif mid is not None and "result" not in msg and "error" not in msg:
        send({"jsonrpc": "2.0", "id": mid, "result": {}})
