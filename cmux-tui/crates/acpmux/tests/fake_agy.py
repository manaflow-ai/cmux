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

STEER_MODE = os.environ.get("FAKE_AGY_STEER") in ("1", "text")
STREAM_MODE = os.environ.get("FAKE_AGY_STREAM_MODE", "")
STREAM_GATE = os.environ.get("FAKE_AGY_STREAM_GATE", "")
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
        if STREAM_MODE == "queue_after_turn":
            if len(seen) == 1:
                pending.append(mid)
                update1 = {
                    "sessionUpdate": "agent_message_chunk",
                    "content": {
                        "type": "text",
                        "text": "Froze immediately on exit with **0 µs guest CPU over",
                    },
                }
                send({"jsonrpc": "2.0", "method": "session/update",
                      "params": {"sessionId": "agy-1", "update": update1}})
                def finish_stream(prompt_id):
                    while STREAM_GATE and not os.path.exists(STREAM_GATE):
                        time.sleep(0.01)
                    update2 = {
                        "sessionUpdate": "agent_message_chunk",
                        "content": {"type": "text", "text": " 2s** • POST /hint"},
                    }
                    send({"jsonrpc": "2.0", "method": "session/update",
                          "params": {"sessionId": "agy-1", "update": update2}})
                    send({"jsonrpc": "2.0", "id": prompt_id, "result": {"stopReason": "end_turn"}})
                    if prompt_id in pending:
                        pending.remove(prompt_id)
                threading.Thread(target=finish_stream, args=(mid,), daemon=True).start()
            else:
                record("turn2 " + text)
                update = {
                    "sessionUpdate": "agent_message_chunk",
                    "content": {"type": "text", "text": "Addressing " + text},
                }
                send({"jsonrpc": "2.0", "method": "session/update",
                      "params": {"sessionId": "agy-1", "update": update}})
                send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
            continue
        if STREAM_MODE == "midstream_handoff":
            if pending:
                while pending:
                    send({"jsonrpc": "2.0", "id": pending.pop(0), "result": {"stopReason": "end_turn"}})
                record("steer " + text)
                # Mirror real `agy acp`: Gemini finishes its in-flight sentence first, then thinks
                # (cuts_reply), then replies to the steer.
                send({"jsonrpc": "2.0", "method": "session/update", "params": {
                    "sessionId": "agy-1",
                    "update": {
                        "sessionUpdate": "agent_message_chunk",
                        "content": {"type": "text", "text": " 2s** • POST /hint"},
                    },
                }})
                send({"jsonrpc": "2.0", "method": "session/update", "params": {
                    "sessionId": "agy-1",
                    "update": {
                        "sessionUpdate": "agent_thought_chunk",
                        "content": {"type": "text", "text": "considering " + text},
                    },
                }})
                send({"jsonrpc": "2.0", "method": "session/update", "params": {
                    "sessionId": "agy-1",
                    "update": {
                        "sessionUpdate": "agent_message_chunk",
                        "content": {"type": "text", "text": "Addressing " + text},
                    },
                }})
                send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
            else:
                pending.append(mid)
                send({"jsonrpc": "2.0", "method": "session/update", "params": {
                    "sessionId": "agy-1",
                    "update": {
                        "sessionUpdate": "agent_message_chunk",
                        "content": {
                            "type": "text",
                            "text": "Froze immediately on exit with **0 µs guest CPU over",
                        },
                    },
                }})
            continue
        if STREAM_MODE == "after_usage_steer":
            if pending:
                while pending:
                    send({"jsonrpc": "2.0", "id": pending.pop(0), "result": {"stopReason": "end_turn"}})
                record("steer " + text)
                send({"jsonrpc": "2.0", "method": "session/update", "params": {
                    "sessionId": "agy-1",
                    "update": {
                        "sessionUpdate": "agent_message_chunk",
                        "content": {"type": "text", "text": "Addressing " + text},
                    },
                }})
                send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
            else:
                pending.append(mid)
                send({"jsonrpc": "2.0", "method": "session/update", "params": {
                    "sessionId": "agy-1",
                    "update": {
                        "sessionUpdate": "agent_message_chunk",
                        "content": {
                            "type": "text",
                            "text": "Launching Wave 60B and waiting on subagents.",
                        },
                    },
                }})
                send({"jsonrpc": "2.0", "method": "session/update", "params": {
                    "sessionId": "agy-1",
                    "update": {
                        "sessionUpdate": "usage_update",
                        "used": 12000,
                        "size": 1000000,
                        "_meta": {"antigravity": {"turnUsage": {"inputTokens": 12000, "outputTokens": 250}}},
                    },
                }})
            continue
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
            if os.environ.get("FAKE_AGY_STEER") == "1":
                tool = {
                    "sessionUpdate": "tool_call",
                    "toolCallId": "work-%d" % len(seen),
                    "title": "work",
                    "status": "in_progress",
                }
                send({"jsonrpc": "2.0", "method": "session/update",
                      "params": {"sessionId": "agy-1", "update": tool}})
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
