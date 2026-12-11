#!/usr/bin/env python3
"""Several cua-driver calls in one `cua-driver mcp` session, for persona-walk-p2.sh.

Each `cua-driver call` is a process and a driver session of its own. That costs two things a person's input never
pays:
  - about 2 s a call on a display worker, so `keys ctrl c` twice reached Claude Code about 3 s apart, past its
    double-press window: Claude stayed (run 7ad8763e, 19:17:31Z), though `/exit` then got out at once;
  - element tokens are per session, so a token one call read is stale in the next: the needs-you click was refused
    `stale_element_token` in the same second as its read (run 7ad8763e, 19:18:11Z).

Usage:
  persona-walk-cua-session.py DRIVER keys PID WID N GAP_S KEY...   press one shortcut N times, GAP_S apart
  persona-walk-cua-session.py DRIVER press-ax PID WID AX           read the window, press the element whose AX id is AX
  persona-walk-cua-session.py DRIVER press-label PID WID TEXT      read the window, press the button titled TEXT
Prints one JSON line per call answer; exits 1 on a refusal (its answer printed first), 2 on a usage error.
"""
from __future__ import annotations

import json
import re
import subprocess
import sys
import time

TIMEOUT = 30.0


class Session:
    def __init__(self, driver: str):
        self.ids = 0
        self.proc = subprocess.Popen([driver, "mcp"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                     stderr=subprocess.DEVNULL, universal_newlines=True, bufsize=1)
        self.rpc("initialize", {"protocolVersion": "2024-11-05", "capabilities": {},
                                "clientInfo": {"name": "persona-walk", "version": "1"}})
        self.rpc("notifications/initialized", notify=True)

    def rpc(self, method, params=None, notify=False):
        msg = {"jsonrpc": "2.0", "method": method}
        if params is not None:
            msg["params"] = params
        if not notify:
            self.ids += 1
            msg["id"] = self.ids
        self.proc.stdin.write(json.dumps(msg) + "\n")
        self.proc.stdin.flush()
        deadline = time.monotonic() + TIMEOUT
        while not notify:
            if time.monotonic() > deadline:
                raise RuntimeError(f"no answer to {method} in {TIMEOUT:g}s")
            line = self.proc.stdout.readline()
            if not line:
                raise RuntimeError(f"session ended at {method}")
            try:
                answer = json.loads(line)
            except ValueError:
                continue
            if isinstance(answer, dict) and answer.get("id") == self.ids:
                return answer
        return None

    def call(self, tool: str, args: dict) -> tuple[dict, bool]:
        """(answer, refused)"""
        answer = self.rpc("tools/call", {"name": tool, "arguments": args})
        result = answer.get("result") if isinstance(answer.get("result"), dict) else {}
        body = result.get("structuredContent") if isinstance(result.get("structuredContent"), dict) else None
        if body is None:
            for part in result.get("content") or []:
                if isinstance(part, dict) and part.get("type") == "text":
                    try:
                        body = json.loads(part["text"])
                    except ValueError:
                        body = {"text": part["text"]}
                    break
        body = body or {}
        refused = bool(answer.get("error") or result.get("isError") or body.get("error")
                       or "refused" in (body.get("status"), body.get("effect")))
        print(json.dumps({"tool": tool, "refused": refused, "answer": answer.get("error") or body})[:2000], flush=True)
        return body, refused

    def close(self):
        try:
            self.proc.stdin.close()
            self.proc.wait(timeout=5)
        except (OSError, subprocess.TimeoutExpired):
            self.proc.kill()  # the session this script started
            self.proc.wait()


LINE = re.compile(r'^\s*- \[(\d+)\] (AX\w+)(.*)$')


def token_for(state: dict, ax: str) -> str | None:
    """The element_token of the element whose AX identifier is AX, in this session's snapshot."""
    sid = state.get("snapshot_id")
    for raw in (state.get("tree_markdown") or "").splitlines():
        m = LINE.match(raw)
        if m and re.search(r"\bid=" + re.escape(ax) + r"(\s|\]|$)", m.group(3)):
            return f"{sid}:{m.group(1)}" if sid else None
    return None


def token_for_label(state: dict, text: str) -> str | None:
    """The element_token of the first button whose title or label is TEXT (a web page's button has no AX id)."""
    sid = state.get("snapshot_id")
    for raw in (state.get("tree_markdown") or "").splitlines():
        m = LINE.match(raw)
        if not m or m.group(2) not in ("AXButton", "AXLink"):
            continue
        rest = m.group(3)
        title = re.match(r'\s*"([^"]*)"', rest)
        label = re.match(r'\s*(?:"[^"]*"\s*)?\(([^)]*)\)', rest)
        names = [x.group(1).strip() for x in (title, label) if x]
        names += [n.strip() for x in names for n in x.split(",")]
        if text in names:
            return f"{sid}:{m.group(1)}" if sid else None
    return None


def main(argv: list[str]) -> int:
    if len(argv) < 5:
        print(__doc__, file=sys.stderr)
        return 2
    driver, verb, pid, wid = argv[0], argv[1], int(argv[2]), int(argv[3] or 0)
    base = {"pid": pid, "window_id": wid, "delivery_mode": "foreground"}
    s = Session(driver)
    try:
        if verb == "keys":
            n, gap, keys = int(argv[4]), float(argv[5]), argv[6:]
            for i in range(n):
                if i:
                    time.sleep(gap)
                if s.call("hotkey", {**base, "keys": keys})[1]:
                    return 1
            return 0
        if verb in ("press-ax", "press-label"):
            ax = argv[4]
            find = token_for if verb == "press-ax" else token_for_label
            # One read, one press on its token; a stale or missing token reads once more and presses again.
            for _ in range(2):
                state, refused = s.call("get_window_state", {"pid": pid, "window_id": wid})
                token = None if refused else find(state, ax)
                if token is None:
                    continue
                if not s.call("click", {**base, "action": "press", "element_token": token})[1]:
                    return 0
            return 1
        print(__doc__, file=sys.stderr)
        return 2
    finally:
        s.close()


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
