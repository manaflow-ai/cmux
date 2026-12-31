"""Time one new chat's first turn through an acpmux daemon (ACPMUX_SOCKET): `initialize`, `session/new` for
FOLDER, then `session/prompt`, up to the first `session/update` and the end of the prompt. Prints one JSON
line (ms from the start of `initialize`). Used by first-turn-ab.sh.
    first-turn-ab-client.py FOLDER ARM"""

import json
import os
import socket
import sys
import time


def main():
    folder, arm = sys.argv[1], sys.argv[2]
    os.makedirs(folder, exist_ok=True)
    sock = socket.socket(socket.AF_UNIX)
    sock.connect(os.environ["ACPMUX_SOCKET"])
    reader = sock.makefile()
    began = time.monotonic()
    ms = lambda: round((time.monotonic() - began) * 1000)
    row = {"arm": arm, "ok": False}

    def send(method, params, rid):
        sock.sendall((json.dumps({"jsonrpc": "2.0", "id": rid, "method": method, "params": params}) + "\n").encode())

    def wait(rid, on_update=None):
        while True:
            line = reader.readline()
            if not line:
                raise SystemExit("the daemon closed the connection")
            msg = json.loads(line)
            if msg.get("method") == "session/update" and on_update:
                on_update()
            if msg.get("id") == rid and ("result" in msg or "error" in msg):
                return msg

    send("initialize", {"protocolVersion": 1, "clientCapabilities": {}}, 1)
    wait(1)
    row["init_ms"] = ms()
    meta = {"acpmux": {"harness": "claude", "policy": "ask"}}
    send("session/new", {"cwd": folder, "mcpServers": [], "_meta": meta}, 2)
    new = wait(2)
    row["session_new_ms"] = ms()
    if "result" not in new:
        row["error"] = new.get("error")
        print(json.dumps(row), flush=True)
        return
    sid = new["result"]["sessionId"]
    send("session/prompt", {"sessionId": sid, "prompt": [{"type": "text", "text": "Reply with the single word ok."}]}, 3)

    def first():
        row.setdefault("first_update_ms", ms())

    done = wait(3, first)
    row["turn_end_ms"] = ms()
    row["ok"] = "result" in done and "first_update_ms" in row
    if not row["ok"]:
        row["error"] = done.get("error")
    print(json.dumps(row), flush=True)


if __name__ == "__main__":
    main()
