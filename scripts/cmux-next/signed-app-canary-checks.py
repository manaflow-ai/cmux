#!/usr/bin/env python3
"""The canary checks of smoke-signed-app-cli.sh --canary, on a running signed app.

Runs against a Release bundle, so it uses only what a Release control socket
serves (no debug.* method): snapshot.get for windows and tabs, and the bundled
CLI for the New Tab. The control client is bench_idle.Client.

  signed-app-canary-checks.py --socket S --cli CLI

Prints one `ok:` line per check and exits 1 on the first failure.
"""
from __future__ import annotations

import argparse
import os
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from bench_idle import Client  # noqa: E402


class Failed(Exception):
    pass


def wait(condition, seconds, step=0.5):
    deadline = time.monotonic() + seconds
    while True:
        value = condition()
        if value or time.monotonic() >= deadline:
            return value
        time.sleep(step)


def snapshot(socket_path):
    reply = Client(socket_path, timeout=10).call("snapshot.get")
    if "error" in reply:
        raise Failed(f"snapshot.get: {reply['error']}")
    return reply.get("result") or {}


def tabs(node):
    """Every object in any `tabs` list of the snapshot, by id."""
    found = {}
    if isinstance(node, dict):
        for key, value in node.items():
            if key == "tabs" and isinstance(value, list):
                found.update({tab["id"]: tab for tab in value if isinstance(tab, dict) and "id" in tab})
            found.update(tabs(value))
    elif isinstance(node, list):
        for value in node:
            found.update(tabs(value))
    return found


def visible_window(socket_path):
    # snapshot.get answers {topology: {windows: [{id, visible, ...}], workspaces: [...]}}
    # (ControlTopology+JSON.swift); `cmux window list` reads the same list.
    windows = (snapshot(socket_path).get("topology") or {}).get("windows") or []
    return next((w for w in windows if w.get("visible") is True), None)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--socket", required=True)
    parser.add_argument("--cli", required=True)
    # Accepted and ignored: the agent session check went with acpmux (an older smoke still passes them).
    parser.add_argument("--acpmux-home", help=argparse.SUPPRESS)
    parser.add_argument("--harness", help=argparse.SUPPRESS)
    parser.add_argument("--cwd", help=argparse.SUPPRESS)
    parser.add_argument("--timeout", type=float, default=60)
    args = parser.parse_args(argv)
    try:
        window = wait(lambda: visible_window(args.socket), args.timeout)
        if not window:
            raise Failed(f"no visible window within {args.timeout:.0f}s")
        print(f"ok: window {window.get('id')} is visible")

        before = tabs(snapshot(args.socket))
        made = subprocess.run([args.cli, "--app-socket", args.socket, "tab", "new-page"],
                              capture_output=True, text=True, timeout=30)
        if made.returncode != 0:
            raise Failed(f"cmux tab new-page exited {made.returncode}: {made.stderr.strip()[-400:]}")
        new = wait(lambda: {k: v for k, v in tabs(snapshot(args.socket)).items() if k not in before}, 20)
        if not new:
            raise Failed("cmux tab new-page answered but no new tab is in snapshot.get")
        tab = next(iter(new.values()))
        print(f"ok: New Tab {tab.get('id')} (kind {tab.get('kind')}, page {tab.get('page')}, title {tab.get('title')!r})")
    except (Failed, OSError, ValueError, subprocess.TimeoutExpired) as error:
        print(f"FAIL: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
