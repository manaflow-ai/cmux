#!/usr/bin/env python3
"""An agent takes a browser tab's automation lease, for What's New clips and tours (agent-tab-take-over).

Run it in a terminal of the app being recorded: its `cmux` reaches that app's daemon. It waits (bounded) for a
browser tab whose URL contains --url-contains, opens agent session --agent on that daemon's browser host, and
evaluates one line on the tab through `tabs.use`: the host leases the tab to the session, so the page shows the
agent's border and name and keeps the person's input off it until Take Over (plans/cmux-next/automation-lease.md).
The session stays open after this script ends, so the lease does too. Prints one line: `lease <tab>` or the error.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import socket
import subprocess
import sys
import time


def cmux_json(*args: str) -> object:
    out = subprocess.run(["cmux", "--json", *args], capture_output=True, text=True, timeout=30).stdout
    try:
        return json.loads(out)
    except ValueError:
        return None


def host_socket() -> str | None:
    """The browser host socket: the app's terminals name it (CMUX_BROWSER_HOST_SOCKET, as `cmux mcp` reads it),
    else the one beside the daemon's socket (bh-<sha256(daemon socket)[:12]>)."""
    named = os.environ.get("CMUX_BROWSER_HOST_SOCKET")
    if named:
        return named if os.path.exists(named) else None
    status = cmux_json("daemon", "status")
    daemon = status.get("socket") if isinstance(status, dict) else None
    if not isinstance(daemon, str):
        return None
    leaf = "bh-" + hashlib.sha256(daemon.encode()).hexdigest()[:12]
    for folder in (os.path.dirname(daemon), "/tmp/cmux-tui-%d" % os.getuid()):
        candidate = os.path.join(folder, leaf, "browser-host.sock")
        if os.path.exists(candidate):
            return candidate
    return None


def tab_with(url_part: str) -> str | None:
    tabs = cmux_json("browser", "list")
    for tab in tabs if isinstance(tabs, list) else []:
        if isinstance(tab, dict) and url_part in str(tab.get("url")) and tab.get("tab_id"):
            return str(tab["tab_id"])
    return None


def call(sock: str, method: str, params: dict, timeout: float) -> dict:
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as conn:
        conn.settimeout(timeout)
        conn.connect(sock)
        conn.sendall((json.dumps({"id": 1, "method": method, "params": params, "origin": "mcp"}) + "\n").encode())
        buf = b""
        while not buf.endswith(b"\n"):
            chunk = conn.recv(1 << 20)
            if not chunk:
                break
            buf += chunk
    return json.loads(buf or b"{}")


def until(probe, seconds: float):
    """`probe()` once it answers, within `seconds` (a fixture's bounded wait for the app to open a tab)."""
    end = time.monotonic() + seconds
    while True:
        value = probe()
        if value or time.monotonic() >= end:
            return value
        time.sleep(0.5)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--url-contains", required=True)
    parser.add_argument("--agent", default="a12")
    parser.add_argument("--wait", type=float, default=60)
    args = parser.parse_args()
    tab = until(lambda: tab_with(args.url_contains), args.wait)
    sock = until(host_socket, args.wait)
    if not tab or not sock:
        print(f"no lease: tab {tab}, browser host {sock}", file=sys.stderr)
        return 1
    try:
        call(sock, "browser.repl.open", {"session": args.agent, "engine": "cef"}, 60)
        code = 'const p = await tabs.use(%s); await p.evaluate(() => document.title)' % json.dumps(tab)
        reply = call(sock, "browser.repl.eval", {"session": args.agent, "code": code, "timeoutMs": 20000}, 80)
    except (OSError, ValueError) as error:
        print(f"no lease: {error}", file=sys.stderr)
        return 1
    result = reply.get("result")
    if not isinstance(result, dict) or result.get("error") or reply.get("error"):
        print("no lease: " + json.dumps(reply)[:300], file=sys.stderr)
        return 1
    print(f"lease {tab}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
