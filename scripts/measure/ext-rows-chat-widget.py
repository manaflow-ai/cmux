#!/usr/bin/env python3
"""The drawing proof for the extension chat-widget NIGHTLY row.

This module stays separate from ``ext-rows-nightly.py`` so the existing routing row can
remain a cheap daemon check while the GUI row gets a real completed ACP transcript and a
pixel read-back.  The main driver should load this module and call
``row_chat_widget_drawn(ctx, ext_rows_module)`` from its ``chat_widget`` row.  The row
requires ``ctx.control``, ``ctx.app``, ``ctx.pid_file`` and ``ctx.mcp_config`` from the
isolated side instance.  The user-only ``experiments.chatWidgets`` setting must already be enabled in
the side copy. The harness only reads it; a refusal never triggers a file or RPC write.

Evidence is intentionally conjunctive.  A ready ``apps.views`` mount proves that the
extension scene was produced, while a screenshot of the same side-instance window and
Vision OCR of a marker that exists only in the widget proves that the card was drawn.
The route response alone never passes this row.
"""
from __future__ import annotations

import importlib.util
import json
import os
import shlex
import subprocess
import sys
import time
import uuid
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
CUSTOMIZE_APP = "local/customize"
HARNESS_ID = "rows-chat-widget-drawn"
WIDGET_INTERFACE = "cmux.chat.widget/1"
# How long the show asks for the opened workspace, and how often (chat-open-bench.py waits 15 s too).
SHOW_WAIT_S = 15
SHOW_POLL_S = 0.05


def prepare_test_copy_config(config: Path) -> dict:
    """Read the side-instance config without changing a user-only setting."""
    config = Path(config)
    try:
        text = config.read_text() if config.is_file() else ""
        root = json.loads(text) if text.strip() else {}
    except (OSError, ValueError) as error:
        return {"ok": False, "path": str(config), "error": f"config: {error}"}
    if not isinstance(root, dict):
        return {"ok": False, "path": str(config), "error": "config is not a JSON object"}
    experiments = root.get("experiments")
    enabled = isinstance(experiments, dict) and experiments.get("chatWidgets") is True
    return {"ok": enabled, "path": str(config), "read_only": True,
            "error": None if enabled else "user-only experiments.chatWidgets is not enabled"}


def _load(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    if spec is None or spec.loader is None:
        raise ImportError(f"cannot load {path}")
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


def _read_running_copy(ctx) -> dict:
    """Read effective settings; never retry a refusal through a mutation path."""
    reply = ctx.rpc("settings.get", {"path": "experiments.chatWidgets"}, timeout=30)
    enabled = isinstance(reply, dict) and "error" not in reply and reply.get("value") is True
    return {"ok": enabled, "via": "copy-settings-read", "reply": reply,
            "error": None if enabled else "user-only experiments.chatWidgets must already be enabled"}


def _agent_script(ctx) -> Path:
    """Write a tiny ACP harness that emits one completed tool call without the marker."""
    script = ctx.work / "chat-widget-agent.py"
    fake_agent = ROOT / "cmux-tui/crates/acpmux/tests/fake_agent.py"
    script.parent.mkdir(parents=True, exist_ok=True)
    script.write_text(
        f'''import importlib.util
import sys

FAKE = {str(fake_agent)!r}
spec = importlib.util.spec_from_file_location("fake_agent", FAKE)
fake = importlib.util.module_from_spec(spec)
assert spec.loader is not None
spec.loader.exec_module(fake)


def handle_prompt(rid, params):
    sid = params["sessionId"]
    fake.update(sid, {{"sessionUpdate": "tool_call", "toolCallId": "widget-proof-tool",
                      "title": "mcp__rowsprobe__get_thing", "kind": "execute",
                      "status": "in_progress", "rawInput": {{"command": "get thing"}}}})
    fake.update(sid, {{"sessionUpdate": "tool_call_update", "toolCallId": "widget-proof-tool",
                      "status": "completed",
                      "content": [{{"type": "content", "content": {{"type": "text",
                      "text": "rows widget proof completed"}}}}]}})
    fake.update(sid, {{"sessionUpdate": "agent_message_chunk",
                      "content": {{"type": "text", "text": "The probe completed."}}}})
    fake.send({{"jsonrpc": "2.0", "id": rid, "result": {{"stopReason": "end_turn"}}}})


fake.handle_prompt = handle_prompt
if __name__ == "__main__":
    sys.argv[0] = FAKE
    fake.main()
'''
    )
    return script


def _acpmux_socket(ctx) -> str | None:
    """Find the socket belonging to this side-instance's bundled acpmux."""
    bench = _load("chat_widget_bench_memory", ROOT / "scripts/cmux-next/bench_memory.py")
    try:
        return bench.FakeChats.acpmux_socket(str(ctx.app))
    except (OSError, RuntimeError, SystemExit):
        return None


def _remove_harness(ctx) -> dict:
    """Take the proof's harness back out of the user harness folder once the row is read.

    The profile names a script in this step's work folder, and the folder outlives the step: on a display worker the
    next step's side copy still listed `rows-chat-widget-drawn`, and the Chat move readback (run 47391950709) failed
    every chat start on "can't open file .../ext-rows-nightly/work/chat-widget-agent.py" (a folder already gone).
    `agent.harness.remove` moves the profile to the copy's harness backups (recoverable)."""
    try:
        return ctx.rpc("action.run", {"action": "agent.harness.remove", "args": {"id": HARNESS_ID}, "focus": False},
                       timeout=30)
    except Exception as error:  # noqa: BLE001 - cleanup is best effort; the reply is kept as evidence
        return {"error": f"{type(error).__name__}: {error}"}


def _head_and_tail(text: str, keep: int = 1000) -> str:
    """TEXT's first and last KEEP/2 characters. An acpmux refusal opens with its reason and ends with a list of every
    known id: capmatrix step 2b96f3887bc726157c477ed7 kept only the last 1000 characters, 29 `optchat-*` ids, and lost
    the reason the composer row was red for."""
    if len(text) <= keep:
        return text
    return text[:keep // 2] + " ... " + text[-(keep // 2):]


def _start_transcript(ctx) -> dict:
    if not ctx.app:
        return {"ok": False, "error": "chat-widget drawing needs the running NIGHTLY app copy"}
    cli = ctx.app / "Contents/Resources/bin/acpmux"
    if not cli.is_file() or not os.access(cli, os.X_OK):
        return {"ok": False, "error": f"missing bundled acpmux: {cli}"}
    script = _agent_script(ctx)
    harness = {"id": HARNESS_ID, "name": "Chat widget drawing proof", "command": sys.executable,
               "args": shlex.quote(str(script)), "protocol": "acp", "replace": True}
    added = None
    for _ in range(6):
        added = ctx.rpc("action.run", {"action": "agent.harness.add", "args": harness, "focus": False}, timeout=30)
        if "timeout" not in json.dumps(added).lower():
            break
        time.sleep(5)
    if not added or added.get("error"):
        return {"ok": False, "harness": added, "error": "agent.harness.add failed"}
    sock = _acpmux_socket(ctx)
    if not sock:
        return {"ok": False, "harness": added, "error": "the side copy's acpmux socket was not found"}
    # The socket with its daemon's own ACPMUX_HOME: alone, the CLI would pair it with chat-widget-home's and refuse.
    bench = _load("chat_widget_bench_memory", ROOT / "scripts/cmux-next/bench_memory.py")
    env = bench.acpmux_cli_env(sock, os.environ | {"HOME": str(ctx.work / "chat-widget-home")})
    made = subprocess.run([str(cli), "new", "--json", "-d", "--machine", "local",
                           "--cwd", str(ctx.work), "-m", HARNESS_ID, "chat widget proof"],
                          capture_output=True, text=True, timeout=180, env=env)
    if made.returncode:
        return {"ok": False, "harness": added, "socket": sock, "exit": made.returncode,
                "error": "acpmux session creation failed", "detail": _head_and_tail(made.stdout + made.stderr)}
    try:
        session = json.loads(made.stdout)["sessionId"]
    except (ValueError, KeyError):
        return {"ok": False, "harness": added, "socket": sock,
                "acp": (made.stdout + made.stderr)[-1000:], "error": "acpmux did not create a session"}
    completed = _read_completed_tool(ctx, cli, session, env)
    # The open answers once its handler ran (`wait` False), before the app makes the workspace, so its reply has no
    # `created` id: from d2177fe1605 (2026-11-27) every open read "no workspace", and chat_widget's and composer's
    # drawings failed before any capture (step 8d7d2eff62ae31fdcab55305). It names its own key, and the show asks
    # for that key until the app lists it, as chat-open-bench.py open_workspace does.
    key = str(uuid.uuid4())
    opened = ctx.rpc("action.run", {"action": "agent.openSessionWorkspace", "focus": False,
                                     "wait": False, "args": {"session": session, "key": key}}, timeout=60)
    created = [value for value in opened.get("created", []) if str(value).startswith("ws_")]
    workspace = created[0] if created else (None if opened.get("error") else key)
    shown, tries = {"error": "agent.openSessionWorkspace refused", "reply": opened}, 0
    deadline = time.monotonic() + SHOW_WAIT_S
    while workspace:
        tries += 1
        shown = ctx.rpc("action.run", {"action": "goToWorkspace", "focus": True,
                                        "args": {"workspace": workspace}}, timeout=60)
        if "not_found" not in json.dumps(shown.get("error")) or time.monotonic() > deadline:
            break
        time.sleep(SHOW_POLL_S)  # test script: the app has not listed the workspace yet
    if workspace and shown.get("error"):
        workspace = None
    return {"ok": bool(session and workspace and "error" not in shown and completed["ok"]), "harness": added, "socket": sock,
            "session": session, "completed_tool": completed, "open": opened, "key": key, "workspace": workspace,
            "shown": shown, "show_tries": tries}


def _chat_views(ctx, base, marker: str) -> list[dict]:
    reply = ctx.rpc("apps.views", {"app": CUSTOMIZE_APP}, timeout=10)
    found = reply.get("views") if isinstance(reply, dict) else None
    matches = []
    for view in found or []:
        if not isinstance(view, dict) or view.get("preview") is not False:
            continue
        if view.get("surface") != "chatWidget" or view.get("interface") != WIDGET_INTERFACE:
            continue
        if view.get("status") != "ready" or not isinstance(view.get("revision"), (int, float)) or view["revision"] <= 0:
            continue
        if marker not in " ".join(str(text) for text in view.get("texts") or []):
            continue
        matches.append(view)
    return matches


def _completed_tool_events(text: str) -> bool:
    """Require the expected call and its final completed status in the daemon log."""
    seen = False
    status = None
    for line in text.splitlines():
        try:
            event = json.loads(line)
        except ValueError:
            return False
        if not isinstance(event, dict) or event.get("dir") != "in":
            continue
        msg = event.get("msg", {})
        if msg.get("method") != "session/update":
            continue
        update = msg.get("params", {}).get("update", {})
        if update.get("toolCallId") != "widget-proof-tool":
            continue
        if update.get("sessionUpdate") == "tool_call":
            seen = update.get("title") == "mcp__rowsprobe__get_thing"
        if update.get("sessionUpdate") in {"tool_call", "tool_call_update"}:
            status = update.get("status", status)
    return seen and status == "completed"


def _read_completed_tool(ctx, cli: Path, session: str, env: dict) -> dict:
    waited = subprocess.run([str(cli), "wait", session, "--timeout", "90"],
                            capture_output=True, text=True, timeout=100, env=env)
    if waited.returncode:
        return {"ok": False, "error": "the fixture turn did not finish",
                "wait_exit": waited.returncode, "detail": (waited.stdout + waited.stderr)[-2000:]}
    read = subprocess.run([str(cli), "session", "tail", session, "--last", "200"],
                          capture_output=True, text=True, timeout=30, env=env)
    path = ctx.work / "chat-widget-transcript.ndjson"
    path.write_text(read.stdout)
    return {"ok": read.returncode == 0 and _completed_tool_events(read.stdout),
            "path": str(path), "exit": read.returncode, "stderr": read.stderr[-2000:]}


def row_chat_widget_drawn(ctx, base) -> dict:
    """Run the real-transcript, same-window drawing proof for the main matrix row."""
    marker = f"CHATWIDGETDRAWN{ctx.token[-8:]}"
    enabled = _read_running_copy(ctx)
    if not enabled["ok"]:
        # Only the person can turn a user-only experiment on, so an unattended run cannot reach the drawing.
        # The drawing legs read unproven (never passed, never failed); the main row keeps its routing checks.
        reason = "needs the person to enable the user-only experiments.chatWidgets in the copy"
        return {"checks": {}, "unproven": reason,
                "skipped_checks": {k: reason for k in ("installed", "completed_transcript",
                                                       "widget_view_ready", "drawn_capture")},
                "marker": marker, "experiment": enabled, "views": [],
                "capture": {"drawn": False, "error": "user-only experiment unavailable"}}
    install = base.install_customize(ctx, {
        "name": "Rows chat card", "description": "A card under a completed tool call.",
        "runtime": {"main": "main.js"},
        "implements": {WIDGET_INTERFACE: {"export": "renderCard", "title": "Rows card", "symbol": "square",
                                             "options": {"tools": ["mcp__rowsprobe__*"]}}}},
        {"main.js": ("function renderCard() {\n"
                      f"  return VStack([Text({json.dumps(marker)})])\n"
                      "}\n"
                      "globalThis.__cmuxAppExports = { renderCard }\n")})
    try:
        transcript = _start_transcript(ctx)
        views = []
        deadline = time.monotonic() + 45
        while transcript.get("ok") is True and time.monotonic() < deadline:
            views = _chat_views(ctx, base, marker)
            if views:
                break
            time.sleep(0.5)
        capture = base.capture_marker(ctx, "chat-widget", marker) if views else {"drawn": False, "error": "no ready chat-widget view to capture"}
    finally:
        transcript_removed = _remove_harness(ctx)
    checks = {
        "installed": install.get("installed") is True,
        "experiment_enabled_in_copy": enabled.get("ok") is True,
        "completed_transcript": transcript.get("ok") is True,
        "widget_view_ready": bool(views),
        "drawn_capture": capture.get("drawn") is True and bool(capture.get("captures")),
    }
    return {"checks": checks, "marker": marker, "install": install, "experiment": enabled,
            "transcript": transcript, "harness_removed": transcript_removed, "views": views[:8], "capture": capture,
            "evidence": "apps.views plus same-window PNG OCR; routing alone cannot pass"}


row_chat_widget_drawn.needs_app = True


INTEGRATION_REQUIREMENTS = (
    "Load this module beside ext-rows-nightly.py and call "
    "row_chat_widget_drawn(ctx, ext_rows_nightly) for the chat_widget row.",
    "Read the isolated config with prepare_test_copy_config(config) before side launch; "
    "the user-only experiment must already be enabled. Pass the same config as --mcp-config.",
    "Run only in app/display mode with --rows=chat_widget. The CLI/headless mode must skip it.",
    "Keep the existing route-only checks if desired, but the row's pass must require every check returned here, "
    "including the same-window marker OCR.",
)


if __name__ == "__main__":
    print("\n".join(INTEGRATION_REQUIREMENTS))
