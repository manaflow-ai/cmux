#!/usr/bin/env python3
"""Does a "New Tab" tab on the published NIGHTLY ever draw the bare agent chat view? (ask-acaf57cddd)

Leo: "for some reason the new tab page is sometimes opening as just [the empty chat view] idk some agent chat
view? some weird conflict situatoin". Downloads the newest signed NIGHTLY (crash-notice-nightly.py's fetch),
runs each sequence in its own fresh private launch through the same registry actions the shortcuts fire
(newTab = Cmd-T, closeTab = Cmd-W, nextSurface = Ctrl-Tab, selectSurfaceByNumber = Cmd-1, newWindow = Cmd-N),
and after every step keeps a window shot plus the selected tab of each pane (snapshot.get) in
.build/newtab-chat-view-nightly/. Ends with the unified-log lines about the New Tab page.

Sequences pa-pe are the person's path. An `action.run` over the socket is a script (ControlOrigin: a socket caller can
never name `user`), and a script's `newTab.default` gets a tab of the pane's kind, never the New Tab page
(TabLifecycle.newTabOfPaneKind), so a-e (run 566fb482: 16 terminals) never reach the page Leo saw. pa-pe send the keys
through cua-driver (Cmd-T, Cmd-W, Ctrl-Tab, Cmd-1, Cmd-N) and click the tab strip's "+" through the accessibility tree,
the way his keyboard and pointer do, so the app sees origin `user`. A release NIGHTLY registers no debug.* methods
(AppControl: DEBUG or CMUX_BENCH_HOOKS only), so `debug.new_tab` answers method_not_found there; the rows record that.
Run: cmux-ci run --class light --display --script scripts/measure/newtab-chat-view-nightly.sh
  --ref SHA --artifact .build/newtab-chat-view-nightly/report.tgz --timeout 3600
"""
from __future__ import annotations

import datetime as dt
import importlib.util
import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
OUT = ROOT / ".build/newtab-chat-view-nightly"

T = ("newTab",)
W = ("closeTab",)
NEXT = ("nextSurface",)
FIRST = ("selectSurfaceByNumber", {"index": 1})
N = ("newWindow",)
CHAT = ("palette.newAgentChat",)

SEQUENCES = {
    "a": [T, T, FIRST],
    "b": [T, T, T, T, T, NEXT, NEXT, NEXT, NEXT, NEXT, NEXT],
    "c": [T, W, T, T, FIRST],
    "d": [CHAT, T, T, ("selectSurfaceByNumber", {"index": 2})],
    "e": [N, T, FIRST],
}


def module(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    value = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(value)
    return value


crash = module("crash_notice_nightly", ROOT / "scripts/measure/crash-notice-nightly.py")
hv = module("hot_verify", ROOT / "scripts/cmux-next/hot-verify.py")
lkr = module("lkr", ROOT / "scripts/measure/look-keys-readback.py")

# The person's path: ("key", [keys]) is a real keystroke, ("plus",) a click on the focused strip's "+".
KT = ("key", ["cmd", "t"])
KW = ("key", ["cmd", "w"])
KNEXT = ("key", ["ctrl", "tab"])
K1 = ("key", ["cmd", "1"])
K2 = ("key", ["cmd", "2"])
KN = ("key", ["cmd", "n"])
PLUS = ("plus",)

SEQUENCES.update({
    "pa": [KT, KT, K1],
    "pb": [KT, KT, KT, KT, KT, KNEXT, KNEXT, KNEXT, KNEXT, KNEXT, KNEXT],
    "pc": [KT, KW, KT, KT, K1],
    "pd": [CHAT, KT, KT, K2],
    "pe": [KN, KT, K1],
    "pp": [PLUS, PLUS, K1, CHAT, PLUS],
})


def ax_elements(pid: int) -> list:
    """Every AX element of the app's windows with a token to click it by (a release build has no debug.page)."""
    found: list = []

    def visit(node, window_id):
        if isinstance(node, dict):
            if "role" in node and ("element_token" in node or "element_index" in node):
                found.append(dict(node, _window=window_id))
            for value in node.values():
                visit(value, window_id)
        elif isinstance(node, list):
            for value in node:
                visit(value, window_id)

    for window in lkr.windows_of(pid):
        state = lkr.cua("get_window_state", {"pid": pid, "window_id": window["window_id"],
                                             "include_screenshot": False, "max_depth": 80, "max_elements": 8000})
        visit(state, window["window_id"])
    return found


def label_of(element: dict) -> str:
    for key in ("label", "title", "help", "description", "value", "name", "identifier"):
        if str(element.get(key) or "").strip():
            return str(element[key]).strip()
    return ""


def person(pid: int, step: tuple) -> dict:
    """One keystroke or "+" click the way a person's keyboard or pointer sends it (origin user)."""
    window = lkr.pick_window(lkr.windows_of(pid)) or {}
    if step[0] == "key":
        return {"window": window.get("window_id"),
                "sent": lkr.cua("hotkey", {"pid": pid, "window_id": window.get("window_id"), "keys": step[1]})}
    buttons = [e for e in ax_elements(pid) if "button" in str(e.get("role", "")).lower()
               and "new tab" in label_of(e).lower() and e.get("_window") == window.get("window_id")]
    if not buttons:
        names = sorted({label_of(e)[:40] for e in ax_elements(pid) if "button" in str(e.get("role", "")).lower()})
        return {"window": window.get("window_id"), "error": "no New Tab button", "buttons": names[:60]}
    target = buttons[-1]
    token = {"element_token": target["element_token"]} if "element_token" in target else {"element_index": target["element_index"]}
    return {"window": window.get("window_id"), "button": label_of(target),
            "sent": lkr.cua("click", {"pid": pid, "window_id": target["_window"], **token})}


def bundle_debug_new_tab(launch) -> dict:
    """`debug.new_tab` through the NIGHTLY's own CLI (a release build answers method_not_found: DEBUG only)."""
    try:
        reply = subprocess.run([launch.cli, "rpc", "debug.new_tab", "{}"], env=launch.env,
                               capture_output=True, text=True, timeout=15)
        return {"exit": reply.returncode, "out": (reply.stdout + reply.stderr)[-600:]}
    except (OSError, subprocess.TimeoutExpired) as error:
        return {"error": str(error)[:200]}


def panes(sock: str) -> list[dict]:
    """Each visible window's panes: the selected tab's kind and title, and the tab titles."""
    topology = hv.rpc(sock, "snapshot.get", timeout=10).get("topology") or {}
    shown = {w.get("workspace") for w in topology.get("windows") or [] if isinstance(w, dict) and w.get("visible")}
    rows = []
    for workspace in topology.get("workspaces") or []:
        if not isinstance(workspace, dict) or (shown and workspace.get("id") not in shown):
            continue
        for screen in workspace.get("screens") or []:
            for pane in (screen or {}).get("panes") or []:
                tabs = [t for t in (pane or {}).get("tabs") or [] if isinstance(t, dict)]
                sel = next((t for t in tabs if t.get("id") == pane.get("selected_tab")), {})
                rows.append({"selected": {"kind": sel.get("kind"), "title": sel.get("title"), "id": sel.get("id"),
                                          "new_tab_page": sel.get("new_tab_page"),
                                          "extra": {k: v for k, v in sel.items() if k not in ("id", "title", "kind")
                                                    and isinstance(v, (str, bool, int)) and len(str(v)) < 80}},
                             "tabs": [f"{t.get('kind')}:{t.get('title')}" for t in tabs],
                             "tab_ids": [t.get("id") for t in tabs]})
    return rows


OPENS_NEW_TAB = ("key-cmd-t", "plus")


def verdict(before: list[dict], after: list[dict]) -> str:
    """After Cmd-T or a pane's "+": `pass` when a tab that was not there before is selected and the app
    flags it `new_tab_page`, `fail` when it flags it a chat (false), `none` when no new tab got selected,
    and `unknown` when the app sends no flag (a NIGHTLY older than the one listing `new_tab_page`)."""
    seen = {p["selected"].get("id") for p in before} | {t for p in before for t in p.get("tab_ids", [])}
    fresh = [p["selected"] for p in after if p["selected"].get("id") and p["selected"]["id"] not in seen]
    if not fresh:
        return "none"
    if any(s.get("new_tab_page") is None for s in fresh):
        return "unknown"
    return "pass" if all(s["new_tab_page"] for s in fresh) else "fail"


def shoot(pid: int, path: Path) -> str:
    try:
        return hv.Shooter()(pid, path)
    except Exception as error:  # noqa: BLE001
        subprocess.run(["screencapture", "-x", str(path)], capture_output=True, timeout=30)
        return f"display ({error})"[:200]


def run_sequence(name: str, steps: list, app: Path, env: dict) -> dict:
    work = Path(tempfile.mkdtemp(prefix=f"newtab-{name}-"))
    (work / "state").mkdir()
    (work / "cmux-next.json").write_text(json.dumps({"browser": {"defaultEngine": "webkit"}}) + "\n")
    rows, launch = [], None
    try:
        launch = crash.Launch(app, work, env)
        sock = launch.values["CMUX_NEXT_SOCKET_PATH"]
        time.sleep(6)
        shot = OUT / name / "00-launch.png"
        rows.append({"step": "launch", "shot": str(shot.relative_to(OUT)), "how": shoot(launch.pid, shot),
                     "panes": panes(sock)})
        for index, step in enumerate(steps, 1):
            action, args = step[0], (step[1] if len(step) > 1 else None)
            if action in ("key", "plus"):
                answer = person(launch.pid, step)
                action = "plus" if action == "plus" else "key-" + "-".join(args)
            else:
                params = {"action": action, "focus": True, **({"args": args} if args else {})}
                answer = hv.rpc(sock, "action.run", params)
            time.sleep(0.4 if name in ("b", "pb") and action in ("newTab", "key-cmd-t") else 2.0)
            shot = OUT / name / f"{index:02d}-{action}.png"
            row = {"step": action, "args": args, "answer": answer, "shot": str(shot.relative_to(OUT)),
                   "how": shoot(launch.pid, shot), "panes": panes(sock)}
            if action in OPENS_NEW_TAB:
                row["verdict"] = verdict(rows[-1]["panes"], row["panes"])
            rows.append(row)
        time.sleep(2)
        shot = OUT / name / "99-settled.png"
        rows.append({"step": "settled", "shot": str(shot.relative_to(OUT)), "how": shoot(launch.pid, shot),
                     "panes": panes(sock), "debug_new_tab": hv.rpc(sock, "debug.new_tab", {}, timeout=5),
                     "debug_new_tab_bundle_cli": bundle_debug_new_tab(launch)})
        return {"rows": rows, "since": launch.started.isoformat()}
    except Exception as error:  # noqa: BLE001
        return {"rows": rows, "error": f"{type(error).__name__}: {error}"[:300]}
    finally:
        if launch and launch.launcher.poll() is None:
            launch.end(signal.SIGTERM)
        shutil.rmtree(work, ignore_errors=True)  # this run alone made it


def log_lines(since: dt.datetime) -> list[str]:
    start = since.astimezone().strftime("%Y-%m-%d %H:%M:%S")
    reply = subprocess.run(["log", "show", "--style", "compact", "--start", start, "--predicate",
                            'subsystem CONTAINS "cmux"'], capture_output=True, text=True, timeout=300)
    keys = ("newtab", "new tab", "spare", "adopt", "idle", "recycle")
    return [line[:300] for line in reply.stdout.splitlines() if any(k in line.lower() for k in keys)][-400:]


def main() -> int:
    OUT.mkdir(parents=True, exist_ok=True)
    started = dt.datetime.now(dt.timezone.utc)
    result: dict = {"at": started.strftime("%Y-%m-%dT%H:%M:%SZ")}
    work = Path(tempfile.mkdtemp(prefix="newtab-app-"))
    try:
        app, selected = crash.fetch(work)
        result.update(build=selected["build"], version=selected.get("version"), commit=selected.get("commit"))
        print("NTCV app " + json.dumps(result), flush=True)
        env = module("app_launch_env", ROOT / "scripts/cmux-next/app_launch_env.py").launch_env(os.environ)
        env = {k: v for k, v in env.items()
               if not k.startswith(("CMUX_UITEST_", "CMUX_DOGFOOD_", "CMUX_GITHUB_TEST_", "CMUX_AUTH_"))}
        result["sequences"] = {}
        for name, steps in SEQUENCES.items():
            seq = run_sequence(name, steps, app, env)
            result["sequences"][name] = seq
            for row in seq["rows"]:
                print(f"NTCV {name} {row['step']} {row.get('verdict', '-')} {json.dumps(row.get('panes'))[:400]} "
                      f"answer={json.dumps(row.get('answer'))[:120]}", flush=True)
            if seq.get("error"):
                print(f"NTCV {name} error {seq['error']}", flush=True)
        verdicts = [row["verdict"] for seq in result["sequences"].values() for row in seq["rows"] if "verdict" in row]
        result["verdicts"] = {v: verdicts.count(v) for v in sorted(set(verdicts))}
        print("NTCV verdicts " + json.dumps(result["verdicts"]), flush=True)
        result["log"] = log_lines(started)
        (OUT / "log.txt").write_text("\n".join(result["log"]) + "\n")
    except Exception as error:  # noqa: BLE001
        result["error"] = f"{type(error).__name__}: {error}"[:300]
        print("NTCV error " + result["error"], flush=True)
    finally:
        shutil.rmtree(work, ignore_errors=True)
    (OUT / "result.json").write_text(json.dumps(result, indent=2) + "\n")
    return 0 if not result.get("error") else 2


if __name__ == "__main__":
    raise SystemExit(main())
