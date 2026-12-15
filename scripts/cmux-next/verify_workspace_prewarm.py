#!/usr/bin/env python3
"""Live check of the workspace warm-up (plans/cmux-next/workspace-prewarm-DESIGN.md) on a running DEV or bench app.

Run on a fleet capture Mac against an app already launched there (`build-fleet/capture-host launch` prints its
socket), never on a person's Mac:

    verify_workspace_prewarm.py --socket SOCK --cli "<app>/Contents/Resources/bin/cmux" --out DIR [--trials 3]

Only the app's control socket: actions (`workspace.newAtBottom`, `renameWorkspace`, `goToWorkspace`), `debug.mouse`
(real pointer events on a sidebar row: a `move` is a rest, a `click` the select), `debug.new_tab {frame_strip}` (every
composited frame of the click, ScreenCaptureKit for the app's own window, no grant), `debug.workspace_switch` (the
switch's kind: `cold`, `prewarmed`, `warm`), `debug.shortcut_hints` (an intentional Command hold) and
`debug.workspace_prewarm` (the warm-up's intents, views, attachments and budget). `debug.wakeups` gives the app's
footprint at rest, with warm-ups held and after the 30 s grace.

Workspaces are made in the background (never shown), each with a terminal that printed 80 lines, so a cold click
builds its view and attaches its terminal on the click. Trials alternate a cold click (pointer comes straight from
outside the sidebar and clicks) and a rested click (pointer rests on the row first). DIR gets report.json and each
click's frames (frames-<trial>-<mode>/). Prints VERIFY-PREWARM lines.
"""
from __future__ import annotations

import argparse
import json
import os
import socket
import subprocess
import sys
import time


def rpc(sock: str, method: str, params: dict | None = None, timeout: float = 30) -> dict:
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as stream:
        stream.settimeout(timeout)
        stream.connect(sock)
        stream.sendall((json.dumps({"id": 1, "method": method, "params": params or {}}) + "\n").encode())
        reply = b""
        while not reply.endswith(b"\n"):
            chunk = stream.recv(1 << 20)
            if not chunk:
                break
            reply += chunk
    message = json.loads(reply or b"{}")
    if "error" in message:
        return {"error": message["error"]}
    return message.get("result") if isinstance(message.get("result"), dict) else {"value": message.get("result")}


class App:
    def __init__(self, sock: str, cli: str, tmpdir: str | None = None):
        self.sock, self.cli, self.tmpdir = sock, cli, tmpdir  # tmpdir: the app's TMPDIR, where its daemon's socket is

    def rpc(self, method: str, params: dict | None = None, timeout: float = 30) -> dict:
        return rpc(self.sock, method, params, timeout)

    def action(self, action: str, **args) -> dict:
        return self.rpc("action.run", {"action": action, "args": args, "wait": True, "origin": "script",
                                       "idempotency_key": f"verify-{action}-{time.monotonic_ns()}"}, timeout=60)

    def prewarm(self) -> dict:
        windows = self.rpc("debug.workspace_prewarm").get("windows") or [{}]
        reply = self.rpc("debug.workspace_prewarm")
        return {**(windows[0] if windows else {}), "attached_ahead": reply.get("attached_ahead") or []}

    def footprint_mb(self) -> float | None:
        reply = self.rpc("debug.wakeups", {}, timeout=60)
        for row in reply.get("processes") or []:
            if row.get("kind") == "app":
                return row.get("footprint_mb")
        return None


def wait_for(predicate, seconds: float, step: float = 0.1):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        value = predicate()
        if value:
            return value
        time.sleep(step)  # sleep-ok: a bounded poll of the app's own state from a bench, never app code
    return None


def make_workspaces(app: App, names: list[str]) -> dict[str, str]:
    """Background workspaces (never shown), each renamed; name -> ws_ id."""
    made = {}
    for name in names:
        reply = app.action("workspace.newAtBottom")
        created = [c for c in reply.get("created") or [] if str(c).startswith("ws_")]
        if not created:
            print(f"VERIFY-PREWARM-SETUP newAtBottom failed: {reply}", flush=True)
            continue
        made[name] = created[0]
        app.action("renameWorkspace", workspace=created[0], name=name)
    return made


def daemon_socket(app: App) -> str | None:
    """The app's daemon socket (`cmux-app-<suffix>.sock`, the suffix of the app's own `cmux-debug-<suffix>.sock`)."""
    suffix = os.path.basename(app.sock)[len("cmux-debug-"):-len(".sock")]
    want = f"cmux-app-{suffix}.sock"
    for root in [app.tmpdir, "/tmp", "/private/tmp", "/private/var/folders"]:
        if not root or not os.path.isdir(root):
            continue
        found = subprocess.run(["/usr/bin/find", root, "-maxdepth", "6", "-name", want, "-type", "s"], capture_output=True, text=True, timeout=60).stdout.split()
        for path in sorted(found, key=lambda f: os.path.getmtime(f), reverse=True):  # a stale one from an earlier run answers nothing
            try:
                with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as probe:
                    probe.settimeout(2)
                    probe.connect(path)
                return path
            except OSError:
                continue
    return None


def fill_terminals(app: App, workspaces: dict[str, str]):
    """Each workspace's terminal prints 80 lines, so its replay is real content (a cold attach shows nothing first)."""
    daemon = daemon_socket(app)
    print(f"VERIFY-PREWARM-SETUP daemon socket {daemon}", flush=True)
    for name, ws in workspaces.items():
        text = f"export PS1='$ ' PROMPT='$ '; for i in $(seq 1 80); do echo \"{name} line $i the quick brown fox 0123456789\"; done\r"
        reply = subprocess.run([app.cli, "--app-socket", app.sock, *(["--socket", daemon] if daemon else []), "workspace", ws, "screen", "current", "pane", "current",
                                "tab", "current", "terminal", "current", "write", "--text", text],
                               capture_output=True, text=True, timeout=60,
                               env={**os.environ, **({"TMPDIR": app.tmpdir} if app.tmpdir else {})})
        if reply.returncode:
            print(f"VERIFY-PREWARM-SETUP write {name}: {reply.stderr.strip()[:200]}", flush=True)


def sidebar_rows(app: App) -> list[dict]:
    """The window's workspace rows, top to bottom: {"store": id, "x", "y"} (row center, window-local top-left points)."""
    windows = app.rpc("debug.sidebar_rows").get("windows") or [{}]
    rows = [r for r in (windows[0].get("rows") or []) if str(r.get("key", "")).startswith("workspace(") and r.get("in_list") and r.get("window_frame")]
    rows.sort(key=lambda r: float(r["window_frame"]["y"]))
    return [{"store": r["key"][len("workspace("):-1], "x": r["window_frame"]["x"] + r["window_frame"]["width"] / 2,
             "y": r["window_frame"]["y"] + r["window_frame"]["height"] / 2} for r in rows]


def click(app: App, row: dict, out: str, label: str) -> dict:
    app.rpc("debug.workspace_switch", {"action": "start"})
    strip = app.rpc("debug.new_tab", {"action": "frame_strip", "gesture": "mouse", "mouse": {"action": "click", "x": row["x"], "y": row["y"]},
                                      "duration_ms": 1500, "scale": 0.4, "above": True,
                                      "dir": os.path.join(out, f"frames-{label}")}, timeout=40)
    time.sleep(2)  # sleep-ok: a cold switch reports once its content shows, which can be after the strip ends
    switches = app.rpc("debug.workspace_switch", {"action": "stop"}).get("switches") or []
    last = switches[-1] if switches else {}
    keep = ("frame_count", "blank", "blank_pane_frames", "intermediate", "content_blank", "content_intermediate",
            "first_change_ms", "settled_ms", "error")
    return {"strip": {k: strip.get(k) for k in keep if k in strip}, "switch": last}


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--socket", required=True)
    parser.add_argument("--cli", required=True)
    parser.add_argument("--out", required=True)
    parser.add_argument("--trials", type=int, default=3)
    parser.add_argument("--rest-ms", type=float, default=600)
    # Each terminal prints 80 lines through the CLI (needs the app's daemon session reachable from this shell).
    parser.add_argument("--fill", action="store_true")
    parser.add_argument("--close-others", action="store_true")
    parser.add_argument("--tmpdir", help="the app's TMPDIR (its daemon's socket), for --fill")
    args = parser.parse_args()
    os.makedirs(args.out, exist_ok=True)
    app = App(args.socket, args.cli, args.tmpdir)
    report: dict = {"trials": []}

    if args.close_others:  # a fresh window: only the made workspaces' rows, all on screen
        print(f"VERIFY-PREWARM-SETUP closeAll {app.action('workspace.closeAll', confirm=True)}", flush=True)
        time.sleep(1)  # sleep-ok: the rows go
    home = app.rpc("debug.workspace_prewarm").get("windows", [{}])[0].get("shown")
    names = ["home"] + [f"cold{i}" for i in range(args.trials)] + [f"rest{i}" for i in range(args.trials)] + ["step0", "step1", "step2", "grace0"]
    workspaces = make_workspaces(app, names)
    if args.fill:
        fill_terminals(app, workspaces)
    time.sleep(3)  # sleep-ok: the shells start
    rows = sidebar_rows(app)  # the first row is home, then the made ones in the order made (newAtBottom)
    if len(rows) < len(names):
        print(f"VERIFY-PREWARM-SETUP only {len(rows)} rows for {len(names)} workspaces", flush=True)
        return 1
    by_name = dict(zip(names, rows[-len(names):]))
    home_row = by_name["home"]
    report["setup"] = {"home": home, "workspaces": workspaces, "rows": {n: r["store"] for n, r in by_name.items()}}
    report["footprint_rest_mb"] = app.footprint_mb()
    report["prewarm_rest"] = app.prewarm()
    print(f"VERIFY-PREWARM-SETUP workspaces={len(workspaces)} footprint_mb={report['footprint_rest_mb']}", flush=True)

    def go_home():
        app.rpc("debug.mouse", {"action": "click", "x": home_row["x"], "y": home_row["y"]})
        app.rpc("debug.mouse", {"action": "leave"})
        app.rpc("debug.pointer_hover", {})
        time.sleep(0.8)  # sleep-ok: the show settles and any rest's dwell passes before the next trial

    for index in range(args.trials):
        for mode in ("cold", "rest"):
            name = f"{mode}{index}"
            go_home()
            entry: dict = {"trial": index, "mode": mode, "workspace": name}
            if mode == "rest":
                entry["hover"] = app.rpc("debug.pointer_hover", {"row": by_name[name]["store"]})
                time.sleep(args.rest_ms / 1000)  # sleep-ok: the rest under test (dwell 100 ms, then the mount step)
                entry["prewarm_after_rest"] = app.prewarm()
            entry.update(click(app, by_name[name], args.out, f"{index}-{mode}"))
            report["trials"].append(entry)
            s, w = entry["strip"], entry["switch"]
            print(f"VERIFY-PREWARM-CLICK trial={index} mode={mode} kind={w.get('kind')} blank={s.get('blank')} "
                  f"content_blank={s.get('content_blank')} settled_ms={s.get('settled_ms')} first_change_ms={s.get('first_change_ms')}",
                  flush=True)

    # A keyboard-style step: show step1, rest; its neighbors (step0, step2) attach ahead.
    go_home()
    before = app.prewarm().get("counts", {}).get("step", 0)
    app.rpc("debug.mouse", {"action": "click", "x": by_name["step1"]["x"], "y": by_name["step1"]["y"]})
    app.rpc("debug.mouse", {"action": "leave"})
    app.rpc("debug.pointer_hover", {})
    time.sleep(0.6)  # sleep-ok: the shown workspace's rest (dwell 100 ms)
    after = app.prewarm()
    report["step"] = {"before": before, "after": after}
    print(f"VERIFY-PREWARM-STEP step_count {before} -> {after.get('counts', {}).get('step', 0)} attached_ahead={len(after['attached_ahead'])}", flush=True)

    # An intentional Command hold: the digit chips' targets attach ahead, once per hold.
    held = app.rpc("debug.shortcut_hints", {"modifier": "cmd"}, timeout=10)
    time.sleep(0.4)  # sleep-ok: the chips show
    report["hold"] = {"reply": held, "prewarm": app.prewarm()}
    app.rpc("debug.shortcut_hints", {"modifier": "release"}, timeout=10)
    print(f"VERIFY-PREWARM-HOLD counts={report['hold']['prewarm'].get('counts')}", flush=True)

    # Rest on one more row and walk away: within the grace the view and attachments go, the footprint comes back.
    go_home()
    app.rpc("debug.pointer_hover", {"row": by_name["grace0"]["store"]})
    time.sleep(args.rest_ms / 1000)  # sleep-ok: the rest
    app.rpc("debug.pointer_hover", {})
    report["grace_held"] = {"prewarm": app.prewarm(), "footprint_mb": app.footprint_mb()}
    time.sleep(33)  # sleep-ok: WorkspacePrewarmBudget.grace (30 s) and slack
    report["grace_after"] = {"prewarm": app.prewarm(), "footprint_mb": app.footprint_mb()}
    print(f"VERIFY-PREWARM-GRACE held_views={report['grace_held']['prewarm'].get('views')} "
          f"after_views={report['grace_after']['prewarm'].get('views')} held_attached={len(report['grace_held']['prewarm']['attached_ahead'])} "
          f"after_attached={len(report['grace_after']['prewarm']['attached_ahead'])} footprint_mb {report['grace_held']['footprint_mb']} -> "
          f"{report['grace_after']['footprint_mb']}", flush=True)

    with open(os.path.join(args.out, "report.json"), "w") as handle:
        json.dump(report, handle, indent=1)
    print("VERIFY-PREWARM-DONE", flush=True)


if __name__ == "__main__":
    sys.exit(main())
