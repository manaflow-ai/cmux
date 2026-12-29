#!/usr/bin/env python3
"""The app half of scripts/measure/ext-rows-nightly.sh: a NIGHTLY read-back of extension rows closed in code.

    ext-rows-nightly.py --app APP --pid-file F --customize DIR --out DIR [--rows a,b,...]
    ext-rows-nightly.py --cli CMUX --daemon-socket S --customize DIR --out DIR [--rows ...]   (no Mac app)
        [--bundle APP]   the NIGHTLY bundle CMUX came from (not running), for the receipt's commit and version

APP is a running side-instance copy of the NIGHTLY (its own bundle id, data, daemon and customize folder; the
person's own app is never asked anything). Everything goes through the copy's own bundled CLI: `cmux ext new`,
`cmux ext shot --json`, `cmux settings set`, and the daemon ops through `cmux-tui raw command` (the same binary
under the name that has the `raw` scope; a direct socket line when that name refuses). The Mac app's control
socket is used only for what the CLI has no verb for (an action run, `apps.views`, `snapshot.get`), found by
the copy's pid. Default rows do not click; the opt-in agent_prompts row uses Computer Use.

A row is one function `row_<name>(ctx) -> dict` in ROWS. It installs or scaffolds a sample (an extension's
manifest written to the copy's own customize folder installs it with no consent card: the customize app is
the person's own, cmux-tui-core apps/local_reload.rs), performs the row's action, and returns `ok` plus the
evidence (op answers, the `ext shot --json` scene, the window's `apps.views` words). A later row is one more
function and one more ROWS entry. `--rows` picks some; a row that needs the Mac app is skipped without it.

Prints `EXT_ROWS_NIGHTLY {json}` (the receipt) and writes OUT/receipt.json. Exit 0 only when every row run passed.
"""
from __future__ import annotations

import argparse
import contextlib
import importlib.util
import json
import os
import pwd
import re
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
from dataclasses import dataclass, field
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
CUSTOMIZE_APP = "local/customize"
# The kinds `ext new` made at the matrix re-score (cli/ext/scaffold.rs KINDS); the copy's own list wins.
KNOWN_KINDS = ["sidebar", "section", "session-info", "pane", "newtab", "widget", "command"]


def load(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


# The side-instance plumbing ext-reload-nightly.py already has: the copy's control socket by pid, one CLI
# call with its JSON answer, the scene in an `ext shot --json` answer.
reload_nightly = load("ext_reload_nightly", ROOT / "scripts/measure/ext-reload-nightly.py")
cli_json, scene_of, control_socket = reload_nightly.cli_json, reload_nightly.scene_of, reload_nightly.control_socket
capture_marker = load("ext_rows_capture", ROOT / "scripts/measure/ext-rows-capture.py").capture_marker


@dataclass
class Ctx:
    cli: Path
    daemon: str
    customize: Path
    work: Path
    control: str | None = None
    token: str = field(default_factory=lambda: f"rows{int(time.time())}")
    raw_cli: Path | None = None
    version_seq: int = 0
    mcp_config: Path | None = None
    cu_host: str | None = None
    # The side-instance copy and its pid file (none with --cli): a row that relaunches the copy needs both.
    app: Path | None = None
    pid_file: Path | None = None
    # Where `ext new` scaffolds: a folder in no git repository, as a person's new folder is. OUT sits in the
    # cmux checkout on a fleet Mac, where `ext new` rightly makes no repo inside another (publish.rs `git_init`).
    fresh: Path = field(default_factory=lambda: Path(tempfile.mkdtemp(prefix="ext-rows-new-")).resolve())

    @property
    def globals_(self) -> list[str]:
        out = ["--socket", self.daemon]
        return out + (["--app-socket", self.control] if self.control else [])

    def ext(self, args: list[str], timeout: float = 300) -> dict:
        return cli_json(self.cli, self.globals_, args, timeout=timeout)

    def rpc(self, method: str, params: dict | None = None, timeout: float = 30):
        if not self.control:
            return {"error": "no Mac app control socket"}
        return reload_nightly.bench.rpc_at(self.control, method, params or {}, timeout=timeout)


# ---- daemon ops ----------------------------------------------------------------------------------------

def socket_op(path: str, request: dict, timeout: float = 15) -> dict:
    """One request line on the daemon socket and its reply (events skipped)."""
    request = {"id": "ext-rows", **request}
    conn = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    conn.settimeout(timeout)
    try:
        conn.connect(path)
        conn.sendall((json.dumps(request) + "\n").encode())
        buf = b""
        while True:
            chunk = conn.recv(1 << 20)
            if not chunk:
                return {"ok": False, "error": "socket closed before a reply"}
            buf += chunk
            while b"\n" in buf:
                line, buf = buf.split(b"\n", 1)
                try:
                    value = json.loads(line)
                except ValueError:
                    continue
                if isinstance(value, dict) and value.get("id") == request["id"]:
                    return value
    except OSError as error:
        return {"ok": False, "error": f"socket: {error}"}
    finally:
        conn.close()


def op(ctx: Ctx, request: dict) -> dict:
    """A daemon op through the CLI (`cmux-tui raw command --request-json`), as `{ok, data | error, via}`."""
    if ctx.raw_cli:
        argv = [str(ctx.raw_cli), "--socket", ctx.daemon, "raw", "command", "--request-json",
                json.dumps({"id": "ext-rows", **request}), "--json"]
        try:
            run = subprocess.run(argv, capture_output=True, text=True, timeout=30)
        except (OSError, subprocess.TimeoutExpired):
            run = None
        # `--json` prints the events the connection gets (`apps-changed`) as lines before the answer, and an
        # error as one envelope line on stderr.
        stdout = last_json(run.stdout, skip_events=True) if run else None
        if run and run.returncode == 0 and stdout is not None:
            return {"ok": True, "data": stdout, "via": "cli"}
        error = last_json(run.stderr) if run else None
        if run and run.returncode != 0 and isinstance(error, dict):
            return {"ok": False, "error": error, "via": "cli"}
    reply = socket_op(ctx.daemon, request)
    reply["via"] = "socket"
    return reply


def last_json(text: str, skip_events: bool = False):
    """The last line of `text` that is JSON (and not an `{event: ...}` line when `skip_events`)."""
    for line in reversed((text or "").strip().splitlines()):
        try:
            value = json.loads(line)
        except ValueError:
            continue
        if skip_events and isinstance(value, dict) and "event" in value:
            continue
        return value
    return None


def store_op(ctx: Ctx, name: str, args: dict | None = None) -> dict:
    return op(ctx, {"cmd": "apps-store", "op": name, "args": args or {}})


def app_record(ctx: Ctx, app: str = CUSTOMIZE_APP) -> dict | None:
    reply = op(ctx, {"cmd": "apps-list"})
    data = reply.get("data") or {}
    apps = data.get("apps") if isinstance(data, dict) else data
    for record in apps or []:
        if isinstance(record, dict) and record.get("id") == app:
            return record
    return None


def logs_with(ctx: Ctx, word: str, wait: float = 20, app: str = CUSTOMIZE_APP) -> list[str]:
    """The app's log lines holding `word` (`apps-logs`), waited for up to `wait` seconds."""
    deadline = time.monotonic() + wait
    while True:
        reply = op(ctx, {"cmd": "apps-logs", "app": app})
        lines = [str(line.get("message", line)) if isinstance(line, dict) else str(line)
                 for line in ((reply.get("data") or {}).get("lines") or [])]
        found = [line for line in lines if word in line]
        if found or time.monotonic() > deadline:
            return found[-5:]
        time.sleep(0.5)


def wait_for(probe, wait: float = 20, step: float = 0.5):
    deadline = time.monotonic() + wait
    while True:
        value = probe()
        if value or time.monotonic() > deadline:
            return value
        time.sleep(step)


# ---- samples -------------------------------------------------------------------------------------------

def install_customize(ctx: Ctx, manifest: dict, files: dict[str, str]) -> dict:
    """Writes a sample into the copy's customize folder (script first, manifest last, as a save would), asks
    the daemon to read it now (`apps-reload-local`), and waits until `apps-list` holds this version."""
    ctx.version_seq += 1
    version = f"1.0.{ctx.version_seq}"
    manifest = {"manifestVersion": 2, "id": CUSTOMIZE_APP, "version": version, "engines": {"cmux": "^2.0"},
                **manifest}
    for entry in ctx.customize.iterdir() if ctx.customize.exists() else []:
        shutil.rmtree(entry) if entry.is_dir() else entry.unlink()
    ctx.customize.mkdir(parents=True, exist_ok=True)
    for rel, text in files.items():
        path = ctx.customize / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)
    (ctx.customize / "cmux-app.json").write_text(json.dumps(manifest, indent=2))
    reload_reply = op(ctx, {"cmd": "apps-reload-local", "folders": [str(ctx.customize)]})
    record = wait_for(lambda: (r := app_record(ctx)) and r.get("version") == version and r, wait=30)
    installed = bool(record) and record.get("installed") is True
    return {"version": version, "reload": reload_reply, "installed": installed,
            "record": {k: record.get(k) for k in ("id", "version", "installed", "enabled", "hidden", "grants",
                                                  "web_pages") if k in record} if record else None}


def scaffold_folder(ctx: Ctx, name: str) -> Path:
    """A new folder for `ext new` outside any git repository (`ctx.fresh`)."""
    folder = ctx.fresh / name
    shutil.rmtree(folder, ignore_errors=True)
    return folder


def keep_in_work(ctx: Ctx, folder: Path) -> None:
    """A copy of a scaffold in OUT/work for the report (its `.git` left out)."""
    if folder.is_dir():
        shutil.rmtree(ctx.work / folder.name, ignore_errors=True)
        shutil.copytree(folder, ctx.work / folder.name, ignore=shutil.ignore_patterns(".git", "node_modules"))


def views(ctx: Ctx, interface: str | None = None) -> list[dict]:
    """The window's open views of the customize app (`apps.views`), non-preview, of `interface`."""
    reply = ctx.rpc("apps.views", {"app": CUSTOMIZE_APP}, timeout=10)
    found = reply.get("views") if isinstance(reply, dict) else None
    return [v for v in found or [] if not v.get("preview") and (interface is None or v.get("interface") == interface)]


# ---- rows ----------------------------------------------------------------------------------------------

def row_activation(ctx: Ctx) -> dict:
    """Background activation (#43018): an `onStartup` app with no view runs its top-level code; its log line
    (`apps-logs`) is the proof, and the window has no view of it open."""
    word = f"{ctx.token}-activated"
    install = install_customize(ctx, {"name": "Rows activation", "description": "Runs with no view.",
                                      "runtime": {"main": "main.js"}, "activation": ["onStartup"]},
                                {"main.js": f"console.log({json.dumps(word)});\nglobalThis.__cmuxAppExports = {{}};\n"})
    logged = logs_with(ctx, word)
    out = {"install": install, "log_lines": logged}
    checks = {"installed": install["installed"], "ran_with_no_view": bool(logged)}
    if ctx.control:
        out["views"] = views(ctx)
        checks["no_view_open"] = not out["views"]
    return {"checks": checks, **out}


def row_opener(ctx: Ctx) -> dict:
    """Link openers (#43007): a `cmux.opener/1` app takes a matching link (`apps-open-link`, the op a terminal
    link click sends) and its export runs with the URL; a link it does not match stays cmux's."""
    word = f"{ctx.token}-opened"
    url, other = f"https://rows-probe.example/browse/{ctx.token}", "https://other.example/x"
    install = install_customize(ctx, {
        "name": "Rows opener", "description": "Takes rows-probe links.", "runtime": {"main": "main.js"},
        "implements": {"cmux.opener/1": {"export": "openLink",
                                         "options": {"urls": ["https://rows-probe.example/browse/*"]}}}},
        {"main.js": ("function openLink(args) {\n"
                     f"  console.log({json.dumps(word)} + ' ' + args.url)\n  return {{}}\n}}\n"
                     "globalThis.__cmuxAppExports = { openLink }\n")})
    taken = op(ctx, {"cmd": "apps-open-link", "url": url})
    passed = op(ctx, {"cmd": "apps-open-link", "url": other})
    logged = logs_with(ctx, word)
    data, other_data = taken.get("data") or {}, passed.get("data") or {}
    return {"checks": {"installed": install["installed"],
                       "handled_by_app": data.get("handled") is True and data.get("app") == CUSTOMIZE_APP,
                       "export_ran_with_url": any(url in line for line in logged),
                       "other_link_not_taken": other_data.get("handled") is False},
            "install": install, "open_link": taken, "open_other": passed, "log_lines": logged,
            # Read at feat-cmux-next 12a69373c48: AppsClient.openLink's only caller is TerminalHostDelegate
            # (terminal link clicks); agent chat links go to LinkRouter, so no chat path reaches the opener.
            "chat_links": {"path": False, "why": "no chat link click reaches apps-open-link; only terminal links do"}}


def row_composer(ctx: Ctx) -> dict:
    """Composer slash commands (#43032), `@` mentions (#49239) and context chips (#51056, drawn since #57313): a
    `cmux.composer.command/1` command is in `apps.composer.list` (the `/` menu's source), a `cmux.composer.mention/1`
    item answers `apps.composer.mentions`, a `cmux.composer.chip/1` chip is in the list's `chips`, and with the Mac
    app the chip's label is drawn in an open agent chat's composer (same-window capture, `composer_chip_drawn`)."""
    name = f"rows{ctx.token[-6:]}"
    chip_label = f"CHIP{ctx.token[-6:]}"
    install = install_customize(ctx, {"name": "Rows composer", "description": "A slash command and a mention.",
        "implements": {
            "cmux.composer.command/1": {"options": {"commands": [
                {"name": name, "description": "Rows probe", "insert": f"{ctx.token} slash"}]}},
            "cmux.composer.mention/1": {"options": {"prefix": "rowsprobe", "items": [
                {"id": "R-1", "label": f"R-1 {ctx.token}", "insert": "R-1"}]}},
            "cmux.composer.chip/1": {"options": {"chips": [
                {"id": "rows-chip", "label": chip_label, "insert": f"{ctx.token} chip"}]}}}}, {})
    listed = wait_for(lambda: (r := store_op(ctx, "apps.composer.list")) and
                      any(c.get("name") == name for c in (r.get("data") or {}).get("commands") or []) and r, wait=15) \
        or store_op(ctx, "apps.composer.list")
    mentions = store_op(ctx, "apps.composer.mentions", {"query": "r-1", "prefix": "rowsprobe"})
    commands = [c for c in (listed.get("data") or {}).get("commands") or [] if c.get("app") == CUSTOMIZE_APP]
    found = [m for m in (mentions.get("data") or {}).get("mentions") or [] if m.get("app") == CUSTOMIZE_APP]
    chips = [c for c in (listed.get("data") or {}).get("chips") or [] if c.get("app") == CUSTOMIZE_APP]
    out = {"checks": {"installed": install["installed"],
                      "slash_command_listed": any(c.get("name") == name for c in commands),
                      "mention_answered": any(m.get("id") == "R-1" for m in found),
                      "chip_listed": any(c.get("id") == "rows-chip" and c.get("label") == chip_label for c in chips)},
           "install": install, "commands": commands, "mentions": found, "chips": chips,
           "composer_list_ok": listed.get("ok"), "mentions_ok": mentions.get("ok")}
    if not ctx.control:
        # A headless daemon draws no composer: CLI mode checks the listing only, as ext_new skips its save shot.
        out["skipped_checks"] = {"chip_drawn": "needs the Mac app: a headless daemon draws no composer"}
        return out
    drawing = out["drawing"] = composer_chip_drawn(ctx, chip_label)
    if drawing.get("skipped"):
        # Not captured on this Mac (unattended, no screen-capture alert bypass): unproven, never passed or failed.
        out.update(unproven=True, skipped_checks={"chip_drawn": drawing["skipped"]})
    else:
        out["checks"]["chip_drawn"] = drawing.get("drawn") is True
    return out


def composer_chip_drawn(ctx: Ctx, label: str) -> dict:
    """Opens an agent chat in the NIGHTLY copy (the chat-widget fixture's scripted ACP agent, so no model or key)
    and reads the chip's label off a same-window capture of its composer."""
    fixture = load("ext_rows_chat_widget", ROOT / "scripts/measure/ext-rows-chat-widget.py")
    chat = fixture._start_transcript(ctx)
    if not chat.get("workspace"):
        return {"drawn": False, "error": "no agent chat opened", "chat": chat}
    capture = capture_marker(ctx, "composer-chip", label)
    return {"drawn": capture.get("drawn"), "skipped": capture.get("skipped"), "chat": chat, "capture": capture}


def row_chat_widget_routes(ctx: Ctx) -> dict:
    """Chat-widget routing (#43030): a tool call whose
    name matches a `cmux.chat.widget/1` app routes to it (`apps.chat_widgets.route`); another does not."""
    install = install_customize(ctx, {
        "name": "Rows chat widget", "description": "A card for rowsprobe tools.", "runtime": {"main": "main.js"},
        "implements": {"cmux.chat.widget/1": {"export": "renderCard", "title": "Rows card", "symbol": "square",
                                              "options": {"tools": ["mcp__rowsprobe__*"]}}}},
        {"main.js": ("function renderCard() { return VStack([Text('rows card')]) }\n"
                     "globalThis.__cmuxAppExports = { renderCard }\n")})
    tool = store_op(ctx, "apps.chat_widgets.route", {"key": f"chat#{ctx.token}",
                                                     "tool": {"name": "mcp__rowsprobe__get_thing", "status": "completed"}})
    other = store_op(ctx, "apps.chat_widgets.route", {"key": f"chat#{ctx.token}-2", "tool": {"name": "other_tool"}})
    by_app = store_op(ctx, "apps.chat_widgets.route", {"key": f"m#{ctx.token}", "app": CUSTOMIZE_APP,
                                                       "props": {"n": 1}})
    widget = lambda r: (r.get("data") or {}).get("widget") if isinstance(r.get("data"), dict) else None  # noqa: E731
    return {"checks": {"installed": install["installed"],
                       "tool_routes_to_app": (widget(tool) or {}).get("app") == CUSTOMIZE_APP,
                       "other_tool_not_routed": tool.get("ok") is not False and other.get("ok") is True
                       and widget(other) is None,
                       "app_route_answers": (widget(by_app) or {}).get("app") == CUSTOMIZE_APP},
            "install": install, "route_tool": tool, "route_other": other, "route_app": by_app}


def row_chat_widget(ctx: Ctx) -> dict:
    """Require both routing and a completed tool's widget drawn in the NIGHTLY copy."""
    routing = row_chat_widget_routes(ctx)
    fixture = load("ext_rows_chat_widget", ROOT / "scripts/measure/ext-rows-chat-widget.py")
    drawing = fixture.row_chat_widget_drawn(ctx, sys.modules[__name__])
    # The drawing is unproven (not missing) only when its fixture says so: a gesture it cannot make unattended.
    unproven = drawing.get("unproven")
    return {"checks": {**{f"route_{key}": value for key, value in routing["checks"].items()},
                       **drawing["checks"], **({} if unproven else {"drawing_checks_present": bool(drawing["checks"])})},
            "routing": routing, "drawing": drawing,
            **({"unproven": unproven, "skipped_checks": drawing.get("skipped_checks") or {}} if unproven else {})}


row_chat_widget.needs_app = True


def row_newtab(ctx: Ctx) -> dict:
    """The New Tab page (#42998): with `tabs.newTabApp` naming a `cmux.newtab/1` app (`cmux settings set`), a
    new tab mounts it: the window's `apps.views` holds a cmux.newtab/1 view with its words, and the render
    export ran (`apps-logs`). A saved change to its script then shows in that open page, with no new tab and
    no relaunch (`save_changed_page`)."""
    word = f"{ctx.token} new tab"
    install = install_customize(ctx, {
        "name": "Rows new tab", "description": "A New Tab page.", "runtime": {"main": "main.js"},
        "implements": {"cmux.newtab/1": {"export": "renderNewTab", "title": "Rows new tab", "symbol": "house"}}},
        {"main.js": newtab_script(word)})
    setting = ctx.ext(["settings", "set", "tabs.newTabApp", CUSTOMIZE_APP], timeout=30)
    # `install_customize` waits on the daemon's `apps-list`; the app's own catalog can lag it, and a tab opened in
    # that gap mounts no page and never mounts one later (2026-12-01 step e4ae6df8, NIGHTLY 4657279696301: views
    # stayed empty 20 s while ext_new, widget and newtab_widget drew theirs). A second tab after the first stays
    # bare; `open_attempts` keeps the lag visible.
    open_attempts, shown, opened = 0, [], None
    while not shown and open_attempts < 3:
        open_attempts += 1
        # Workspace creation over the control socket starts a terminal. Open the New Tab page directly.
        opened = ctx.rpc("action.run", {"action": "newTab.page", "focus": True}, timeout=30)
        shown = wait_for(lambda: [v for v in views(ctx, "cmux.newtab/1")
                                  if any(word in t for t in v.get("texts") or [])], wait=10)
    logged = logs_with(ctx, word, wait=5)
    # The hot-reload half: one saved change to the page's script, and the New Tab page already open shows it,
    # with no new tab opened and the copy the same process (no relaunch).
    saved_word, pid_before = f"{ctx.token} saved tab", app_pid(ctx)
    resave = install_customize(ctx, {
        "name": "Rows new tab", "description": "A New Tab page.", "runtime": {"main": "main.js"},
        "implements": {"cmux.newtab/1": {"export": "renderNewTab", "title": "Rows new tab", "symbol": "house"}}},
        {"main.js": newtab_script(saved_word)})
    changed = wait_for(lambda: [v for v in views(ctx, "cmux.newtab/1")
                                if any(saved_word in t for t in v.get("texts") or [])], wait=20)
    same_copy = app_pid(ctx) == pid_before
    return {"checks": {"installed": install["installed"], "setting_set": setting.get("exit") == 0,
                       "new_tab_shows_page": bool(shown) or bool(logged),
                       "save_changed_page": bool(shown) and resave["installed"] and bool(changed) and same_copy},
            "install": install, "settings_set": setting, "open": opened, "open_attempts": open_attempts,
            "views": shown or views(ctx), "log_lines": logged,
            "save_change": {"install": resave, "word": saved_word, "views": changed, "same_copy": same_copy,
                            "pid": pid_before}}


def newtab_script(word: str) -> str:
    return ("function renderNewTab() {\n"
            f"  console.log({json.dumps(word)} + ' rendered')\n"
            f"  return VStack([Panel({{ title: 'Rows' }}, [Text({json.dumps(word)})])])\n}}\n"
            "globalThis.__cmuxAppExports = { renderNewTab }\n")


row_newtab.needs_app = True


def row_sidebar_list(ctx: Ctx) -> dict:
    """The whole workspace list as an extension (#43027): with `sidebar.workspaceListApp` naming a
    `cmux.sidebar/1` app (`cmux settings set`), the window's `apps.views` holds a cmux.sidebar/1 view with
    its words; clearing the setting drops that view, so the built-in list is back (the fallback)."""
    word = f"{ctx.token} workspace list"
    install = install_customize(ctx, {
        "name": "Rows workspace list", "description": "The workspace list.", "runtime": {"main": "main.js"},
        "implements": {"cmux.sidebar/1": {"export": "renderSidebar", "title": "Rows workspaces",
                                          "symbol": "sidebar.left"}},
        "activation": ["onInterface:cmux.sidebar/1"]},
        {"main.js": ("function renderSidebar() {\n"
                     f"  console.log({json.dumps(word)} + ' rendered')\n"
                     f"  return VStack([Panel({{ title: 'Rows' }}, [Text({json.dumps(word)})])])\n}}\n"
                     "globalThis.__cmuxAppExports = { renderSidebar }\n")})
    setting = ctx.ext(["settings", "set", "sidebar.workspaceListApp", CUSTOMIZE_APP], timeout=30)

    def drawn() -> list[dict]:
        return [v for v in views(ctx, "cmux.sidebar/1") if any(word in t for t in v.get("texts") or [])]

    shown = wait_for(drawn, wait=20)
    logged = logs_with(ctx, word, wait=5)
    cleared = ctx.ext(["settings", "set", "sidebar.workspaceListApp", ""], timeout=30)
    gone = wait_for(lambda: not drawn(), wait=20)
    return {"checks": {"installed": install["installed"], "setting_set": setting.get("exit") == 0,
                       "sidebar_shows_extension": bool(shown) or bool(logged),
                       "cleared_falls_back": cleared.get("exit") == 0 and bool(gone)},
            "install": install, "settings_set": setting, "settings_cleared": cleared,
            "views": shown or views(ctx), "log_lines": logged}


row_sidebar_list.needs_app = True


def row_web_pane(ctx: Ctx) -> dict:
    """Web panes (#41546 Rust, #43033 Mac host): a `cmux.pane/1` with `web` lists its page (`apps-list`
    `web_pages`) and `app.open` opens it as a page tab (`snapshot.get` topology holds `app:local/customize`)."""
    # Only page content contains this marker: a tab title or install log cannot
    # satisfy the drawing check when the page itself is blank or fails to load.
    marker = f"WEB PANE {ctx.token}"
    html = ("<!doctype html><html><head><title>Rows web pane</title></head>"
            f"<body><h1>{marker}</h1></body></html>\n")
    install = install_customize(ctx, {
        "name": "Rows web pane", "description": "A web pane.", "runtime": {"web": {"root": "web"}},
        "implements": {"cmux.pane/1": {"web": "web/index.html", "title": "Rows web pane", "symbol": "globe"}},
        "activation": ["onInterface:cmux.pane/1"], "files": ["web/"]}, {"web/index.html": html})
    record = app_record(ctx) or {}
    pages = record.get("web_pages") or []
    # The app's catalog can lag the daemon's `apps-list` that `install_customize` waited on: `app.open` then answers
    # "This app has no page to open" for a page `web_pages` already lists (2026-12-01 step 8d7d2eff, NIGHTLY
    # 4653689172001). Asked again while that is the answer, for up to 15 s; `open_attempts` keeps the lag visible.
    open_attempts, opened, deadline = 0, None, time.monotonic() + 15
    while True:
        open_attempts += 1
        opened = ctx.rpc("action.run", {"action": "app.open", "args": {"app": CUSTOMIZE_APP}}, timeout=30)
        lagging = isinstance(opened, dict) and "no page to open" in json.dumps(opened.get("error") or "")
        if not lagging or time.monotonic() > deadline:
            break
        time.sleep(1)
    tab = f"app:{CUSTOMIZE_APP}"
    snapshot = wait_for(lambda: (s := ctx.rpc("snapshot.get", {}, timeout=15)) and tab in json.dumps(s) and s,
                        wait=15)
    drawn = capture_marker(ctx, "web-pane", marker) if snapshot else {"drawn": False}
    out = {"checks": {"installed": install["installed"],
                      "web_page_listed": any(p.get("interface") == "cmux.pane/1" for p in pages
                                             if isinstance(p, dict)),
                      "open_answered": isinstance(opened, dict) and "error" not in opened,
                      "page_tab_open": bool(snapshot), "page_content_drawn": drawn["drawn"]},
           "install": install, "web_pages": pages, "open": opened, "open_attempts": open_attempts,
           "page_tab": find_tab(snapshot, tab) if snapshot else None, "drawing": drawn}
    if drawn.get("skipped"):
        # Not captured on this Mac (unattended, no screen-capture alert bypass): the drawing is unproven, not failed.
        del out["checks"]["page_content_drawn"]
        out.update(unproven=True, skipped_checks={"page_content_drawn": drawn["skipped"]})
    return out


row_web_pane.needs_app = True


def find_tab(value, page: str):
    if isinstance(value, dict):
        if value.get("page") == page:
            return value
        value = list(value.values())
    if isinstance(value, list):
        for item in value:
            found = find_tab(item, page)
            if found:
                return found
    return None


def new_kinds(ctx: Ctx) -> list[str]:
    """The kinds the copy's `ext new` makes, from its own refusal of an unknown kind (`--kind X: one of ...`)."""
    run = cli_json(ctx.cli, [], ["ext", "new", "rows-kinds", "--kind", "no-such-kind"], timeout=30)
    text = run.get("stderr") or run.get("output") or ""
    match = re.search(r"one of ([a-z, -]+)", text)
    kinds = [k.strip() for k in match.group(1).split(",") if k.strip()] if match else []
    return kinds or KNOWN_KINDS


def row_ext_new(ctx: Ctx) -> dict:
    """`ext new` for every kind (#43371, #44828, #44877): each scaffold is a git repo with a manifest, and
    `ext shot --json` loads it in the copy's daemon (`ext dev --once` with no install) and prints its scene."""
    kinds, per_kind = new_kinds(ctx), {}
    for kind in kinds:
        folder = scaffold_folder(ctx, f"new-{kind}")
        made = ctx.ext(["ext", "new", f"rows-{kind}", "--kind", kind, "--dir", str(folder), "--json"], timeout=60)
        shot = ctx.ext(["ext", "shot", str(folder), "--json", "--out", str(ctx.work / f"new-{kind}.png")])
        answer = shot.get("json") if isinstance(shot.get("json"), dict) else {}
        # A preview loads with no picture (`phase: shot`, no errors). With the Mac app the scene must be drawn
        # too; a headless daemon (the Linux run) mounts no preview, so its scene is empty.
        loaded = answer.get("ok") is True or (answer.get("phase") == "shot" and not answer.get("errors"))
        loaded = loaded and (bool(scene_of(shot)) or not ctx.control or kind == "command")
        per_kind[kind] = {
            "ok": made.get("exit") == 0 and (folder / "cmux-app.json").is_file() and (folder / ".git").exists()
            and loaded,
            "new_exit": made.get("exit"), "repo": (folder / ".git").exists(), "scene_checked": bool(ctx.control),
            "load": {k: answer.get(k) for k in ("ok", "phase", "app", "errors", "placed", "web", "shot", "next")},
            "scene": scene_of(shot)[:20], "shot_exit": shot.get("exit"),
            **({"new_error": made.get("stderr") or made.get("output")} if made.get("exit") != 0 else {}),
            **({"shot_error": shot.get("stderr") or shot.get("output")} if not loaded else {})}
        keep_in_work(ctx, folder)
    checks = {f"kind_{k}": v["ok"] for k, v in per_kind.items()} | {"kinds_listed": bool(kinds)}
    out = {"kinds": kinds, "per_kind": per_kind}
    # The hot-reload half: one saved change to a scaffold, and the next `ext shot` scene shows it while the
    # same copy runs. A headless daemon draws no scene, so with no Mac app the check is skipped, not passed.
    kind = "section" if "section" in per_kind else next((k for k in per_kind if k != "command"), None)
    if not ctx.control:
        out["skipped_checks"] = {"save_changed_shot": "needs the Mac app: a headless daemon draws no scene"}
    elif kind:
        saved = save_change_shot(ctx, scaffold_folder_path(ctx, f"new-{kind}"), kind)
        checks["save_changed_shot"] = saved["changed"]
        out["save_change"] = saved
    return {"checks": checks, **out}


def scaffold_folder_path(ctx: Ctx, name: str) -> Path:
    """Where `scaffold_folder(ctx, name)` put a scaffold (not emptied)."""
    return ctx.fresh / name


def app_pid(ctx: Ctx) -> str | None:
    """The side copy's pid from its pid file (none with --cli): the same pid after a save means no relaunch."""
    try:
        return ctx.pid_file.read_text().strip() if ctx.pid_file else None
    except OSError:
        return None


def save_change_shot(ctx: Ctx, folder: Path, kind: str) -> dict:
    """`ext shot` of a scaffold, one saved edit (its first `title: "..."` words, in src/main.ts and the built
    dist/main.js alike, so the packer's rebuild and the committed build agree), then `ext shot` again. Changed
    when the second scene holds the new words, differs from the first, and the copy is the same process (its
    pid file and control socket unchanged): no relaunch."""
    word = f"Saved {ctx.token}"
    pid_before, control_before = app_pid(ctx), ctx.control
    first = ctx.ext(["ext", "shot", str(folder), "--json", "--out", str(ctx.work / f"save-{kind}-before.png")])
    built = folder / "dist/main.js"
    found = re.search(r'title: "([^"{}$]+)"', built.read_text()) if built.is_file() else None
    edited = []
    if found:
        for rel in ("src/main.ts", "dist/main.js"):
            path = folder / rel
            if path.is_file() and found.group(1) in (text := path.read_text()):
                path.write_text(text.replace(found.group(1), word, 1))
                edited.append(rel)
    second = ctx.ext(["ext", "shot", str(folder), "--json", "--out", str(ctx.work / f"save-{kind}-after.png")])
    before, after = scene_of(first) or [], scene_of(second) or []
    same_copy = app_pid(ctx) == pid_before and ctx.control == control_before
    return {"changed": bool(edited) and bool(after) and after != before and word in json.dumps(after)
            and same_copy,
            "kind": kind, "replaced": found.group(1) if found else None, "with": word, "edited": edited,
            "same_copy": same_copy, "pid": pid_before, "shot_exits": [first.get("exit"), second.get("exit")],
            "scene_before": before[:20], "scene_after": after[:20]}

SIDE = Path(__file__).resolve().parents[2] / "scripts/cmux-next/side-instance.sh"


_ORIG_SUBPROCESS_RUN = subprocess.run
_ORIG_OS_WALK = os.walk
_DB_FILE_RE = re.compile(r"\.(sqlite3?|db)(-wal|-shm)?$")


def _lsof_is_system() -> bool:
    lsof_bin = shutil.which("lsof")
    return lsof_bin in ("/usr/sbin/lsof", "/usr/bin/lsof", "/bin/lsof")


def _proc_unix_socket_pids(daemon_socket: str, proc: str = "/proc") -> list[int]:
    targets = {daemon_socket}
    try:
        targets.add(os.path.realpath(daemon_socket))
    except OSError:
        pass
    inodes: set[str] = set()
    try:
        with open(f"{proc}/net/unix", "r", encoding="utf-8", errors="replace") as fh:
            next(fh, None)
            for line in fh:
                parts = line.split()
                if len(parts) < 8:
                    continue
                sock_path = parts[7]
                if sock_path in targets or any(t in sock_path for t in targets):
                    inodes.add(f"socket:[{parts[6]}]")
    except OSError:
        return []
    if not inodes:
        return []
    matched: set[int] = set()
    readlink = os.readlink
    try:
        with os.scandir(proc) as it:
            for entry in it:
                name = entry.name
                if not name.isdigit():
                    continue
                try:
                    with os.scandir(f"{proc}/{name}/fd") as fdit:
                        for fd_entry in fdit:
                            try:
                                if readlink(fd_entry.path) in inodes:
                                    matched.add(int(name))
                                    break
                            except OSError:
                                continue
                except OSError:
                    continue
    except OSError:
        return []
    return sorted(matched)


def daemon_pids(daemon_socket: str) -> list[int]:
    """The pids holding the daemon's socket open (`lsof`), the daemon's own."""
    if sys.platform == "linux" and subprocess.run is _ORIG_SUBPROCESS_RUN and _lsof_is_system():
        return sorted(set(_proc_unix_socket_pids(daemon_socket)) - {os.getpid()})
    try:
        out = subprocess.run(["lsof", "-t", "--", daemon_socket], capture_output=True, text=True, timeout=20).stdout
    except (OSError, subprocess.TimeoutExpired):
        return []
    return sorted({int(p) for p in out.split() if p.strip().isdigit()} - {os.getpid()})


def side_relaunch(ctx: Ctx, between=None) -> dict:
    """Stops the side copy (the app, its daemon and helpers), runs `between()` while nothing of it runs, launches
    it again and attaches ctx to the new control and daemon sockets. The daemon reads its state once, so a
    daemon that outlives the stop keeps what it read: a9a8865c's `side-instance.sh stop` exited 1 and the
    relaunched copy listed the old empty widget layout. A stop that fails is run again, a daemon of this copy
    still on its socket after that is ended (TERM, then KILL), and the answer says whether the daemon after the
    launch is a new process."""
    name, side_root = ctx.pid_file.parent.name, ctx.pid_file.parent.parent
    env = os.environ | {"CMUX_SIDE_ROOT": str(side_root)}
    before = daemon_pids(ctx.daemon) if ctx.daemon else []
    stops = []
    for _ in range(2):
        stop = subprocess.run([str(SIDE), "stop", name, "--force"], capture_output=True, text=True, env=env, timeout=120)
        stops.append({"exit": stop.returncode, "out": (stop.stdout + stop.stderr)[-400:]})
        if stop.returncode == 0:
            break
    survivors = [pid for pid in before if pid_alive(pid)]
    for sig, wait in ((signal.SIGTERM, 10), (signal.SIGKILL, 5)):
        for pid in survivors:
            try:
                os.kill(pid, sig)
            except OSError:
                pass
        deadline = time.time() + wait
        while time.time() < deadline and any(pid_alive(pid) for pid in survivors):
            time.sleep(0.2)
        survivors = [pid for pid in survivors if pid_alive(pid)]
        if not survivors:
            break
    done = between() if between else None
    launch = subprocess.run([str(SIDE), "launch", name, "--", "--skip-onboarding"], capture_output=True, text=True, env=env, timeout=180)
    ctx.control, ctx.daemon = attach_copy(ctx.app, ctx.cli, ctx.pid_file, ctx.control)
    after = daemon_pids(ctx.daemon) if ctx.daemon else []
    return {"stop": stops[-1]["exit"], "stops": stops, "daemon_before": before, "daemon_after": after,
            "daemon_survived": survivors, "daemon_restarted": bool(after) and not set(after) & set(before),
            "between": done, "launch": launch.returncode, "launch_err": launch.stderr[-400:]}


def pid_alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True


def support_roots() -> list[Path]:
    """`~/Library/Application Support` for `$HOME` and for the account's own home: a cmux-ci step runs with HOME
    set to a per-step folder, while the app it launches (`launchctl asuser`) keeps its state under the account's
    home (c7aa89105590: `installedAt` under /Users/cmux while HOME was the step's, so the widget row found no
    session folder)."""
    homes = [Path.home()]
    try:
        homes.append(Path(pwd.getpwuid(os.getuid()).pw_dir))
    except KeyError:
        pass
    roots: list[Path] = []
    for home in homes:
        root = home / "Library/Application Support"
        if root not in roots:
            roots.append(root)
    return roots


def daemon_session_dirs(ctx: Ctx, since: float = 0.0) -> list[Path]:
    """The copy's daemon session folders: `builds/<key>/tui/<session>` of its own build key (the side marker's
    `key=`, cmux-agent-pane-policy build_identity.rs `daemon_state_dir`), where the apps supervisor keeps its
    state (cmux-tui-core apps.rs `session_state_directory`)."""
    by_process = open_state_dirs(ctx.daemon)
    if by_process:
        return by_process
    by_socket = socket_session_dirs(ctx.daemon)
    if by_socket:
        return by_socket
    marker = (ctx.pid_file.parent / ".side-instance").read_text()
    key = re.search(r"^key=(.+)$", marker, re.M).group(1).strip()
    dirs: list[Path] = []
    for support in support_roots():
        root = support / "cmux-next/builds" / key / "tui"
        if root.is_dir():
            dirs.extend(p for p in root.iterdir() if p.is_dir())
    return sorted(set(dirs)) or apps_state_dirs(since)


def _proc_open_state_dirs(daemon_socket: str, proc: str = "/proc") -> list[Path]:
    pids = _proc_unix_socket_pids(daemon_socket, proc=proc)
    if not pids:
        return []
    found: set[Path] = set()
    readlink = os.readlink
    for pid in pids:
        try:
            with os.scandir(f"{proc}/{pid}/fd") as fdit:
                for fd_entry in fdit:
                    try:
                        target = readlink(fd_entry.path)
                    except OSError:
                        continue
                    if not target.startswith("/"):
                        continue
                    name = Path(target)
                    if _DB_FILE_RE.search(name.name) and (name.parent / "apps.json").is_file():
                        found.add(name.parent)
        except OSError:
            continue
    return sorted(found)


def open_state_dirs(daemon_socket: str) -> list[Path]:
    """The session folder the daemon listening on `daemon_socket` holds open: the folder of its session journal
    database (cmux-tui-core mux/session_paths.rs `session_state_directory`, where the apps supervisor keeps
    `apps.json` and `apps-widgets-layout.json`), read from the process's open files (`lsof`). The daemon's own
    answer, wherever its build identity, a side root or a temp home put it: 7f4efb00 found no folder by name."""
    if sys.platform == "linux" and subprocess.run is _ORIG_SUBPROCESS_RUN and _lsof_is_system():
        return _proc_open_state_dirs(daemon_socket)
    try:
        pids = subprocess.run(["lsof", "-t", "--", daemon_socket], capture_output=True, text=True, timeout=20).stdout
        if not pids.strip():  # a socket path lsof does not match by name: the unix sockets' names instead
            listing = subprocess.run(["lsof", "-U", "-F", "pn"], capture_output=True, text=True, timeout=20).stdout
            pid, matched = "", []
            for line in listing.splitlines():
                if line.startswith("p"):
                    pid = line[1:]
                elif line.startswith("n") and daemon_socket in line and pid:
                    matched.append(pid)
            pids = "\n".join(matched)
        found: list[Path] = []
        for pid in sorted({p.strip() for p in pids.split() if p.strip().isdigit()}):
            files = subprocess.run(["lsof", "-p", pid, "-F", "n"], capture_output=True, text=True, timeout=20).stdout
            for line in files.splitlines():
                name = Path(line[1:]) if line.startswith("n/") else None
                if name and _DB_FILE_RE.search(name.name) and (name.parent / "apps.json").is_file():
                    found.append(name.parent)
        return sorted(set(found))
    except (OSError, subprocess.TimeoutExpired):
        return []


def socket_session_dirs(daemon_socket: str, support: Path | None = None) -> list[Path]:
    """The session folder of the daemon listening on `daemon_socket`: `<...>/tui/<session>-<hash>`, its session
    the socket's name (`cmux-app--da60c572.sock` keeps `tui/cmux-app--da60c572-4c066e34fc5ab100`), under
    cmux NEXT's support roots (`builds/<key>/tui`, `tags/<tag>/tui`, or a shared `tui`). The daemon's own name
    for it, whatever key the copy's build identity derived (the side marker's `key=` can differ)."""
    stem = Path(daemon_socket).name.removesuffix(".sock")
    if not stem:
        return []
    found: list[Path] = []
    for root in ([support] if support else support_roots()):
        for top in ("cmux-next", "cmux", "cmux-tui"):
            base = root / top
            for pattern in ("tui", "*/*/tui"):
                for tui in base.glob(pattern):
                    found.extend(p for p in tui.glob(f"{stem}-*") if p.is_dir())
    return sorted(set(found))


def apps_state_dirs(since: float) -> list[Path]:
    """Session folders whose `apps.json` (the apps store, next to `apps-widgets-layout.json`; safe_mode.rs
    `LAUNCHES_FILE`) names the customize app and was written since `since`: where this run's install landed,
    wherever the copy's build identity put its daemon state (`builds/<key>/tui`, `tags/<tag>/tui`, or the
    shared root of a NIGHTLY-keyed copy; build_identity.rs `daemon_state_dir`)."""
    found: list[Path] = []
    skip_dirs = frozenset(("host-exe", "apps", "node_modules", "WebKit"))
    for base in (root / top for root in support_roots() for top in ("cmux-next", "cmux", "cmux-tui")):
        if not base.is_dir():
            continue
        if os.walk is _ORIG_OS_WALK:
            stack = [(os.fspath(base), 0)]
            while stack:
                cur, depth = stack.pop()
                try:
                    with os.scandir(cur) as it:
                        for entry in it:
                            name = entry.name
                            try:
                                if entry.is_dir(follow_symlinks=False):
                                    if depth < 5 and name not in skip_dirs:
                                        stack.append((entry.path, depth + 1))
                                    continue
                                if name != "apps.json":
                                    continue
                                if entry.is_symlink() and entry.is_dir(follow_symlinks=True):
                                    continue
                                if entry.stat().st_mtime >= since and CUSTOMIZE_APP in Path(entry.path).read_text(errors="replace"):
                                    found.append(Path(cur))
                            except OSError:
                                continue
                except OSError:
                    continue
            continue
        for here, subdirs, files in os.walk(base):
            if len(Path(here).relative_to(base).parts) >= 5:
                subdirs[:] = []
            subdirs[:] = [d for d in subdirs if d not in skip_dirs]
            if "apps.json" not in files:
                continue
            state = Path(here) / "apps.json"
            try:
                if state.stat().st_mtime >= since and CUSTOMIZE_APP in state.read_text(errors="replace"):
                    found.append(Path(here))
            except OSError:
                continue
    return sorted(set(found))


def row_widget(ctx: Ctx) -> dict:
    """Widgets (#45106 Mac and web, on the daemon's `apps.widgets.*`): a `cmux.widget/1` extension is offered for
    both places (`apps.widgets.list`), and an op from outside the app cannot place it (only a person's gesture
    may, `apps.origin`). The placed tiles a person would add are then seeded as the daemon saves them
    (`apps-widgets-layout.json` in the copy's own session folder, the copy stopped), and after a relaunch the
    sidebar and a New Tab page draw the widget: its render export ran for each place (`apps-logs`, the mount
    context's `place`) or the window's `apps.views` holds its words. Relaunches the copy: run it last."""
    word = f"{ctx.token} widget"
    started = time.time() - 5
    install = install_customize(ctx, {
        "name": "Rows widget", "description": "A widget.", "runtime": {"main": "main.js"},
        "implements": {"cmux.widget/1": {"export": "renderWidget", "title": "Rows widget", "symbol": "square",
                                         "options": {"sizes": ["small", "medium"], "defaultSize": "small",
                                                     "places": ["newtab", "sidebar"]}}}},
        {"main.js": ("function renderWidget(ctx) {\n"
                     "  const place = (ctx && ctx.place) || 'unknown'\n"
                     f"  console.log({json.dumps(word)} + ' ' + place)\n"
                     f"  return VStack([Text({json.dumps(word)} + ' ' + place)])\n}}\n"
                     "globalThis.__cmuxAppExports = { renderWidget }\n")})

    def listed(place: str) -> dict:
        return store_op(ctx, "apps.widgets.list", {"place": place})

    def offered(reply: dict) -> bool:
        return any(w.get("app") == CUSTOMIZE_APP for w in ((reply.get("data") or {}).get("widgets") or []))

    offers = {place: listed(place) for place in ("sidebar", "newtab")}
    self_place = store_op(ctx, "apps.widgets.layout.edit", {
        "place": "sidebar", "edit": {"op": "add", "app": CUSTOMIZE_APP}, "idempotency_key": f"{ctx.token}-self"})
    tiles = {"sidebar": "w901", "newtab": "w902"}
    layout = {"revision": 1, "next": 903,
              **{place: [{"instance": tile, "app": CUSTOMIZE_APP, "size": "small"}] for place, tile in tiles.items()}}
    dirs = daemon_session_dirs(ctx, started)

    def seed() -> list[str]:
        for d in dirs:
            (d / "apps-widgets-layout.json").write_text(json.dumps(layout, indent=2))
        return [str(d) for d in dirs]

    relaunch = side_relaunch(ctx, seed) if dirs else {
        "skipped": "no daemon session folder: none under builds/<key>/tui, and no apps.json naming the customize app "
                   "written this row under ~/Library/Application Support/{cmux-next,cmux,cmux-tui}"}
    placed = {place: listed(place) for place in tiles}
    # A New Tab page shows the New Tab widget grid. Workspace creation over the control socket starts a terminal,
    # not a New Tab page (b8c9fc7a, NIGHTLY 4905109567701: the sidebar drew the tile, New Tab never mounted), so
    # open the page itself, as row_newtab does.
    opened = ctx.rpc("action.run", {"action": "newTab.page", "focus": True}, timeout=30)
    drawn = {}
    for place in tiles:
        text = f"{word} {place}"
        shown = wait_for(lambda: [v for v in views(ctx, "cmux.widget/1")
                                  if any(text in t for t in v.get("texts") or [])], wait=20)
        drawn[place] = {"views": shown, "log_lines": logs_with(ctx, text, wait=5)}
    return {"checks": {"installed": install["installed"],
                       "offered_for_sidebar": offered(offers["sidebar"]),
                       "offered_for_newtab": offered(offers["newtab"]),
                       "op_cannot_place_it": self_place.get("ok") is not True,
                       "layout_read": all(tile in json.dumps(placed[p]) for p, tile in tiles.items()),
                       "sidebar_draws_it": bool(drawn["sidebar"]["views"] or drawn["sidebar"]["log_lines"]),
                       "newtab_draws_it": bool(drawn["newtab"]["views"] or drawn["newtab"]["log_lines"])},
            "install": install, "offers": offers, "self_place": self_place, "relaunch": relaunch,
            "placed": placed, "open": opened, "drawn": drawn, "views": views(ctx)}


row_widget.needs_app = True


NEWTAB_TILE = "w902"


def row_newtab_widget(ctx: Ctx) -> dict:
    """A widget made with `ext new --kind widget` shows on the New Tab page (#46186, the web grid on the daemon's
    `apps.widgets.*`, #44828): the scaffold is built (`ext shot`) and installed as the copy's customize app, with
    one line after its built script that logs each render's mount context and calls the scaffold's own export.
    Its New Tab tile is seeded as the daemon saves a person's Add Widget (`apps-widgets-layout.json` in the
    session folder the daemon holds open, the copy stopped); after a relaunch the daemon lists the tile and a new
    tab's widget grid mounts it: the export ran with `place` newtab and the tile's instance (`apps-logs`).
    Relaunches the copy: run it last."""
    started = time.time() - 5
    word = f"{ctx.token} newtab_widget"
    folder = scaffold_folder(ctx, "newtab-widget")
    made = ctx.ext(["ext", "new", "rows-newtab-widget", "--kind", "widget", "--dir", str(folder), "--json"],
                   timeout=60)
    shot = ctx.ext(["ext", "shot", str(folder), "--json", "--out", str(ctx.work / "newtab-widget.png")])
    keep_in_work(ctx, folder)
    scaffold = json.loads((folder / "cmux-app.json").read_text()) if (folder / "cmux-app.json").is_file() else {}
    main_rel = (scaffold.get("runtime") or {}).get("main") or "dist/main.js"
    built = folder / main_rel
    entry = (scaffold.get("implements") or {}).get("cmux.widget/1") or {}
    export = entry.get("export") or "renderWidget"
    if not built.is_file() or not entry:
        return {"checks": {"scaffolded": made.get("exit") == 0, "built": built.is_file(), "is_widget": bool(entry)},
                "new": {k: made.get(k) for k in ("exit", "json", "stderr")}, "shot_exit": shot.get("exit")}
    probe = ("\n;(() => {\n  const made = globalThis.__cmuxAppExports || {}\n"
             f"  const render = made[{json.dumps(export)}]\n"
             f"  globalThis.__cmuxAppExports = {{ ...made, [{json.dumps(export)}]: (ctx) => {{\n"
             f"    console.log({json.dumps(word)} + ' ' + (ctx && ctx.place) + ' ' + (ctx && ctx.instance))\n"
             "    return render(ctx)\n  } }\n})()\n")
    manifest = {k: v for k, v in scaffold.items() if k not in ("$schema", "id", "version", "manifestVersion",
                                                               "engines", "files")}
    install = install_customize(ctx, manifest, {main_rel: built.read_text() + probe})
    offered = store_op(ctx, "apps.widgets.list", {"place": "newtab"})
    layout = {"revision": 1, "next": 903,
              "newtab": [{"instance": NEWTAB_TILE, "app": CUSTOMIZE_APP, "size": entry.get("options", {})
                          .get("defaultSize", "small")}]}
    dirs = daemon_session_dirs(ctx, started)

    def seed() -> list[str]:
        for d in dirs:
            (d / "apps-widgets-layout.json").write_text(json.dumps(layout, indent=2))
        return [str(d) for d in dirs]

    relaunch = side_relaunch(ctx, seed) if dirs else {"skipped": "no daemon session folder (open_state_dirs, "
                                                                  "socket_session_dirs, apps_state_dirs)"}
    placed = store_op(ctx, "apps.widgets.list", {"place": "newtab"})
    on_disk = {str(d): (d / "apps-widgets-layout.json").read_text()[:400]
               if (d / "apps-widgets-layout.json").is_file() else None for d in dirs}
    # The New Tab page itself: a new workspace starts a terminal, and drew this grid only when the relaunch
    # restored a New Tab page.
    opened = ctx.rpc("action.run", {"action": "newTab.page", "focus": True}, timeout=30)
    drawn = logs_with(ctx, f"{word} newtab {NEWTAB_TILE}", wait=30)
    return {"checks": {"scaffolded": made.get("exit") == 0, "built": True, "installed": install["installed"],
                       "offered_for_newtab": any(w.get("app") == CUSTOMIZE_APP
                                                 for w in ((offered.get("data") or {}).get("widgets") or [])),
                       "state_folder_found": bool(dirs),
                       "layout_read": NEWTAB_TILE in json.dumps((placed.get("data") or {}).get("layout")),
                       "newtab_draws_it": bool(drawn)},
            "new": {k: made.get(k) for k in ("exit", "json")}, "shot_exit": shot.get("exit"), "main": main_rel,
            "export": export, "install": install, "dirs": [str(d) for d in dirs], "relaunch": relaunch,
            "layout_on_disk": on_disk,
            "placed": placed, "open": opened, "log_lines": drawn, "any_render": logs_with(ctx, word, wait=2)}


row_newtab_widget.needs_app = True


def row_background_events(ctx: Ctx) -> dict:
    """Background workers (#43018, #49223): an `onEvent:workspace.changed` app with no view open subscribes at
    init and counts the workspace events three new workspaces make (`apps-logs`), with no view of it open."""
    word = f"{ctx.token}-bg"
    install = install_customize(ctx, {
        "name": "Rows background", "description": "Counts workspace events with no view.",
        "runtime": {"main": "main.js"}, "activation": ["onEvent:workspace.changed"],
        "scopes": {"workspace:read": "Count workspace changes."}},
        {"main.js": ("let n = 0\n"
                     f"cmux.events.on('workspace.changed', () => {{ n += 1; console.log({json.dumps(word)} + ' event ' + n) }})\n"
                     f"console.log({json.dumps(word)} + ' subscribed')\n"
                     "globalThis.__cmuxAppExports = {}\n")})
    subscribed = logs_with(ctx, f"{word} subscribed")
    made = [ctx.rpc("action.run", {"action": "workspace.newAtBottom"}, timeout=30) for _ in range(3)]
    counted = wait_for(lambda: (lines := logs_with(ctx, f"{word} event", wait=0)) and
                       any(line.endswith(" event 3") or re.search(r" event ([3-9]|\d\d+)$", line) for line in lines)
                       and lines, wait=20) or logs_with(ctx, f"{word} event", wait=0)
    open_views = views(ctx)
    return {"checks": {"installed": install["installed"], "subscribed_with_no_view": bool(subscribed),
                       "counted_three_events": bool(counted) and any(re.search(r" event ([3-9]|\d\d+)$", line)
                                                                     for line in counted),
                       "no_view_open": not open_views},
            "install": install, "subscribed": subscribed, "event_lines": counted, "new_workspaces": made,
            "views": open_views}


row_background_events.needs_app = True


def row_status(ctx: Ctx) -> dict:
    """Status items (#47317): a `cmux.status/1` app is listed by `apps.status.list` in the titlebar, the Mac
    mounts it (its render export runs, `apps-logs`), and a saved manifest that moves it to the menu bar and
    retitles it is the next answer, with no relaunch."""
    word = f"{ctx.token} status"

    def sample(title: str, placement: str) -> dict:
        return install_customize(ctx, {
            "name": "Rows status", "description": "A status item.", "runtime": {"main": "main.js"},
            "implements": {"cmux.status/1": {"export": "renderStatus", "title": title, "symbol": "bolt",
                                             "options": {"placement": placement}}}},
            {"main.js": ("function renderStatus() {\n"
                         f"  console.log({json.dumps(word)} + ' rendered')\n"
                         f"  return HStack([Text({json.dumps(title)})])\n}}\n"
                         "globalThis.__cmuxAppExports = { renderStatus }\n")})

    def listed(title: str, place: str):
        def probe():
            reply = store_op(ctx, "apps.status.list")
            items = [i for i in (reply.get("data") or {}).get("items") or [] if i.get("app") == CUSTOMIZE_APP]
            return items if any(i.get("title") == title and i.get("place") == place for i in items) else None
        return wait_for(probe, wait=15)

    first = sample(f"Rows {ctx.token[-4:]}", "titlebar")
    in_titlebar = listed(f"Rows {ctx.token[-4:]}", "titlebar")
    rendered = logs_with(ctx, f"{word} rendered") if ctx.control else []
    status_views = views(ctx, "cmux.status/1") if ctx.control else []
    second = sample(f"Moved {ctx.token[-4:]}", "menuBar")
    in_menu = listed(f"Moved {ctx.token[-4:]}", "menuBar")
    checks = {"installed": first["installed"] and second["installed"], "listed_in_titlebar": bool(in_titlebar),
              "save_moved_and_retitled": bool(in_menu)}
    if ctx.control:
        checks["mounted_by_mac"] = bool(rendered) or bool(status_views)
    return {"checks": checks, "install": [first, second], "titlebar": in_titlebar, "menu_bar": in_menu,
            "log_lines": rendered, "views": status_views}


def op_sample(ctx: Ctx, name: str, extra: dict, op_extra: dict | None = None) -> tuple[dict, str, str]:
    """Installs a customize app with one catalog op (`local.customize.<verb>`, export `go`) that logs its
    args with a token word; `extra` adds manifest keys (`cli`, `contributes`), `op_extra` catalog keys."""
    verb, word = f"probe{ctx.token[-6:]}", f"{ctx.token}-{name}-ran"
    op_name = f"local.customize.{verb}"
    catalog = {"family": "local.customize", "owner": f"app:{CUSTOMIZE_APP}", "operations": [{
        "name": op_name, "owner": f"app:{CUSTOMIZE_APP}", "class": "read", "risk": "read",
        "idempotency": "forbidden", "focuses": False,
        "input": {"type": "object", "additionalProperties": True, "properties": {}, "required": []},
        "docs": f"Rows probe for {name}.", "since": "local.customize/1", "export": "go", **(op_extra or {})}]}
    install = install_customize(ctx, {"name": f"Rows {name}", "description": f"A {name} probe.",
                                      "runtime": {"main": "main.js"}, "catalog": "catalog.json", **extra},
                                {"catalog.json": json.dumps(catalog, indent=2),
                                 "main.js": ("function go(args) {\n"
                                             f"  console.log({json.dumps(word)} + ' ' + JSON.stringify(args || {{}}))\n"
                                             f"  return {{ ran: {json.dumps(word)} }}\n}}\n"
                                             "globalThis.__cmuxAppExports = { go }\n")})
    return install, op_name, word


def first_workspace(snapshot) -> str | None:
    """The first workspace id in a `snapshot.get` answer (its `workspaces` list, wherever it nests)."""
    if isinstance(snapshot, dict):
        for item in snapshot.get("workspaces") or []:
            if isinstance(item, dict) and item.get("id"):
                return str(item["id"])
        snapshot = list(snapshot.values())
    if isinstance(snapshot, list):
        for item in snapshot:
            found = first_workspace(item)
            if found:
                return found
    return None


def menu_target_passed(logged: list[str], word: str, workspace: str | None, ran: dict) -> bool:
    # action.run exposes the workspace's public id and its key. app.menu.run passes the key to the op.
    resolved = ran.get("resolved") or {}
    if not workspace or resolved.get("id") != workspace or resolved.get("kind") != "workspace":
        return False
    for line in logged:
        try:
            args = json.loads(line.partition(word + " ")[2])
        except ValueError:
            continue
        target = args.get("target") if isinstance(args, dict) else None
        if isinstance(target, dict) and target.get("kind") == "workspace" and target.get("id") and (
                target["id"] == workspace or target["id"] == resolved.get("key")):
            return True
    return False


def row_menus(ctx: Ctx) -> dict:
    """Context menus on cmux's own surfaces (#43006): a manifest's `contributes.menus` row for the sidebar
    workspace menu is in `apps-list` (what the Mac's menu builder reads at each right-click), and the action
    that row runs (`app.menu.run` with the app, the item and the right-clicked workspace, the same action a
    click sends) runs the app's op with the workspace as `args.target`. No click: the row's own action."""
    title = f"Copy branch {ctx.token[-4:]}"
    install, op_name, word = op_sample(ctx, "menus", {"contributes": {"menus": [
        {"id": "copy-branch", "target": "workspace", "title": title, "op": f"local.customize.probe{ctx.token[-6:]}"}]}})
    record = app_record(ctx) or {}
    rows = (((record.get("manifest") or {}).get("contributes") or {}).get("menus")) or []
    workspace = first_workspace(ctx.rpc("snapshot.get", {}, timeout=15))
    ran = ctx.rpc("action.run", {"action": "app.menu.run", "target": f"workspace:{workspace}",
                                 "args": {"app": CUSTOMIZE_APP, "item": "copy-branch"}}, timeout=30) \
        if workspace else {"error": "no workspace in snapshot.get"}
    logged = logs_with(ctx, word)
    return {"checks": {"installed": install["installed"],
                       "menu_row_listed": any(r.get("id") == "copy-branch" and r.get("title") == title
                                              for r in rows if isinstance(r, dict)),
                       "row_action_ran_op": bool(logged),
                       "target_passed": menu_target_passed(logged, word, workspace, ran)},
            "install": install, "menus": rows, "op": op_name, "workspace": workspace, "run": ran,
            "log_lines": logged}


row_menus.needs_app = True


def row_mcp_tools(ctx: Ctx) -> dict:
    """Agent tools from an extension (#43031): an op whose catalog says `mcp.expose: "default"` is a tool in
    the copy's own `cmux mcp serve` (`tools/list`), and `tools/call` runs it in the app (`apps-logs`)."""
    # The CLI is a child of the probe, so it needs the copy's config path explicitly.
    config = ctx.mcp_config
    if config is None:
        config = ctx.work / "mcp-settings.json"
        config.write_text(json.dumps({"agents": {"cmuxMcp": "on"}}))
    install, op_name, word = op_sample(ctx, "mcp", {}, {"mcp": {"expose": "default"}})
    tool = op_name.replace(".", "_").replace("-", "_")
    lines = [{"jsonrpc": "2.0", "id": 1, "method": "initialize",
              "params": {"protocolVersion": "2025-06-18", "capabilities": {},
                         "clientInfo": {"name": "ext-rows-nightly", "version": "1"}}},
             {"jsonrpc": "2.0", "method": "notifications/initialized"},
             {"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}},
             {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": tool, "arguments": {}}}]
    try:
        run = subprocess.run([str(ctx.cli), *ctx.globals_, "mcp", "serve", "--all-tools"],
                             env=os.environ | {"CMUX_NEXT_CONFIG_FILE": str(config.resolve())},
                             input="".join(json.dumps(line) + "\n" for line in lines), capture_output=True,
                             text=True, timeout=60)
        stdout, stderr, exit_ = run.stdout, run.stderr[-2000:], run.returncode
    except (OSError, subprocess.TimeoutExpired) as error:
        stdout, stderr, exit_ = "", str(error), None
    answers = {}
    for line in stdout.splitlines():
        try:
            value = json.loads(line)
        except ValueError:
            continue
        if isinstance(value, dict) and value.get("id") in (1, 2, 3):
            answers[value["id"]] = value
    listed = [t for t in ((answers.get(2) or {}).get("result") or {}).get("tools") or [] if t.get("name") == tool]
    called = answers.get(3) or {}
    logged = logs_with(ctx, word)
    return {"checks": {"installed": install["installed"], "tool_listed": bool(listed),
                       "call_answered": "result" in called and not (called.get("result") or {}).get("isError"),
                       "op_ran": bool(logged)},
            "install": install, "tool": tool, "listed": listed, "call": called, "mcp_exit": exit_,
            "mcp_stderr": stderr, "log_lines": logged}


def row_cli_name(ctx: Ctx) -> dict:
    """Plugin CLI subcommands (#43012): with `cli.name` in the manifest and a `cli.path` on an op, the copy's
    own `cmux <name> <path>` runs that op in the app (`apps-logs`); a path the app lacks is refused."""
    name = f"rows{ctx.token[-6:]}"
    install, op_name, word = op_sample(ctx, "cli", {"cli": {"name": name}}, {"cli": {"path": "go", "visible": True}})
    ran = cli_json(ctx.cli, ["--socket", ctx.daemon], [name, "go"], timeout=60)
    unknown = cli_json(ctx.cli, ["--socket", ctx.daemon], [name, "no-such-verb"], timeout=60)
    logged = logs_with(ctx, word)
    return {"checks": {"installed": install["installed"], "cli_ran": ran.get("exit") == 0, "op_ran": bool(logged),
                       "unknown_path_refused": unknown.get("exit") not in (0, None)},
            "install": install, "cli_name": name, "op": op_name, "run": ran, "unknown": unknown,
            "log_lines": logged}


def row_settings(ctx: Ctx) -> dict:
    """Extension settings (#43022): a manifest `settings` schema is listed by `apps.settings.list` with its
    defaults, the running host gets those values at init (its `cmux.app.settings()` logged, `apps-logs`), and a
    change from outside the app is refused: `apps.settings.set` is the person's own (Settings > Extensions, the
    verified app connection, Gate A2), so neither a plain CLI call nor one claiming origin `user` stores it, and
    the listed values stay the defaults."""
    word = f"{ctx.token}-settings"
    defaults = {"greeting": f"Hi {ctx.token[-4:]}", "limit": 10}
    install = install_customize(ctx, {
        "name": "Rows settings", "description": "Reads its own settings.", "runtime": {"main": "main.js"},
        "activation": ["onStartup"],
        "settings": {"type": "object", "properties": {
            "greeting": {"type": "string", "title": "Greeting", "default": defaults["greeting"], "maxLength": 40},
            "limit": {"type": "integer", "title": "Limit", "minimum": 1, "maximum": 50,
                      "default": defaults["limit"]}}}},
        {"main.js": (f"console.log({json.dumps(word)} + ' init ' + JSON.stringify(cmux.app.settings()))\n"
                     "globalThis.__cmuxAppExports = {}\n")})

    def listed():
        reply = store_op(ctx, "apps.settings.list")
        rows = [a for a in (reply.get("data") or {}).get("apps") or [] if a.get("app") == CUSTOMIZE_APP]
        return rows[0] if rows else None

    row = wait_for(listed, wait=15) or {}
    init = logs_with(ctx, f"{word} init")
    change = {"limit": 25}
    plain = store_op(ctx, "apps.settings.set", {"app": CUSTOMIZE_APP, "values": change,
                                                "idempotency_key": f"{ctx.token}-set"})
    claimed = op(ctx, {"cmd": "apps-store", "origin": "user", "op": "apps.settings.set",
                       "args": {"app": CUSTOMIZE_APP, "values": change, "idempotency_key": f"{ctx.token}-user"}})
    after = listed() or {}
    properties = (row.get("schema") or {}).get("properties") or {}
    return {"checks": {"installed": install["installed"],
                       "listed_with_schema": set(defaults) <= set(properties),
                       "defaults_listed": all((row.get("values") or {}).get(k) == v for k, v in defaults.items()),
                       "host_got_defaults": any(json.dumps(defaults["greeting"]) in line for line in init),
                       "cli_set_refused": plain.get("ok") is not True,
                       "claimed_user_set_refused": claimed.get("ok") is not True,
                       "values_unchanged": (after.get("values") or {}).get("limit") == defaults["limit"]},
            "install": install, "listed": row, "log_lines": init, "set": plain, "set_as_user": claimed,
            "after": after}


def row_git_install(ctx: Ctx) -> dict:
    """Installs from a source (#42068 `cmux ext add SOURCE`, #44897 git references). With no network: a local
    folder (an `ext new` scaffold, itself a git repo) loads through `ext add` in the copy's daemon without
    installing, and only https repository references are taken. `ext add file://...` is refused, as are
    `catalog.get` (the consent card's fetch) of a `file://` URL, an `http://` URL ("only https repositories
    install") and an https URL on a host that is not a public name; none of them fetches. One pinned https
    github.com link is fetched, loaded and listed (`github_url_installed`, the network). `apps.update`'s
    `apps.update.needs_consent` needs an installed fetched app: not here."""
    folder = scaffold_folder(ctx, "git-src")
    made = ctx.ext(["ext", "new", f"rows-git{ctx.token[-4:]}", "--kind", "section", "--dir", str(folder),
                    "--json"], timeout=60)
    added = ctx.ext(["ext", "add", str(folder), "--json", "--no-install"], timeout=120)
    answer = added.get("json") if isinstance(added.get("json"), dict) else {}
    by_file = ctx.ext(["ext", "add", folder.as_uri(), "--json", "--no-install"], timeout=60)

    def staged(reference: str) -> dict:
        return store_op(ctx, "apps.catalog.get", {"app": reference})

    stages = {"file": staged(folder.as_uri()), "http": staged("http://example.com/owner/repo"),
              "private_host": staged("https://localhost/owner/repo")}

    def said(reply: dict, text: str) -> bool:
        return reply.get("ok") is not True and text in json.dumps(reply.get("error"))

    keep_in_work(ctx, folder)
    github = github_install(ctx)
    return {"checks": {"github_url_installed": github["installed"],
                       "scaffolded": made.get("exit") == 0 and (folder / ".git").exists(),
                       "folder_added": added.get("exit") == 0 and answer.get("ok") is not False
                       and bool(answer.get("app")),
                       "file_url_add_refused": by_file.get("exit") not in (0, None),
                       "file_url_not_staged": stages["file"].get("ok") is not True,
                       "http_refused_https_only": said(stages["http"], "only https"),
                       "private_host_refused": said(stages["private_host"], "public host")},
            "new": {k: made.get(k) for k in ("exit", "json", "stderr")}, "add": added, "add_file_url": by_file,
            "catalog_get": stages, "github": github}


# A public manaflow-ai example repository (its built script committed, so it loads with no build), pinned.
GITHUB_PINNED_COMMIT = "045033d72611844e7d5fc421140cea4be4cf7a50"


def github_install(ctx: Ctx) -> dict:
    """`cmux ext add https://github.com/OWNER/REPO/tree/COMMIT` (the network): the daemon fetches that commit
    and loads it, and `ext list --json` lists it with that link as where it came from. `--no-install` leaves
    out the consent card, which only the person answers; the extension is loaded and listed either way.
    Removed again after (`ext remove`)."""
    link = f"https://github.com/manaflow-ai/focus-timer/tree/{GITHUB_PINNED_COMMIT}"
    added = ctx.ext(["ext", "add", link, "--json", "--no-install"], timeout=180)
    answer = added.get("json") if isinstance(added.get("json"), dict) else {}
    listed = ctx.ext(["ext", "list", "--json"], timeout=60)
    rows = [r for r in ((listed.get("json") or {}).get("extensions") or []) if isinstance(r, dict)]
    row = next((r for r in rows if GITHUB_PINNED_COMMIT in json.dumps(r.get("from"))), None)
    app = (row or {}).get("app") or answer.get("app")
    removed = ctx.ext(["ext", "remove", app], timeout=60) if isinstance(app, str) and app.startswith("local/") \
        else None
    loaded = added.get("exit") == 0 and answer.get("ok") is True \
        and (answer.get("from") or {}).get("commit") == GITHUB_PINNED_COMMIT
    return {"installed": loaded and bool(row), "loaded": loaded, "listed": row, "link": link, "add": added,
            "list_exit": listed.get("exit"), "removed": removed and removed.get("exit")}


def row_toolbar(ctx: Ctx) -> dict:
    """Toolbar items (#47325): a manifest's `contributes.toolbarItems` button whose action is one of the app's
    own catalog ops is listed by `apps.toolbar.list` (the daemon answer the Mac toolbar draws) with that op and
    its args, and a saved manifest that retitles it is the next answer, with no relaunch. The click runs as the
    person (`apps-run` origin `user`, the verified app only), so the CLI claiming it is refused."""
    def sample(title: str) -> tuple[dict, str, str]:
        verb = f"probe{ctx.token[-6:]}"
        return op_sample(ctx, "toolbar", {"contributes": {"toolbarItems": [{
            "id": "rows", "kind": "button", "title": title, "icon": {"symbol": "star"},
            "action": {"op": f"local.customize.{verb}", "args": {"from": "toolbar"}}, "order": 20}]}})

    def listed(title: str):
        def probe():
            reply = store_op(ctx, "apps.toolbar.list")
            items = [i for i in (reply.get("data") or {}).get("items") or [] if i.get("app") == CUSTOMIZE_APP]
            return items if any(i.get("title") == title for i in items) else None
        return wait_for(probe, wait=15)

    first_title, second_title = f"Rows {ctx.token[-4:]}", f"Retitled {ctx.token[-4:]}"
    first, op_name, word = sample(first_title)
    shown = listed(first_title) or []
    claimed = op(ctx, {"cmd": "apps-run", "origin": "user", "app": CUSTOMIZE_APP, "op": op_name,
                       "args": {"from": "toolbar"}})
    second, _, _ = sample(second_title)
    retitled = listed(second_title) or []
    return {"checks": {"installed": first["installed"] and second["installed"],
                       "listed_with_its_op": any(i.get("op") == op_name and (i.get("args") or {}).get("from")
                                                 == "toolbar" for i in shown),
                       "save_retitled": bool(retitled),
                       "cli_click_as_person_refused": claimed.get("ok") is not True},
            "install": [first, second], "op": op_name, "listed": shown, "retitled": retitled,
            "run_as_user": claimed}


def row_overlay(ctx: Ctx) -> dict:
    """Overlays (#43014): an app whose `cmux.pane/1` declares `presentation.overlay` opens one only from the
    person's gesture. An `apps-mount` on the overlay surface from the CLI is refused (`apps.overlay_gesture`),
    and so is one claiming origin `user` (the verified app only); nothing floats in front of the person."""
    word = f"{ctx.token} overlay"
    install = install_customize(ctx, {
        "name": "Rows overlay", "description": "An overlay pane.", "runtime": {"main": "main.js"},
        "implements": {"cmux.pane/1": {"export": "renderPane", "title": "Rows overlay"}},
        "presentation": {"overlay": {"width": 360, "height": 240}}},
        {"main.js": ("function renderPane() {\n"
                     f"  console.log({json.dumps(word)} + ' rendered')\n"
                     f"  return VStack([Text({json.dumps(word)})])\n}}\n"
                     "globalThis.__cmuxAppExports = { renderPane }\n")})
    context = {"surface": "overlay", "contribution": f"{CUSTOMIZE_APP}#cmux.pane/1"}
    mount = {"cmd": "apps-mount", "app": CUSTOMIZE_APP, "interface": "cmux.pane/1", "context": context}
    plain = op(ctx, {**mount, "mount_id": f"{ctx.token}-o1"})
    claimed = op(ctx, {**mount, "origin": "user", "mount_id": f"{ctx.token}-o2"})
    for reply, mount_id in ((plain, "o1"), (claimed, "o2")):
        if reply.get("ok") is True:
            op(ctx, {"cmd": "apps-unmount", "mount_id": f"{ctx.token}-{mount_id}"})
    return {"checks": {"installed": install["installed"],
                       "cli_overlay_refused": plain.get("ok") is not True
                       and "apps.overlay_gesture" in json.dumps(plain.get("error")),
                       "claimed_user_overlay_refused": claimed.get("ok") is not True},
            "install": install, "mount": plain, "mount_as_user": claimed,
            "log_lines": logs_with(ctx, f"{word} rendered", wait=2)}


FORK_APP = "widget-clock"


def row_fork(ctx: Ctx) -> dict:
    """Forkable built-ins (#43005): a first-party app copied as a user's fork (first-party-apps/fork-check.ts's
    rewrite: id `local/fork-<name>`, its catalog ops' owner) loads in the copy's daemon from its own folder
    with `ext shot --json` (`ext dev --once`, no install) and draws its scene."""
    source = ROOT / "first-party-apps" / FORK_APP
    folder = ctx.work / f"fork-{FORK_APP}"
    shutil.rmtree(folder, ignore_errors=True)
    shutil.copytree(source, folder, ignore=shutil.ignore_patterns("node_modules", "test", "preview", "screenshots"))
    fork_id = f"local/fork-{FORK_APP}"
    manifest_path = folder / "cmux-app.json"
    manifest = json.loads(manifest_path.read_text())
    original = manifest.get("id")
    manifest["id"] = fork_id
    manifest.pop("$schema", None)
    manifest.pop("screenshots", None)
    manifest_path.write_text(json.dumps(manifest, indent=2))
    catalog = manifest.get("catalog")
    if isinstance(catalog, str) and (folder / catalog).is_file():
        data = json.loads((folder / catalog).read_text())
        for entry in data.get("operations") or []:
            if isinstance(entry, dict) and "owner" in entry:
                entry["owner"] = f"app:{fork_id}"
        if "owner" in data:
            data["owner"] = f"app:{fork_id}"
        (folder / catalog).write_text(json.dumps(data, indent=2))
    shot = ctx.ext(["ext", "shot", str(folder), "--json", "--out", str(ctx.work / f"fork-{FORK_APP}.png")])
    answer = shot.get("json") if isinstance(shot.get("json"), dict) else {}
    loaded = answer.get("ok") is True or (answer.get("phase") == "shot" and not answer.get("errors"))
    scene = scene_of(shot)
    # The scene is drawn only with the Mac app; with no app the check is left out, not passed.
    return {"checks": {"forked": original != fork_id, "fork_loaded": loaded,
                       **({"scene_drawn": bool(scene)} if ctx.control else {})},
            "app": FORK_APP, "original_id": original, "fork_id": fork_id,
            "load": {k: answer.get(k) for k in ("ok", "phase", "app", "errors", "placed", "shot", "next")},
            "scene": scene[:20], "shot_exit": shot.get("exit"),
            **({"shot_error": shot.get("stderr") or shot.get("output")} if not loaded else {})}


# The registry's own reviewed listing (cmux-platform `GET /v1/extensions`): a public repository, its built
# script committed, so `ext add` of it fetches and loads with no build.
COMMUNITY_QUERY = "focus"
COMMUNITY_REF = "github.com/manaflow-ai/focus-timer"


def community_list(ctx: Ctx, query: str, wait: float = 45) -> dict:
    """`catalog.list {source: community, query}` (the Extensions page's Community tab), waited for until the
    registry fetch it starts has answered: the first call on a fresh copy answers `refreshing` and no rows."""
    last: dict = {}

    def listed():
        nonlocal last
        last = store_op(ctx, "apps.catalog.list", {"source": "community", "query": query, "refresh": not last})
        data = last.get("data") or {}
        return data if data.get("listings") or (data.get("fetched_at") and not data.get("refreshing")) else None

    return wait_for(listed, wait=wait, step=1) or (last.get("data") or {"reply": last})


def row_community(ctx: Ctx) -> dict:
    """Community catalog (#44898, #45142, #52659): the copy's daemon fetches the public registry, and a query
    (`catalog.list {source: community, query}`) returns a topic-indexed extension with the commit an install
    pins; `catalog.get` of its ref answers its listing; `cmux ext add REF@COMMIT --no-install` fetches that
    commit and loads it as a preview (the install itself is the person's consent card: not clicked here).
    A query that matches nothing returns no rows. `cmux apps list --query` is recorded as well."""
    found = community_list(ctx, COMMUNITY_QUERY)
    rows = [r for r in found.get("listings") or [] if isinstance(r, dict)]
    row = next((r for r in rows if str(r.get("ref", "")).lower() == COMMUNITY_REF), None) or (rows[0] if rows else {})
    reference, commit = row.get("ref"), row.get("commit")
    detail = store_op(ctx, "apps.catalog.get", {"source": "community", "ref": reference or COMMUNITY_REF})
    none = community_list(ctx, f"no-such-ext-{ctx.token}", wait=10)
    added = ctx.ext(["ext", "add", f"{reference}@{commit}", "--json", "--no-install"], timeout=180) \
        if reference and commit else {"exit": None, "error": "no listing to add"}
    answer = added.get("json") if isinstance(added.get("json"), dict) else {}
    cli_query = ctx.ext(["apps", "list", "--query", COMMUNITY_QUERY, "--json"], timeout=60)
    return {"checks": {"registry_answered": bool(found.get("fetched_at")) and not found.get("error"),
                       "query_lists_it": bool(reference) and bool(commit),
                       "get_answers_it": detail.get("ok") is True,
                       "unmatched_query_empty": not (none.get("listings") or []),
                       "add_fetched_and_loaded": added.get("exit") == 0 and answer.get("ok") is True,
                       "add_pinned_to_listed_commit": (answer.get("from") or {}).get("commit") == commit},
            "listing": {k: row.get(k) for k in ("ref", "app", "kind", "name", "commit", "categories")},
            "listed": len(rows), "fetched_at": found.get("fetched_at"), "get": detail, "unmatched": none,
            "add": added, "apps_list_query": cli_query}


def row_updates(ctx: Ctx) -> dict:
    """Extension updates (#44897, #59780, the background check): `apps.updates.list {check: true}` runs the
    update check the daemon runs every 6 h with `updates.checkExtensions` on (each installed git app's
    repository, for a newer commit) and answers it, `checked_at` set and no check errors; the list it answers
    is the one `cmux apps update APP` installs from. The copy has no git app installed (an install is the
    person's consent card), so the check fetches nothing and the list holds no offer, and a plain list (no
    check) answers `checked_at: null`. The offer itself is the daemon test
    `an_update_check_offers_the_newest_tag_and_asks_again_only_for_new_scopes`."""
    plain = store_op(ctx, "apps.updates.list")
    checked = store_op(ctx, "apps.updates.list", {"check": True})
    data = checked.get("data") or {}
    plain_data = plain.get("data") or {}
    refused = store_op(ctx, "apps.update", {"app": CUSTOMIZE_APP, "idempotency_key": f"{ctx.token}-u"})
    return {"checks": {"plain_list_answers": plain.get("ok") is True and plain_data.get("checked_at") is None
                       and plain_data.get("updates") == [],
                       "check_ran": checked.get("ok") is True and isinstance(data.get("checked_at"), int),
                       "no_check_errors": data.get("errors") == [],
                       "no_offer_without_install": data.get("updates") == [],
                       "update_needs_the_person": refused.get("ok") is not True},
            "plain": plain, "checked": checked, "update": refused}


def row_share(ctx: Ctx) -> dict:
    """Sharing with a teammate (#42068, #52747): in a clone of a public extension repository, `cmux ext share
    --json` prints the pinned link (`https://github.com/OWNER/REPO/tree/COMMIT`) and the `cmux ext add` line;
    `cmux ext add LINK --no-install` (what the teammate runs) fetches that commit and loads it. A commit that
    is not pushed is refused with the reason and no link. Nothing is pushed: the clone is in WORK."""
    folder = ctx.work / "share-src"
    shutil.rmtree(folder, ignore_errors=True)
    url = f"https://{COMMUNITY_REF}"
    clone = subprocess.run(["git", "clone", "--quiet", url, str(folder)], capture_output=True, text=True,
                           timeout=120)
    head = subprocess.run(["git", "-C", str(folder), "rev-parse", "HEAD"], capture_output=True,
                          text=True).stdout.strip()
    shared = ctx.ext(["ext", "share", str(folder), "--json"], timeout=60)
    link_answer = shared.get("json") if isinstance(shared.get("json"), dict) else {}
    link = link_answer.get("link")
    added = ctx.ext(["ext", "add", link, "--json", "--no-install"], timeout=180) if link else \
        {"exit": None, "error": "no link"}
    answer = added.get("json") if isinstance(added.get("json"), dict) else {}
    git = ["git", "-C", str(folder), "-c", "user.name=rows", "-c", "user.email=rows@localhost"]
    subprocess.run([*git, "commit", "--quiet", "--allow-empty", "-m", f"{ctx.token} local"], capture_output=True)
    unpushed = ctx.ext(["ext", "share", str(folder), "--json"], timeout=60)
    unpushed_answer = unpushed.get("json") if isinstance(unpushed.get("json"), dict) else {}
    shutil.rmtree(folder, ignore_errors=True)
    return {"checks": {"cloned": clone.returncode == 0 and bool(head),
                       "link_pinned_to_head": link == f"{url}/tree/{head}",
                       "add_line_printed": link_answer.get("add") == f"cmux ext add {link}",
                       "teammate_add_loaded": added.get("exit") == 0 and answer.get("ok") is True,
                       "add_at_shared_commit": (answer.get("from") or {}).get("commit") == head,
                       "unpushed_refused": unpushed.get("exit") not in (0, None) and not unpushed_answer.get("link")
                       and "not pushed" in json.dumps(unpushed_answer.get("blocking"))},
            "head": head, "clone_stderr": clone.stderr[-500:], "share": shared, "add": added,
            "share_unpushed": unpushed}


def row_layout_swap(ctx: Ctx) -> dict:
    """Whole-layout swap as a plugin (capability matrix; `cmux.sidebar/1`, draft #43027): an app implementing
    `cmux.sidebar/1` installs, the window draws it in place of the stock workspace list (`apps.views` holds a
    cmux.sidebar/1 view with its words, or its render export logged), a saved manifest redraws it with no
    relaunch, and with the sample gone no extension sidebar is left (the native list is the fallback). Fails
    while the NIGHTLY has no `cmux.sidebar/1` (the install answers `interface.unknown`). The window draws an
    extension list only for the app `sidebar.workspaceListApp` names (#43027, as row_sidebar_list sets it), so
    the row names the sample there and clears it at the end; with no setting every 11-28 NIGHTLY read-back
    (4216d281, abeec0d3, 76a640f3, fcc9fda4, a687e1d5) mounted no cmux.sidebar/1 view at all."""
    def sample(word: str, sidebar: bool = True) -> dict:
        implements = {"implements": {"cmux.sidebar/1": {"export": "renderSidebar", "title": "Rows sidebar",
                                                         "symbol": "sidebar.left"}}} if sidebar else {}
        return install_customize(ctx, {"name": "Rows sidebar", "description": "A whole-sidebar swap.",
                                       "runtime": {"main": "main.js"}, **implements,
                                       **({"activation": ["onInterface:cmux.sidebar/1"]} if sidebar else {})},
                                 {"main.js": ("function renderSidebar() {\n"
                                              f"  console.log({json.dumps(word)} + ' rendered')\n"
                                              f"  return VStack([Text({json.dumps(word)})])\n}}\n"
                                              "globalThis.__cmuxAppExports = { renderSidebar }\n")})

    def drawn(word: str) -> dict:
        shown = wait_for(lambda: [v for v in views(ctx, "cmux.sidebar/1")
                                  if any(word in t for t in v.get("texts") or [])], wait=20)
        return {"views": shown or [], "log_lines": logs_with(ctx, f"{word} rendered", wait=5)}

    first_word, second_word = f"{ctx.token} sidebar", f"{ctx.token} resaved"
    first = sample(first_word)
    setting = ctx.ext(["settings", "set", "sidebar.workspaceListApp", CUSTOMIZE_APP], timeout=30)
    try:
        first_drawn = drawn(first_word)
        second = sample(second_word)
        second_drawn = drawn(second_word)
        gone = sample(f"{ctx.token} gone", sidebar=False)
        left = wait_for(lambda: not views(ctx, "cmux.sidebar/1"), wait=10)
    finally:
        cleared = ctx.ext(["settings", "set", "sidebar.workspaceListApp", ""], timeout=30)
    return {"checks": {"installed": first["installed"] and second["installed"],
                       "setting_set": setting.get("exit") == 0 and cleared.get("exit") == 0,
                       "sidebar_drawn": bool(first_drawn["views"] or first_drawn["log_lines"]),
                       "save_redraws": bool(second_drawn["views"] or second_drawn["log_lines"]),
                       "stock_sidebar_back": gone["installed"] and bool(left)},
            "install": [first, second, gone], "drawn": [first_drawn, second_drawn],
            "settings_set": setting, "settings_cleared": cleared, "views": views(ctx)}


row_layout_swap.needs_app = True

SDK_PACKAGE = "cmux-extension-sdk"


def npm_version(package: str) -> dict:
    """The registry's latest version of `package` (`npm view PACKAGE version`, read over https)."""
    import urllib.error
    import urllib.request
    try:
        with urllib.request.urlopen(f"https://registry.npmjs.org/{package}/latest", timeout=20) as reply:
            return {"version": json.loads(reply.read()).get("version")}
    except urllib.error.HTTPError as error:
        return {"version": None, "error": f"HTTP {error.code}"}
    except (OSError, ValueError) as error:
        return {"version": None, "error": f"{type(error).__name__}: {error}"}


def npm_checks(npm: dict, package: dict) -> tuple[dict, dict]:
    """typed_sdk's npm check and, when it cannot run, the row's unproven note. Not on npm at all (HTTP 404)
    waits on publishing the SDK, an outward step no unattended run takes, so it reads unproven. Published at
    another version, or an unreadable registry, still fails."""
    if npm.get("error") == "HTTP 404":
        return {}, {"unproven": f"{SDK_PACKAGE} is not on npm (HTTP 404): publishing it is the person's step",
                    "skipped_checks": {"on_npm_at_shipped_version": "not published to npm yet"}}
    return {"on_npm_at_shipped_version": bool(npm.get("version"))
            and npm.get("version") == package.get("version")}, {}


def typecheck(folder: Path) -> dict:
    """`tsc --noEmit -p FOLDER` (the scaffold's tsconfig points `cmux-extension-sdk` at its ./sdk), through
    bunx or npx; `{exit, output}`, exit None when neither is on PATH."""
    runner = shutil.which("bunx") or shutil.which("npx")
    if not runner:
        return {"exit": None, "output": "neither bunx nor npx is on PATH"}
    argv = [runner, "-p", "typescript@5", "tsc", "--noEmit", "-p", str(folder)]
    if runner.endswith("npx"):
        argv.insert(1, "-y")
    try:
        run = subprocess.run(argv, capture_output=True, text=True, timeout=240, cwd=folder)
    except (OSError, subprocess.TimeoutExpired) as error:
        return {"exit": None, "output": f"{type(error).__name__}: {error}"}
    return {"exit": run.returncode, "output": (run.stdout + run.stderr)[-1500:]}


def row_typed_sdk(ctx: Ctx) -> dict:
    """Typed SDK (capability matrix, cmux#42797, #52685): `ext new` in a clean folder outside any checkout
    writes `src/main.ts` on `cmux-extension-sdk` with the SDK this NIGHTLY ships in `./sdk`; the folder
    typechecks against it and a wrong type is refused (`tsc --noEmit`); an edit to the TypeScript source is
    rebuilt and drawn by `ext shot --json` with no install (hot reload from the user's own build); and the
    package is on npm at the shipped version (`npm view cmux-extension-sdk version`). Until the SDK is
    published (an outward step, the matrix's open proof) the npm check is skipped and the row reads unproven."""
    # bun (the rebuild on `ext shot`) and bunx/npx (tsc) where a fleet Mac installs them (rows after this one keep the PATH).
    extra = [str(Path.home() / ".bun/bin"), "/opt/homebrew/bin", "/usr/local/bin"]
    os.environ["PATH"] = os.pathsep.join([d for d in extra if Path(d).is_dir()] + [os.environ.get("PATH", "")])
    folder = ctx.work / "typed-sdk"
    shutil.rmtree(folder, ignore_errors=True)
    made = ctx.ext(["ext", "new", "rows-typed", "--kind", "section", "--dir", str(folder), "--json"], timeout=60)
    read = lambda rel: (folder / rel).read_text() if (folder / rel).is_file() else ""  # noqa: E731
    source, package = read("src/main.ts"), json.loads(read("sdk/package.json") or "{}")
    paths = (json.loads(read("tsconfig.json") or "{}").get("compilerOptions") or {}).get("paths") or {}
    clean = typecheck(folder) if source else {"exit": None, "output": "no scaffold"}
    probe = "\nexport const rowsTypeProbe: number = Text(\"not a number\")\n"
    if source:
        (folder / "src/main.ts").write_text(source + probe)
    broken = typecheck(folder) if source else {"exit": None, "output": "no scaffold"}
    word = f"{ctx.token} typed"
    # A drawn text: the scaffold's first task title ("All done" draws only once every task is done; the
    # scaffold starts at 1 of 3, so editing it changed nothing on screen).
    edited = source.replace('"Review pull requests"', json.dumps(word), 1)
    if source:
        (folder / "src/main.ts").write_text(edited)
    shot = ctx.ext(["ext", "shot", str(folder), "--json", "--out", str(ctx.work / "typed-sdk.png")])
    answer = shot.get("json") if isinstance(shot.get("json"), dict) else {}
    loaded = answer.get("ok") is True or (answer.get("phase") == "shot" and not answer.get("errors"))
    scene = scene_of(shot)
    built = read("dist/main.js")
    npm = npm_version(SDK_PACKAGE)
    npm_check, npm_unproven = npm_checks(npm, package)
    return {"checks": {"scaffolded": made.get("exit") == 0 and bool(source),
                       "imports_sdk": f'from "{SDK_PACKAGE}"' in source,
                       "sdk_ships_in_folder": package.get("name") == SDK_PACKAGE and bool(package.get("version"))
                       and (paths.get(SDK_PACKAGE) or [""])[0].startswith("./sdk/"),
                       "typechecks": clean.get("exit") == 0,
                       "wrong_type_refused": broken.get("exit") not in (0, None),
                       "edit_rebuilt": edited != source and word in built,
                       # With no Mac app nothing is drawn: the edit must load, the drawn check is left out.
                       **({"edit_drawn": loaded and word in json.dumps(scene)} if ctx.control
                          else {"edit_loaded": loaded}),
                       **npm_check},
            **npm_unproven,
            "new": {k: made.get(k) for k in ("exit", "json", "stderr")}, "sdk_version": package.get("version"),
            "tsconfig_paths": paths, "typecheck": clean, "typecheck_wrong_type": broken,
            "bun": shutil.which("bun"), "npm": npm,
            "load": {k: answer.get(k) for k in ("ok", "phase", "app", "errors", "placed", "shot", "next")},
            "scene": scene[:20], "shot_exit": shot.get("exit"),
            **({"shot_error": shot.get("stderr") or shot.get("output")} if not loaded else {})}


# Row name: (its function, the PRs that closed it in code). One entry per row; order is run order: each
# customize row replaces the last one's sample, activation first (it checks no view is open), the rows that
# open a tab last; ext_new uses folders of its own; widget and newtab_widget relaunch the copy, so they
# run last.
def row_agent_prompts(ctx: Ctx) -> dict:
    """The documented palette and /review examples, selected in the published app's GUI."""
    probe = load("ext_rows_agent_prompts", ROOT / "scripts/measure/ext-rows-agent-prompts.py")
    return probe.run(ctx, sys.modules[__name__])


SERVER_SAMPLE = ROOT / "samples/apps/hello-python"


def server_copy(ctx: Ctx) -> Path:
    """The Hello Python sample's server.py, serving the customize app (its APP and FAMILY lines retargeted)."""
    text = (SERVER_SAMPLE / "server.py").read_text()
    text = text.replace('APP = "manaflow-ai/hello-python"', f"APP = {json.dumps(CUSTOMIZE_APP)}")
    text = text.replace('FAMILY = "manaflow_ai.hello_python"', 'FAMILY = "local.customize"')
    path = ctx.work / "servers/server.py"
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text)
    return path


def start_server(ctx: Ctx, script: Path, credential: str) -> tuple[subprocess.Popen, str]:
    """server.py with `credential` in CMUX_APP_CREDENTIAL (never argv), and its first stderr line."""
    env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "CMUX_APP_CREDENTIAL": credential}
    proc = subprocess.Popen([sys.executable, "-I", str(script), "--socket", ctx.daemon], env=env,
                            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
    said: list[str] = []
    reader = threading.Thread(target=lambda: said.append(proc.stderr.readline()), daemon=True)
    reader.start()
    reader.join(20)
    return proc, (said[0].strip() if said else "")


def apps_run(ctx: Ctx, op_name: str, args: dict) -> dict:
    """`cmux-tui apps run local/customize OP --args JSON`, as {exit, json, stderr}."""
    argv = [str(ctx.raw_cli or ctx.cli), "--socket", ctx.daemon, "apps", "run", CUSTOMIZE_APP, op_name,
            "--args", json.dumps(args)]
    try:
        run = subprocess.run(argv, capture_output=True, text=True, timeout=30)
    except (OSError, subprocess.TimeoutExpired) as error:
        return {"exit": None, "json": None, "stderr": str(error)}
    return {"exit": run.returncode, "json": last_json(run.stdout), "stderr": run.stderr.strip()[-600:]}


def stop(proc: subprocess.Popen | None) -> int | None:
    """A refused server exits by itself (give it a moment); a serving one is stopped."""
    if proc is None:
        return None
    with contextlib.suppress(subprocess.TimeoutExpired):
        proc.wait(3)
    if proc.poll() is None:
        proc.terminate()
        try:
            proc.wait(10)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait(5)
    return proc.returncode


def row_servers(ctx: Ctx) -> dict:
    """Any-language servers (#49223): the Hello Python sample's server (samples/apps/hello-python, `server.kind
    external`), retargeted to the customize app. With no server connected `apps run` answers at once
    (`apps.server_unavailable`); a server with no credential or a made-up one is refused
    (`apps.server_credential`); a CLI connection cannot approve a credential (only the person does, origin
    user from the verified cmux app). The served leg (approve a credential, start server.py with it, `apps run`
    answers from Python) needs the person's approval: when this run cannot get one the row is `unproven`
    (neither passed nor failed), never a pass."""
    hello, status = "local.customize.hello", "local.customize.status"

    def operation(name: str, docs: str, properties: dict) -> dict:
        return {"name": name, "owner": f"app:{CUSTOMIZE_APP}", "class": "read", "risk": "read",
                "idempotency": "forbidden", "focuses": False,
                "input": {"type": "object", "additionalProperties": False, "properties": properties,
                          "required": []},
                "docs": docs, "since": "local.customize/1"}

    catalog = {"family": "local.customize", "owner": f"app:{CUSTOMIZE_APP}", "operations": [
        operation(hello, "Greets you from the Python server.",
                  {"name": {"type": "string", "minLength": 1, "maxLength": 100}}),
        operation(status, "How many ops the Python server answered.", {})]}
    install = install_customize(ctx, {
        "name": "Rows server", "description": "An external server in Python.", "catalog": "catalog.json",
        "server": {"kind": "external", "instances": "user", "hosts": ["local"]},
        "scopes": {"server:execute": "Answer this app's commands from a Python process you start.",
                   "local.customize:read": "Run this app's greeting and status commands."}},
        {"catalog.json": json.dumps(catalog, indent=2)})
    script = server_copy(ctx)
    listed = store_op(ctx, "apps.settings.list")
    servers = (listed.get("data") or {}).get("servers") if isinstance(listed.get("data"), dict) else None
    entry = next((s for s in servers or [] if s.get("app") == CUSTOMIZE_APP), None)
    approved_at_install = "server:execute" in ((install.get("record") or {}).get("grants") or [])

    unavailable = apps_run(ctx, hello, {})
    refused = {}
    for label, credential in (("none", ""), ("made_up", "cmuxsrv1_madeup")):
        proc, said = start_server(ctx, script, credential)
        refused[label] = {"said": said, "exit": stop(proc)}
    cli_approve = op(ctx, {"cmd": "apps-server-credential", "app": CUSTOMIZE_APP})
    asked_user = op(ctx, {"cmd": "apps-server-credential", "origin": "user", "app": CUSTOMIZE_APP})
    credential = ((asked_user.get("data") or {}) if asked_user.get("ok") else {}).get("credential")

    def refused_with(reply: dict, *codes: str) -> bool:
        return reply.get("ok") is not True and any(c in json.dumps(reply.get("error")) for c in codes)

    not_served = "server_unavailable" in unavailable["stderr"] or "server_unapproved" in unavailable["stderr"]
    checks = {"installed": install["installed"],
              "unavailable_without_server": unavailable["exit"] not in (0, None) and not_served,
              "cli_cannot_approve": refused_with(cli_approve, "apps.gesture_required", "origin")}
    skipped: dict = {}
    if approved_at_install:
        checks |= {"no_credential_refused": "apps.server_credential" in refused["none"]["said"],
                   "made_up_credential_refused": "apps.server_credential" in refused["made_up"]["said"]}
    else:
        # Without server:execute (granted only by the person's install card) the gate refuses every server
        # before its credential is read (cmux-tui-core apps/servers.rs, `apps.server_unapproved`): that refusal
        # is proven here; the credential refusals are unreachable, so unproven, never failed or passed.
        checks["unapproved_server_refused"] = all(
            "refused: apps.server_unapproved" in r["said"] and r["exit"] not in (0, None) for r in refused.values())
        skipped = {k: "needs server:execute, granted only by the person's install card"
                   for k in ("no_credential_refused", "made_up_credential_refused")}
    if servers is not None:  # the daemon lists external servers for Settings > Extensions (cmux#63365)
        checks["listed_in_settings"] = bool(entry) and entry.get("kind") == "external"
    result = {"install": install, "approved_at_install": approved_at_install, "settings_entry": entry,
              "settings_lists_servers": servers is not None, "unavailable": unavailable, "refused": refused,
              "cli_approve": cli_approve, "user_approve": {k: v for k, v in asked_user.items() if k != "data"},
              **({"skipped_checks": skipped} if skipped else {})}
    if not credential:
        result["unproven"] = ("served leg needs the person's approval: server:execute granted "
                              f"({approved_at_install}) and a credential approved in the cmux app (origin user, "
                              "Settings > Extensions); this run could not get one")
        result["checks"] = checks
        return result
    proc, said = start_server(ctx, script, credential)
    try:
        greeted = apps_run(ctx, hello, {"name": "Leo"})
        counted = apps_run(ctx, status, {})
    finally:
        exit_code = stop(proc)
    checks |= {"served_with_credential": "serving" in said,
               "hello_answered": ((greeted["json"] or {}).get("value") or {}).get("text") == "Hello, Leo, from Python",
               "status_answered": ((counted["json"] or {}).get("value") or {}).get("served") == 2}
    result |= {"checks": checks, "served": {"said": said, "exit": exit_code}, "hello": greeted, "status": counted}
    return result


ROWS = {
    "agent_prompts": (row_agent_prompts, "#56371 #60996"),
    "activation": (row_activation, "#43018"),
    "opener": (row_opener, "#43007"),
    "composer": (row_composer, "#43032 #49239"),
    "chat_widget": (row_chat_widget, "#43030 #43040"),
    "background_events": (row_background_events, "#43018 #49223"),
    "status": (row_status, "#47317"),
    "menus": (row_menus, "#43006"),
    "mcp_tools": (row_mcp_tools, "#43031"),
    "cli_name": (row_cli_name, "#43012"),
    "fork": (row_fork, "#43005"),
    "ext_new": (row_ext_new, "#43371 #44828 #44877"),
    "newtab": (row_newtab, "#42998"),
    "sidebar_list": (row_sidebar_list, "#43027"),
    "web_pane": (row_web_pane, "#41546 #43033"),
    "widget": (row_widget, "#45106"),
    "newtab_widget": (row_newtab_widget, "#44828 #46186"),
    "settings": (row_settings, "#43022"),
    "git_install": (row_git_install, "#42068 #44897"),
    "toolbar": (row_toolbar, "#47325"),
    "overlay": (row_overlay, "#43014"),
    "community": (row_community, "#44898 #45142 #52659"),
    "updates": (row_updates, "#44897 lane/ext-update-offer"),
    "share": (row_share, "#42068 #52747"),
    "layout_swap": (row_layout_swap, "#43027"),
    "typed_sdk": (row_typed_sdk, "#42797 #52685"),
    "servers": (row_servers, "#49223 #63365"),
}


def run_rows(ctx: Ctx, names: list[str]) -> dict:
    rows = {}
    for name in names:
        fn, prs = ROWS[name]
        if getattr(fn, "needs_app", False) and not ctx.control:
            rows[name] = {"ok": None, "prs": prs, "skipped": "needs the Mac app's control socket"}
            continue
        started = time.monotonic()
        try:
            result = fn(ctx)
        except Exception as error:  # a row's failure is its own; the rest still run
            result = {"checks": {"ran": False}, "error": f"{type(error).__name__}: {error}"}
        result["ok"] = bool(result.get("checks")) and all(result["checks"].values())
        if result["ok"] and result.get("unproven"):
            result["ok"] = None  # what it could check held; the row's claim is not proven: never a pass
        rows[name] = {"ok": result.pop("ok"), "prs": prs, "ms": round((time.monotonic() - started) * 1000), **result}
        print(f"EXT_ROWS_NIGHTLY row {name} ok={rows[name]['ok']} {json.dumps(rows[name]['checks'])}", flush=True)
    return rows


def raw_cli_for(cli: Path, work: Path) -> Path:
    """The bundled binary under the `cmux-tui` name (the `raw` scope is that name's): the bundle's own when
    it has one, else a link to `cmux` in WORK."""
    beside = cli.parent / "cmux-tui"
    if beside.exists():
        return beside
    link = work / "bin/cmux-tui"
    link.parent.mkdir(parents=True, exist_ok=True)
    if not link.exists():
        link.symlink_to(cli)
    return link


def attach_copy(app: Path, cli: Path, pid_file: Path, socket_hint: str | None = None) -> tuple[str, str]:
    """The running copy's control socket and daemon socket, the daemon started by a workspace with a terminal."""
    app_pid = int(pid_file.read_text().strip())
    control = reload_nightly.wait_until("the copy's control socket", time.monotonic() + 120,
                                        lambda: control_socket(app_pid, socket_hint))
    reload_nightly.bench.rpc_at(control, "action.run", {"action": "workspace.newAtBottom"}, timeout=30)
    reload_nightly.bench.rpc_at(control, "action.run", {"action": "newSurface"}, timeout=30)
    daemon = reload_nightly.wait_until("the copy's daemon", time.monotonic() + 180,
                                       lambda: reload_nightly.hot.find_socket(app, cli))
    return control, daemon


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--app", help="the running side-instance copy")
    parser.add_argument("--pid-file", help="the copy's pid file")
    parser.add_argument("--cli", help="a cmux binary, with --daemon-socket (no Mac app)")
    parser.add_argument("--daemon-socket")
    parser.add_argument("--bundle", help="with --cli: the NIGHTLY bundle the binary came from, for the receipt")
    parser.add_argument("--control-socket")
    parser.add_argument("--cu-host", choices=["nightly"], help="preflight the installed fleet NIGHTLY host")
    parser.add_argument("--mcp-config", type=Path, help="the private settings file prepared for the MCP probe")
    parser.add_argument("--customize", required=True, help="the copy's own customize folder")
    parser.add_argument("--out", required=True)
    # Input-driving GUI checks are explicit opt-ins; preserve the default read-only rows.
    parser.add_argument("--rows", default=",".join(n for n in ROWS if n != "agent_prompts"))
    args = parser.parse_args()
    names = [n for n in args.rows.split(",") if n]
    unknown = [n for n in names if n not in ROWS]
    if unknown:
        parser.error(f"unknown rows {unknown}; rows are {', '.join(ROWS)}")
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    receipt: dict = {"host": os.uname().nodename, "rows_asked": names}
    if args.app:
        app = Path(args.app)
        cli = (app / reload_nightly.hot.BIN / "cmux").resolve()
        receipt |= {"app": str(app), **reload_nightly.hot.app_commit_receipt(app)}
        control, daemon = attach_copy(app, cli, Path(args.pid_file), args.control_socket)
    elif args.cli and args.daemon_socket:
        cli, daemon, control = Path(args.cli).resolve(), args.daemon_socket, args.control_socket
        receipt["mode"] = "cli"  # no Mac app: rows that need it are skipped, drawn-scene checks left out
        if args.bundle:
            receipt |= {"app": args.bundle, **reload_nightly.hot.app_commit_receipt(Path(args.bundle))}
    else:
        parser.error("give --app and --pid-file, or --cli and --daemon-socket")
    receipt["version"] = subprocess.run([str(cli), "--version"], capture_output=True, text=True).stdout.strip()
    receipt |= {"daemon_socket": daemon, "control_socket": control}
    ctx = Ctx(cli=cli, daemon=daemon, customize=Path(args.customize), work=out / "work", control=control,
              mcp_config=args.mcp_config, cu_host=args.cu_host,
              app=Path(args.app) if args.app else None, pid_file=Path(args.pid_file) if args.pid_file else None)
    ctx.work.mkdir(parents=True, exist_ok=True)
    ctx.raw_cli = raw_cli_for(cli, ctx.work)
    receipt["token"] = ctx.token
    try:
        receipt["rows"] = run_rows(ctx, names)
    finally:
        shutil.rmtree(ctx.fresh, ignore_errors=True)
    ran = [r for r in receipt["rows"].values() if r["ok"] is not None]
    receipt["ok"] = bool(ran) and all(r["ok"] for r in ran)
    receipt["passed"] = sorted(n for n, r in receipt["rows"].items() if r["ok"])
    receipt["failed"] = sorted(n for n, r in receipt["rows"].items() if r["ok"] is False)
    receipt["unproven"] = sorted(n for n, r in receipt["rows"].items() if r["ok"] is None and r.get("unproven"))
    (out / "receipt.json").write_text(json.dumps(receipt, indent=2))
    print("EXT_ROWS_NIGHTLY " + json.dumps(receipt), flush=True)
    return 0 if receipt["ok"] else 1


if __name__ == "__main__":
    sys.exit(main())
