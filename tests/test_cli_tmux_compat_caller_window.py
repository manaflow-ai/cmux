#!/usr/bin/env python3
"""tmux-compat resolves the caller's own `@window_id` when its workspace sits in
a cmux window that is not frontmost (#72961).

A `workspace.list` with no selector answers for the frontmost window. The fake
app below has the caller's workspace in a second window, so the CLI only finds
it when it asks for the caller's window.
"""

from __future__ import annotations

import json
import socketserver
import subprocess
import tempfile
import threading
from pathlib import Path

from claude_teams_test_utils import resolve_cmux_cli, socket_request_method, stable_tmux_numeric_id
from fake_socket_env import cli_environment, unwrap_capability
from tmux_compat_polling_fixture import PANE_ID, WORKSPACE_ID, FakeCmuxState

CALLER_WINDOW_ID = "22222222-2222-4222-8222-222222222222"
FRONT_WINDOW_ID = "55555555-5555-4555-8555-555555555555"
FRONT_WORKSPACE_ID = "88888888-8888-4888-8888-888888888888"
CALLER_WINDOW = "@" + stable_tmux_numeric_id(WORKSPACE_ID)
CALLER_PANE = "%" + stable_tmux_numeric_id(PANE_ID)


class TwoWindowState(FakeCmuxState):
    """The caller's workspace lives in a window behind the frontmost one."""

    def __init__(self) -> None:
        super().__init__()
        self.list_params: list[dict[str, object]] = []

    def handle(self, method: str, params: dict[str, object]) -> dict[str, object]:
        if method != "workspace.list":
            return super().handle(method, params)
        self.list_params.append(dict(params))
        if params.get("workspace_id") == WORKSPACE_ID or params.get("window_id") == CALLER_WINDOW_ID:
            return {
                "window_id": CALLER_WINDOW_ID,
                "workspaces": [
                    {"id": WORKSPACE_ID, "ref": "workspace:1", "index": 0, "title": "caller"},
                ],
            }
        return {
            "window_id": FRONT_WINDOW_ID,
            "workspaces": [
                {"id": FRONT_WORKSPACE_ID, "ref": "workspace:3", "index": 0, "title": "front"},
            ],
        }


class FakeCmuxHandler(socketserver.StreamRequestHandler):
    def handle(self) -> None:
        while True:
            line = self.rfile.readline()
            if not line:
                return
            request = json.loads(unwrap_capability(line.decode("utf-8")))
            method = socket_request_method(request)
            if method is None:
                self.wfile.write(b"ERROR: malformed request\n")
                self.wfile.flush()
                continue
            try:
                result = self.server.state.handle(method, request.get("params") or {})  # type: ignore[attr-defined]
                response = {"ok": True, "result": result, "id": request.get("id")}
            except RuntimeError as exc:
                response = {
                    "ok": False,
                    "error": {"code": "internal_error", "message": str(exc)},
                    "id": request.get("id"),
                }
            self.wfile.write((json.dumps(response) + "\n").encode("utf-8"))
            self.wfile.flush()


class FakeCmuxUnixServer(socketserver.ThreadingUnixStreamServer):
    allow_reuse_address = True
    daemon_threads = True

    def __init__(self, socket_path: str, state: TwoWindowState) -> None:
        self.state = state
        super().__init__(socket_path, FakeCmuxHandler)


def run_compat(cli_path: str, args: list[str], state: TwoWindowState) -> subprocess.CompletedProcess[str]:
    with tempfile.TemporaryDirectory(prefix="cmux-tmux-window-") as td:
        tmp = Path(td)
        home = tmp / "home"
        home.mkdir()
        socket_path = tmp / "fake.sock"
        server = FakeCmuxUnixServer(str(socket_path), state)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        env = cli_environment(
            socket_path,
            home=home,
            CMUX_WORKSPACE_ID=WORKSPACE_ID,
            TMUX_PANE=CALLER_PANE,
        )
        try:
            return subprocess.run(
                [cli_path, "--socket", str(socket_path), "__tmux-compat", *args],
                capture_output=True,
                text=True,
                check=False,
                env=env,
                timeout=30,
            )
        finally:
            server.shutdown()
            server.server_close()
            thread.join(timeout=2)


def fail(message: str, proc: subprocess.CompletedProcess[str], state: TwoWindowState) -> int:
    print(f"FAIL: {message}")
    print(f"exit={proc.returncode}")
    print(f"stdout={proc.stdout.strip()}")
    print(f"stderr={proc.stderr.strip()}")
    print(f"workspace.list params={state.list_params}")
    return 1


def main() -> int:
    try:
        cli_path = resolve_cmux_cli()
    except Exception as exc:
        print(f"FAIL: {exc}")
        return 1

    # Claude Code's TmuxBackend counts panes with `list-panes -t <its own window_id>`.
    state = TwoWindowState()
    panes = run_compat(cli_path, ["list-panes", "-t", CALLER_WINDOW, "-F", "#{pane_id}"], state)
    if panes.returncode != 0 or panes.stdout.strip() != CALLER_PANE:
        return fail(f"list-panes -t {CALLER_WINDOW} did not list the caller's pane", panes, state)

    state = TwoWindowState()
    shown = run_compat(cli_path, ["display-message", "-p", "#{window_id} #{window_index} #{window_name}"], state)
    if shown.returncode != 0 or shown.stdout.strip() != f"{CALLER_WINDOW} 0 caller":
        return fail("display-message did not report the caller's window index and name", shown, state)

    state = TwoWindowState()
    listed = run_compat(cli_path, ["list-windows", "-F", "#{window_id} #{window_name}"], state)
    if listed.returncode != 0 or f"{CALLER_WINDOW} caller" not in listed.stdout.splitlines():
        return fail("list-windows did not list the caller's own window", listed, state)

    print("PASS: tmux-compat resolves the caller's window outside the frontmost cmux window")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
