#!/usr/bin/env python3
"""Live check that every person's new tab and new workspace follows `tabs.newTabTemplate` at once, on a running tagged
cmux-next build (one gate: `AgentTabStore.opensFirstPage` and Cmd-T's Rust `tabs::new_tab_kind`, both reading
`AgentTabStore.terminalFirst`).

Reports on cmux next 2.0: with the Terminal template, Cmd-T opened a terminal but Cmd-N (and the sidebar's + and
double-click, which run the same create) and New Window still opened the New Tab page (agent chat). Checked here: Cmd-N,
Cmd-T and New Window with the Terminal template, Cmd-T in a workspace a script made (`newTab` run by the socket, as
`cmux workspace create` does), and Cmd-N back on the page once the template is unset. Each check presses keys as a person
does (`debug.key`), then asks whether the focused tab is a New Tab page or chat (`debug.new_tab`).

The script attaches to an app already running (a capture slot's `capture-host launch`, or a tagged build) through its
debug socket. It sets `tabs.newTabTemplate` with `settings.set` (no relaunch: the next press must follow it) and
restores it. It never launches or quits the app.

Usage: new-tab-template-e2e.py --socket /tmp/cmux-debug-<tag>[-capslot<N>].sock [--out DIR]
Exit status 0 when every check passes.
"""
import argparse, json, os, socket, sys, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from state_wait import wait_stable  # noqa: E402

parser = argparse.ArgumentParser()
parser.add_argument("--socket", required=True, help="the tagged app's debug socket")
parser.add_argument("--out", default="/tmp")
opts = parser.parse_args()
ROWS = []
PATH = "tabs.newTabTemplate"


def rpc(method, params=None, timeout=30):
    """One request on the app's control socket (line JSON)."""
    try:
        conn = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        conn.settimeout(timeout)
        conn.connect(opts.socket)
        conn.sendall((json.dumps({"id": 1, "method": method, "params": params or {}}) + "\n").encode())
        buf = b""
        while not buf.endswith(b"\n"):
            chunk = conn.recv(1 << 20)
            if not chunk:
                break
            buf += chunk
        conn.close()
        reply = json.loads(buf)
        return reply.get("result") if reply.get("ok") else {"error": reply.get("error")}
    except (OSError, ValueError) as error:
        return {"error": str(error)}


def key(name, *modifiers):
    return rpc("debug.key", {"key": name, "modifiers": list(modifiers)})


def wait(check, seconds, step=0.25):
    deadline = time.time() + seconds
    while time.time() < deadline:
        try:
            value = check()
        except Exception:  # the app may not answer yet
            value = None
        if value:
            return value
        time.sleep(step)  # test harness polling a live app
    return None


def windows():
    return (rpc("debug.windows") or {}).get("windows") or []


def strips():
    """The key window's visible strips."""
    shown = windows()
    first = shown[0].get("id") if shown else None
    return [s for s in (rpc("debug.tab_drag") or {}).get("strips") or [] if first is None or s.get("window") == first]


def tab_count():
    return sum(len(s.get("tabs") or []) for s in strips())


class Unreachable(Exception):
    pass


def agent_tab():
    """The focused tab's New Tab page or chat state; None when the focused tab is neither (a terminal or a browser).
    A socket failure raises, so it never reads as "not an agent tab"."""
    reply = rpc("debug.new_tab", {"action": "field"}) or {}
    error = str(reply.get("error") or "")
    if error and ("Errno" in error or "timed out" in error or "Connection" in error or "Expecting value" in error):
        raise Unreachable(error)
    return None if error else reply


def workspace_id():
    """The workspaces the windows show (`selected`), so a new workspace in any window changes it."""
    return tuple(sorted(str(w.get("selected")) for w in windows())) or None


def row(check, expected, observed, ok):
    ROWS.append(ok)
    print(f"{'PASS' if ok else 'FAIL'} | {check} | {expected} | {observed}", flush=True)


def settle(what):
    if wait_stable(lambda: (workspace_id(), tab_count(), agent_tab()), what, timeout=10, interval=0.25, reads=4,
                   raise_on_timeout=False) is None:
        print(f"still changing after 10 s: {what}", flush=True)


def set_template(value):
    reply = rpc("settings.unset", {"path": PATH}) if value is None else rpc("settings.set", {"path": PATH, "value": value})
    print(f"{PATH} = {value}:", reply, flush=True)


def new_workspace(label, *press):
    """A person's New Workspace by `press`; the new workspace's first tab is shown and settled."""
    before = workspace_id()
    print(f"{label}:", key(*press), flush=True)
    moved = wait(lambda: workspace_id() not in (None, before) and tab_count() >= 1, 20)
    settle(f"{label}'s first tab")
    return moved


def new_tab(label, *press):
    before = tab_count()
    print(f"{label}:", key(*press), flush=True)
    grew = wait(lambda: tab_count() > before, 15)
    settle(f"{label}'s tab")
    return grew


def snapshot(name):
    rpc("debug.window_snapshot", {"path": os.path.join(opts.out, name)})


def checks():
    # Terminal: every person's new tab and new workspace is a terminal, from the press after the change.
    set_template("terminal")
    moved = new_workspace("Cmd-N (Terminal)", "n", "command")
    shown = agent_tab()
    row("Cmd-N with the Terminal template opens a terminal workspace", "a new workspace; its tab is no New Tab page or chat",
        f"moved {bool(moved)}; agent tab {shown}", bool(moved) and shown is None)
    snapshot("new-tab-template-cmd-n-terminal.png")
    grew = new_tab("Cmd-T (Terminal)", "t", "command")
    shown = agent_tab()
    row("Cmd-T with the Terminal template opens a terminal", "one more tab; not a New Tab page or chat",
        f"grew {bool(grew)}; agent tab {shown}", bool(grew) and shown is None)
    before = len(windows())
    print("Cmd-Shift-N (Terminal):", key("n", "command", "shift"), flush=True)
    opened = wait(lambda: len(windows()) > before and tab_count() >= 1, 20)
    settle("the new window's first tab")
    shown = agent_tab()
    row("New Window with the Terminal template opens a terminal", "a new window; its tab is no New Tab page or chat",
        f"windows {before} -> {len(windows())}; agent tab {shown}", bool(opened) and shown is None)
    if opened:
        print("Cmd-Shift-W:", key("w", "command", "shift"), flush=True)
        wait(lambda: len(windows()) == before, 10)

    # A workspace a script made (as `cmux workspace create`): its first tab is a terminal; a person's Cmd-T there opens
    # what the strip's + opens. With the Terminal template that is a terminal.
    before = workspace_id()
    print("newTab by script:", rpc("action.run", {"action": "newTab", "args": {"name": "cli-made"}, "focus": True}), flush=True)
    wait(lambda: workspace_id() != before and tab_count() >= 1, 20)
    settle("the script's workspace")
    grew = new_tab("Cmd-T in a script's workspace (Terminal)", "t", "command")
    shown = agent_tab()
    row("Cmd-T in a script-made workspace with the Terminal template opens a terminal", "one more tab; not a New Tab page or chat",
        f"grew {bool(grew)}; agent tab {shown}", bool(grew) and shown is None)

    # Back to the default without a relaunch: the next Cmd-N shows the New Tab page again.
    set_template(None)
    moved = new_workspace("Cmd-N (default)", "n", "command")
    shown = wait(agent_tab, 10)
    row("Cmd-N with the default template opens the New Tab page", "a new workspace on the New Tab page",
        f"moved {bool(moved)}; agent tab {shown}", bool(moved) and shown is not None)
    snapshot("new-tab-template-cmd-n-default.png")


def main():
    if not wait(windows, 60):
        sys.exit("the app does not answer on " + opts.socket)
    got = rpc("settings.get", {"path": PATH}) or {}
    if "error" in got or "exists" not in got:
        sys.exit(f"cannot read {PATH}, so it could not be restored: {got}")
    previous = got.get("value") if got.get("exists") else None
    try:
        checks()
    except Unreachable as error:
        row("the app answers", "debug.new_tab replies", str(error), False)
    finally:
        set_template(previous)


main()
print("\nRESULT", "PASS" if ROWS and all(ROWS) else "FAIL", f"({sum(ROWS)}/{len(ROWS)})")
sys.exit(0 if ROWS and all(ROWS) else 1)
