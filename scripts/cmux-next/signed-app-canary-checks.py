#!/usr/bin/env python3
"""The canary checks of smoke-signed-app-cli.sh --canary, on a running signed app.

Runs against a Release bundle, so it uses only what a Release control socket
serves (no debug.* method): snapshot.get for windows and tabs, the bundled CLI
for the New Tab, and the app's own acpmux daemon for an agent session. The
agent is acpmux's test agent (cmux-tui/crates/acpmux/tests/fake_agent.py),
registered in the scratch ACPMUX_HOME config the smoke wrote, so no account or
network is needed. The control and acpmux clients are the readiness soak's
(bench_idle.Client, readiness-soak.py Acpmux).

  signed-app-canary-checks.py --socket S --cli CLI --acpmux-home H --harness ID --cwd DIR

Prints one `ok:` line per check and exits 1 on the first failure.
"""
from __future__ import annotations

import argparse
import importlib.util
import json
import os
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from bench_idle import Client  # noqa: E402

_spec = importlib.util.spec_from_file_location("readiness_soak", os.path.join(HERE, "readiness-soak.py"))
soak = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(soak)

PROMPT = "cmux nightly canary ping"

# The CLI's ordinary waiting action timeout is 45s (cli/app.rs), and
# not-run refusals are retried inside its own budget (cli/app/run.rs).
# Keep the existing 30s user-journey acceptance limit; give a failing
# call enough time to return its structured refusal before killing it.
NEW_PAGE_BUDGET_SECONDS = 30
NEW_PAGE_DIAGNOSTIC_TIMEOUT = 55


class Failed(Exception):
    pass


def wait(condition, seconds, step=0.5):
    deadline = time.monotonic() + seconds
    while True:
        value = condition()
        if value or time.monotonic() >= deadline:
            return value
        time.sleep(step)


def snapshot(socket_path, *, timeout=10):
    reply = Client(socket_path, timeout=timeout).call("snapshot.get")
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


def agent_turn(acpmux_home, harness, cwd, timeout):
    """Start a session of the test agent in the app's own acpmux and prompt it once; the
    session id once the agent's reply is in the session's events."""
    acp = soak.Acpmux(soak.acpmux_socket(acpmux_home))
    if not wait(lambda: "error" not in (acp.call("_acpmux/status", timeout=3) or {"error": 1}), timeout, 1):
        raise Failed(f"the app's acpmux did not answer within {timeout:.0f}s")
    acp.call("_acpmux/reload_config")
    acp.call("acp.trust.set", {"cwd": cwd, "level": "trusted"})
    created = acp.call("session/new", {"cwd": cwd, "mcpServers": [],
                                       "_meta": {"acpmux": {"harness": harness}}}) or {}
    session = created.get("sessionId")
    if not session:
        raise Failed(f"session/new: {str(created)[:400]}")
    print(f"ok: agent session {session} started")
    answered = acp.call("session/prompt", {"sessionId": session, "prompt": [{"type": "text", "text": PROMPT}]},
                        timeout=timeout)
    if not isinstance(answered, dict) or "error" in answered:
        raise Failed(f"session/prompt: {str(answered)[:400]}")
    # A partial echo can survive a cancelled turn or a lost JSON-RPC reply.
    # The deterministic agent's normal prompt must finish with end_turn.
    if answered.get("stopReason") != "end_turn":
        raise Failed(f"session/prompt did not finish normally (stopReason {answered.get('stopReason')!r})")

    def reply():
        page = acp.call("_acpmux/events", {"sessionId": session}) or {}
        text = []
        for event in page.get("events", []) if isinstance(page, dict) else []:
            msg = event.get("msg") or {}
            update = msg.get("params", {}).get("update") or msg.get("update") or {}
            if update.get("sessionUpdate") == "agent_message_chunk":
                text.append((update.get("content") or {}).get("text", ""))
        return PROMPT in "".join(text)
    if not wait(reply, 20):
        raise Failed("the agent's reply is not in the session's events")
    print(f"ok: the agent answered the prompt (stopReason {answered.get('stopReason')})")
    return session


def new_page(cli, socket_path):
    # Match smoke-signed-app-cli.sh's cli() isolation. This direct Python
    # invocation otherwise inherits terminal context from the runner's shell.
    env = dict(os.environ)
    for key in ("CMUX_WORKSPACE_ID", "CMUX_SURFACE_ID", "CMUX_TAB_ID", "CMUX_PANEL_ID",
                "CMUX_SOCKET_PASSWORD", "CMUX_TUI_SOCKET", "CMUX_TAG", "CMUX_BUNDLE_ID"):
        env.pop(key, None)
    env["CMUX_SOCKET_PATH"] = socket_path
    started = time.monotonic()
    made = subprocess.run([cli, "--app-socket", socket_path, "--json", "tab", "new-page"],
                          env=env, capture_output=True, text=True, timeout=NEW_PAGE_DIAGNOSTIC_TIMEOUT)
    elapsed = time.monotonic() - started
    if made.returncode != 0:
        detail = " | ".join(part.strip()[-400:] for part in (made.stdout, made.stderr) if part.strip())
        raise Failed(f"cmux tab new-page exited {made.returncode} after {elapsed:.1f}s: {detail}")
    if elapsed > NEW_PAGE_BUDGET_SECONDS:
        raise Failed(f"cmux tab new-page answered after {elapsed:.1f}s (budget {NEW_PAGE_BUDGET_SECONDS}s)")


def ensure_code(failure):
    # DaemonLauncher.parseEnsure wraps the command's stderr as "exit N: ...".
    # Only the CLI's known local_owner::EnsureError codes may leave the snapshot.
    status, _, detail = failure.partition(": exit ")
    if status != "cmux-tui server ensure failed":
        return "other"
    _, _, stderr = detail.partition(": ")
    line = next((s for s in reversed(stderr.splitlines()) if s.lstrip().startswith("{")), "")
    try:
        reply = json.loads(line)
    except (ValueError, RecursionError):
        return "other"
    code = reply.get("code") if isinstance(reply, dict) else None
    if code in ("server.spawn_failed", "server.unavailable", "server.restore_timeout",
                "server.busy", "server.wrong_owner", "server.different_session",
                "server.different_state", "server.invalid_identity", "server.unsupported_protocol"):
        return code
    return "other"


def daemon_status(snap):
    # ControlTopology+JSON.swift and DaemonError.description. A snapshot contains
    # user data and a startup error can include paths or subprocess output.
    topology = snap.get("topology") if isinstance(snap, dict) else None
    if not isinstance(topology, dict):
        return "daemon_state=unknown daemon_failure=unknown"
    state = topology.get("daemon_state")
    if state not in ("connecting", "connected", "disconnected", "failed"):
        state = "unknown"
    failure = topology.get("daemon_failure")
    reason = "unspecified" if failure else "none"
    for prefix, kind in (("cmux-tui server ensure failed:", "ensure_failed"),
                         ("cmux-tui session restore timed out:", "restore_timeout"),
                         ("timed out:", "timeout"), ("connect ", "connect_failed"),
                         ("cmux-tui connection closed:", "connection_closed"),
                         ("cmux-tui binary not found", "binary_missing"),
                         ("socket path exceeds sun_path:", "socket_too_long"),
                         ("socket is served by ", "wrong_server")):
        if isinstance(failure, str) and failure.startswith(prefix):
            reason = kind
            break
    status = f"daemon_state={state} daemon_failure={reason}"
    if reason == "ensure_failed":
        status += f" ensure_code={ensure_code(failure)}"
    return status


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--socket", required=True)
    parser.add_argument("--cli", required=True)
    parser.add_argument("--acpmux-home", required=True)
    parser.add_argument("--harness", required=True)
    parser.add_argument("--cwd", required=True)
    parser.add_argument("--timeout", type=float, default=60)
    args = parser.parse_args(argv)
    try:
        window = wait(lambda: visible_window(args.socket), args.timeout)
        if not window:
            raise Failed(f"no visible window within {args.timeout:.0f}s")
        print(f"ok: window {window.get('id')} is visible")

        initial = snapshot(args.socket)
        before = tabs(initial)
        try:
            new_page(args.cli, args.socket)
        except (Failed, OSError, ValueError, subprocess.TimeoutExpired):
            # Ping and identify can pass before the daemon is ready (#22648).
            # Never retry the mutation or replace its refusal with a probe error.
            print(f"before New Tab: {daemon_status(initial)}", file=sys.stderr)
            try:
                status = daemon_status(snapshot(args.socket, timeout=1))
            except (Failed, OSError, ValueError, AttributeError, TypeError):
                status = "snapshot unavailable"
            print(f"after New Tab failure: {status}", file=sys.stderr)
            raise
        new = wait(lambda: {k: v for k, v in tabs(snapshot(args.socket)).items() if k not in before}, 20)
        if not new:
            raise Failed("cmux tab new-page answered but no new tab is in snapshot.get")
        tab = next(iter(new.values()))
        print(f"ok: New Tab {tab.get('id')} (kind {tab.get('kind')}, page {tab.get('page')}, title {tab.get('title')!r})")

        agent_turn(args.acpmux_home, args.harness, args.cwd, args.timeout)
    except (Failed, OSError, ValueError, subprocess.TimeoutExpired) as error:
        print(f"FAIL: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
