#!/usr/bin/env python3
"""Live check of the standard terminal keys on a tagged cmux-next build (cmux-lawrence-2 only).

Decision K1: Cmd-K clears the focused terminal's screen and scrollback, also inside a split, and
does nothing else when an agent chat has the keyboard. The script launches the tagged app itself
(no activation, scratch config, empty Ghostty config), fills a terminal with 400 numbered lines,
presses Cmd-K through `debug.key`, and reads the terminal before and after: the app's rendered
viewport (`debug.surfaces` text) and the daemon's screen and history (`cmux terminal ... read`,
`history read`). It also presses Cmd-=, Cmd-0, Cmd-Up and Cmd-Shift-G in the terminal and prints
which owner took each key (`debug.key` handled_by / action / trace), checks the keys the terminal
shortcut audit fixed (Cmd-Return, Cmd-Option-W, Cmd-Option-Shift-W, Cmd-C with and without a
selection, Cmd-[ / Cmd-] with no default; plans/cmux-next/terminal-shortcuts.md) and lists the owner of every other terminal key
of that table (OWNER lines).

On exit it quits the app with the debug.quit end-sessions fixture, stops the tag's cmux-tui session and kills any
process left from the tag's bundle by exact PID.

Usage: terminal-keys-e2e.py --tag <tag> --app PATH [--out DIR]
"""
import argparse, glob, json, os, re, signal, socket, subprocess, sys, tempfile, time
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from safe_log import safe_print  # noqa: E402  (a line before a kill never skips the kill)
from state_wait import wait_stable  # noqa: E402

parser = argparse.ArgumentParser()
parser.add_argument("--tag", required=True)
parser.add_argument("--app", required=True, help="the tagged .app bundle")
parser.add_argument("--out", default="/tmp")
opts = parser.parse_args()
TAG, APP = opts.tag, opts.app.rstrip("/")
SOCKET = f"/tmp/cmux-debug-{TAG}.sock"
CLI = os.path.join(APP, "Contents/Resources/bin/cmux")
# The bundle's executable (MacOS/ also holds the debug and preview dylibs).
BINARY = next((p for p in sorted(glob.glob(os.path.join(APP, "Contents/MacOS/*"))) if not p.endswith(".dylib")), None)
SCRATCH = tempfile.mkdtemp(prefix=f"keys-{TAG}-")
open(os.path.join(SCRATCH, "ghostty"), "w").close()
CONFIG = os.path.join(SCRATCH, "cmux.json")
open(CONFIG, "w").write("{}\n")
ENV = {"HOME": os.environ["HOME"], "PATH": "/usr/bin:/bin", "TMPDIR": os.environ.get("TMPDIR", "/tmp"),
       "CMUX_SOCKET_PATH": SOCKET, "CMUX_QUIET": "1"}
ROWS = []


SESSION = []


def find_session():
    """The tag's daemon session socket (the CLI's default is the release app's)."""
    SESSION[:] = ["--session", f"cmux-app-{TAG}"]


def run(*args, timeout=30):
    """The bundled CLI against the tagged app (as scripts/cmux-debug-cli.sh sets it up)."""
    env = {**ENV, "CMUX_TAG": TAG, "CMUX_BUNDLE_ID": f"com.cmuxterm.app.debug.{TAG}", "CMUX_BUNDLED_CLI_PATH": CLI}
    return subprocess.run([CLI, *args], capture_output=True, text=True, timeout=timeout, env=env)


def terminal_ids():
    return set(re.findall(r"term_[0-9a-f]+", run("terminal", "list").stdout))


def rpc(method, params=None, timeout=30):
    """One request on the app's control socket (line JSON)."""
    try:
        conn = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        conn.settimeout(timeout)
        conn.connect(SOCKET)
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


def wait(check, seconds, step=0.5):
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


def panes():
    return [p for w in (rpc("debug.surfaces", {"text": True}).get("windows") or []) for p in w.get("panes", [])]


def focused_pane():
    return next((p for p in panes() if p.get("focused")), None)


def viewport(pane_key):
    for p in panes():
        if p.get("pane") == pane_key:
            surface = p.get("surface") or {}
            return surface.get("text") or p.get("text") or ""
    return ""


def daemon_text(ref):
    screen = run("terminal", ref, "read").stdout
    history = run("terminal", ref, "history", "read", "--limit", "2000").stdout
    return screen, history


def numbers(text):
    return {int(n) for n in re.findall(r"(?m)^\s*(\d{1,3})\s*$", text)}


def shell_prompts():
    """Every terminal pane shows its shell prompt (some text)."""
    if not wait(lambda: all(viewport(p["pane"]).strip() for p in panes() if p.get("kind") == "terminal"), 20, step=0.1):
        print("a terminal shows no shell prompt", flush=True)


def key(name, modifiers):
    return rpc("debug.key", {"key": name, "modifiers": modifiers})


def row(check, expected, observed, ok):
    ROWS.append((check, expected, observed, ok))
    print(f"{'PASS' if ok else 'FAIL'} | {check} | {expected} | {observed}", flush=True)


def fill(pane_key, ref):
    print("write:", run("terminal", ref, "write", "--text", "clear; seq 1 400\n").stderr[-200:], flush=True)
    return wait(lambda: "400" in viewport(pane_key), 15)


def clear_check(label, ref):
    pane = focused_pane()
    if not pane or pane.get("kind") != "terminal":
        row(label, "a focused terminal", f"focused={pane and pane.get('kind')}", False)
        return
    key_ = pane["pane"]
    filled = fill(key_, ref)
    screen_before, history_before = daemon_text(ref) if ref else ("", "")
    before = numbers(viewport(key_))
    reply = key("k", ["cmd"])
    # The clear renders and reaches the daemon: no numbered lines left in the viewport or the daemon's text.
    wait(lambda: not numbers(viewport(key_)) and not (ref and any(numbers(text) for text in daemon_text(ref))), 10, step=0.1)
    after_view = numbers(viewport(key_))
    screen_after, history_after = daemon_text(ref) if ref else ("", "")
    print(f"--- {label}: debug.key {json.dumps(reply)[:400]}", flush=True)
    print(f"daemon screen after: {screen_after[-300:]!r}", flush=True)
    print(f"daemon history after: {history_after[-300:]!r}", flush=True)
    row(f"{label}: Cmd-K owner", "action terminal.clear", f"handled_by={reply.get('handled_by')} action={reply.get('action')}",
        reply.get("action") == "terminal.clear")
    row(f"{label}: viewport cleared", "no numbered lines", f"filled={bool(filled)} before={len(before)} after={len(after_view)}",
        bool(filled) and len(before) > 10 and not after_view)
    row(f"{label}: daemon screen cleared", "no numbered lines",
        f"before={len(numbers(screen_before))} after={len(numbers(screen_after))}", not numbers(screen_after))
    row(f"{label}: daemon history cleared", "no numbered lines",
        f"before={len(numbers(history_before))} after={len(numbers(history_after))} ref={ref}", not numbers(history_after))
    rpc("debug.window_snapshot", {"path": os.path.join(opts.out, f"keys-{label.replace(' ', '-')}.png")})


def owner(reply):
    return f"handled_by={reply.get('handled_by')} action={reply.get('action')} trace={str(reply.get('trace'))[-200:]}"


def resolve(keys):
    """keybinding.resolve in the key window (a focused terminal here): outcome and candidates."""
    reply = rpc("keybinding.resolve", {"keys": keys}) or {}
    return reply, json.dumps(reply)[:500]


def shortcut_checks():
    """The terminal shortcut audit (plans/cmux-next/terminal-shortcuts.md, bd cx-442): the keys
    this audit fixed, then an owner listing for the terminal keys the table names."""
    pane = focused_pane() or {}
    if pane.get("kind") != "terminal":
        row("shortcut audit", "a focused terminal", f"focused={pane.get('kind')}", False)
        return
    windows = len((rpc("debug.windows") or {}).get("windows") or [])
    tabs = len(panes())
    # Cmd-Return: the checklist default yields to the terminal and Ghostty's toggle_fullscreen is
    # unbound, so the key reaches the program (as in the shipping cmux).
    report, text = resolve("cmd+enter")
    row("terminal Cmd-Return binding", "outcome none", text, report.get("outcome") == "none")
    reply = key("return", ["cmd"])
    row("terminal Cmd-Return", "the program gets it (no action, no Ghostty binding)", owner(reply),
        not reply.get("action") and "Ghostty binding no" in str(reply.get("trace")))
    # Cmd-Option-W and Cmd-Option-Shift-W: no Ghostty close_tab / close_all_windows.
    for name, mods, label in [("w", ["cmd", "option"], "Cmd-Option-W"), ("w", ["cmd", "option", "shift"], "Cmd-Option-Shift-W")]:
        reply = key(name, mods)
        row(f"terminal {label}", "the program gets it (no action, no Ghostty binding)", owner(reply),
            not reply.get("action") and "Ghostty binding no" in str(reply.get("trace")))
    time.sleep(1)  # sleep-ok: an observation window for something that must not happen (a close would land now)
    row("nothing closed", f"{windows} windows, {tabs} panes",
        f"{len((rpc('debug.windows') or {}).get('windows') or [])} windows, {len(panes())} panes",
        len((rpc("debug.windows") or {}).get("windows") or []) == windows and len(panes()) == tabs)
    # Cmd-C with nothing selected reaches the program through Ghostty's performable copy keybind;
    # with a selection it is Copy.
    # Cmd-K above left this terminal with nothing selected.
    reply = key("c", ["cmd"])
    row("terminal Cmd-C, nothing selected", "terminalCopy runs and passes Cmd-C to the program (no refusal)", owner(reply),
        reply.get("action") == "terminalCopy" and not reply.get("refused_action"))
    reply = key("a", ["cmd"])
    print("Cmd-A:", owner(reply), flush=True)
    reply = key("c", ["cmd"])
    row("terminal Cmd-C after Cmd-A", "action terminalCopy", owner(reply), reply.get("action") == "terminalCopy")
    # Cmd-[ / Cmd-]: no default in a terminal (Lawrence 2026-12-06). Not Go Back / Go Forward since
    # 2026-12-02 (Opt-Cmd-, / . are), and cmux unbinds Ghostty's super+[ / super+] goto_split defaults.
    for name, label in [("[", "Cmd-["), ("]", "Cmd-]")]:
        report, text = resolve("cmd+" + name)
        print(f"resolve {label}: {text}", flush=True)
        before = (focused_pane() or {}).get("pane")
        reply = key(name, ["cmd"])
        taken = {reply.get("action"), reply.get("refused_action")} - {None}
        # Ghostty's goto_split runs inside the terminal surface and sets no action: the focused pane
        # is what shows it. A move would show within the bound; none must come.
        moved = wait(lambda: (focused_pane() or {}).get("pane") != before, 1, step=0.1)
        row(f"terminal {label}", "no default action and no pane focus move", f"{owner(reply)}, moved={moved}",
            not taken and not moved)
    # Owner listing (no assertion): what takes each terminal key today, for the audit table.
    for name, mods, label in [
        ("a", ["cmd"], "Cmd-A"), ("k", ["cmd", "shift"], "Cmd-Shift-K"),
        ("-", ["cmd"], "Cmd-Minus"), ("up", ["cmd", "shift"], "Cmd-Shift-Up"), ("down", ["cmd"], "Cmd-Down"),
        ("home", ["cmd"], "Cmd-Home"), ("end", ["cmd"], "Cmd-End"), ("pageup", ["cmd"], "Cmd-PageUp"),
        ("pagedown", ["cmd"], "Cmd-PageDown"), ("left", ["cmd"], "Cmd-Left"), ("right", ["cmd"], "Cmd-Right"),
        ("delete", ["cmd"], "Cmd-Backspace"), ("right", ["option"], "Option-Right"), ("left", ["shift"], "Shift-Left"),
        ("/", ["control"], "Ctrl-/"), ("return", ["control"], "Ctrl-Return"),
        ("e", ["cmd"], "Cmd-E"), ("g", ["cmd"], "Cmd-G"),
        ("g", ["cmd", "option"], "Cmd-Option-G"), ("f", ["cmd"], "Cmd-F"), ("escape", [], "Escape"),
        # Last: Ctrl-Tab moves to the next tab and Cmd-Z may reopen a closed item.
        ("tab", ["control"], "Ctrl-Tab"), ("z", ["cmd"], "Cmd-Z"),
    ]:
        print(f"OWNER | terminal {label} | {owner(key(name, mods))}", flush=True)
    rpc("debug.window_snapshot", {"path": os.path.join(opts.out, "keys-shortcuts.png")})


app = None


def cleanup():
    safe_print("cleanup", flush=True)
    if os.environ.get("KEYS_E2E_KEEP"):
        return
    # Scripts may not confirm quitEndSessions (user-only since cx-zk9t): try the DEBUG fixture first
    # (lane rule); a build without it answers quitting != "end-sessions" and the action runs.
    reply = rpc("debug.quit", {"fixture_quit": "end-sessions"}, timeout=10)
    if not (isinstance(reply, dict) and reply.get("quitting") == "end-sessions"):
        rpc("action.run", {"action": "quitEndSessions"}, timeout=10)
    if app:
        try:
            app.wait(timeout=20)
        except subprocess.TimeoutExpired:
            os.kill(app.pid, signal.SIGKILL)
    subprocess.run([CLI, "server", "stop", "--session", f"cmux-app-{TAG}", "--end-terminals"],
                   env={k: v for k, v in os.environ.items() if not k.startswith("CMUX_")}, capture_output=True, timeout=30)
    for _ in range(2):
        ps = subprocess.run(["ps", "-axo", "pid=,ppid=,command="], capture_output=True, text=True).stdout
        for line in ps.splitlines():
            parts = line.split(None, 2)
            if len(parts) == 3 and parts[2].startswith(APP + "/") and int(parts[0]) != os.getpid():
                safe_print("leftover", line[:160], flush=True)
                try:
                    os.kill(int(parts[0]), signal.SIGTERM)
                except OSError:
                    pass
        time.sleep(3)  # test harness: let them exit
    if os.path.exists(SOCKET):
        os.remove(SOCKET)


def main():
    global app
    if os.path.exists(SOCKET):
        ps = subprocess.run(["ps", "-axo", "command="], capture_output=True, text=True).stdout
        if any(line.startswith(APP + "/Contents/MacOS/") for line in ps.splitlines()):
            sys.exit(f"{SOCKET} exists and a {TAG} app runs; pick a fresh tag")
        os.remove(SOCKET)  # a stale socket of an earlier run of this script
    env = {"HOME": os.environ["HOME"], "USER": os.environ.get("USER", ""), "TMPDIR": os.environ.get("TMPDIR", "/tmp"),
           "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "CMUX_NEXT_NO_ACTIVATE": "1", "CMUX_NEXT_SOCKET_MODE": "automation",
           "CMUX_NEXT_TEST_WINDOW_SCREEN": "last", "CMUX_NEXT_CONFIG_FILE": CONFIG,
           "CMUX_NEXT_GHOSTTY_CONFIG": os.path.join(SCRATCH, "ghostty"), "CMUX_NEXT_TEST_WINDOW_FRAME": "40,40,1200,900"}
    log = open(os.path.join(opts.out, f"app-{TAG}.log"), "a")
    app = subprocess.Popen([BINARY], env=env, stdout=log, stderr=log, stdin=subprocess.DEVNULL)
    print(f"launched pid {app.pid}", flush=True)
    if not wait(lambda: os.path.exists(SOCKET) and (rpc("debug.windows") or {}).get("windows"), 120):
        print("debug.surfaces:", json.dumps(rpc("debug.surfaces"))[:800], flush=True)
        print("debug.windows:", json.dumps(rpc("debug.windows"))[:800], flush=True)
        sys.exit("the tagged app did not come up")
    # Earlier runs of this script left their workspaces in the tag's state: close them.
    for old in set(re.findall(r"(ws_[0-9a-f]+)\s+keys-e2e", run("workspace", "list").stdout)):
        run("workspace", old, "close")
    made = run("workspace", "create", "--name", "keys-e2e")
    print("workspace create:", (made.stdout + made.stderr)[-400:], flush=True)
    workspace = re.search(r"value\.workspace_id\s+(\S+)", made.stdout)
    terminal = re.search(r"value\.terminal_id\s+(term_\S+)", made.stdout)
    tab = re.search(r"value\.tab_id\s+(tab_\S+)", made.stdout)
    if workspace:
        run("workspace", workspace.group(1), "focus")
    # The mux focus does not move the Mac window off Home: select the window's workspaces by
    # number until the new one (its tab) shows.
    for index in range(1, 10):
        rpc("action.run", {"action": "selectWorkspaceByNumber", "args": {"index": index}})
        if wait(lambda: any(p.get("selected_tab") == (tab and tab.group(1)) for p in panes()), 3):
            print("new workspace is number", index, flush=True)
            break
    if not wait(lambda: (focused_pane() or {}).get("kind") == "terminal", 30):
        print("panes:", json.dumps(panes())[:1500], flush=True)
    shell_prompts()
    clear_check("single terminal", terminal.group(1) if terminal else "")
    before = terminal_ids()
    print("splitRight:", rpc("action.run", {"action": "splitRight"}), flush=True)
    new = wait(lambda: terminal_ids() - before, 10)
    if not new:
        # The new split may open on the New Tab page (the default kind): open a terminal tab in it.
        print("newSurface in split:", rpc("action.run", {"action": "newSurface"}), flush=True)
        new = wait(lambda: terminal_ids() - before, 20)
    wait(lambda: (focused_pane() or {}).get("kind") == "terminal" and len(panes()) >= 2, 30)
    shell_prompts()
    # Automation never moves focus: the original terminal keeps it, now inside a split.
    clear_check("split terminal (left, focused)", terminal.group(1) if terminal else "")
    # The user's Cmd-Option-Right moves focus to the new split; Cmd-K clears that one.
    left = (focused_pane() or {}).get("pane")
    print("focus right:", key("right", ["cmd", "option"]).get("action"), flush=True)
    if not wait(lambda: (focused_pane() or {}).get("pane") not in (None, left), 10, step=0.1):
        print("focus did not move off the left split", flush=True)
    clear_check("split terminal (right)", sorted(new)[0] if new else "")
    for name, mods, label in [("=", ["cmd"], "Cmd-="), ("0", ["cmd"], "Cmd-0"), ("up", ["cmd"], "Cmd-Up"),
                              ("g", ["cmd", "shift"], "Cmd-Shift-G"), ("left", ["option"], "Option-Left")]:
        reply = key(name, mods)
        owner = f"handled_by={reply.get('handled_by')} action={reply.get('action')} trace={str(reply.get('trace'))[-160:]}"
        # Cmd-=/-/0 run terminal.*FontSize, which run Ghostty's own font size actions on this terminal.
        ok = not reply.get("action") or str(reply.get("action")).startswith("terminal.") and "FontSize" in str(reply.get("action"))
        row(f"terminal {label}", "the terminal (Ghostty, or terminal.*FontSize) gets it", owner, ok)
    shortcut_checks()
    print("newAgentChat:", rpc("action.run", {"action": "palette.newAgentChat"}), flush=True)
    # A new chat may open in a new workspace (L3): the loop below looks there when it is not focused here.
    wait(lambda: (focused_pane() or {}).get("kind") == "agent", 5, step=0.1)
    for index in range(1, 10):
        if (focused_pane() or {}).get("kind") == "agent":
            break
        rpc("action.run", {"action": "selectWorkspaceByNumber", "args": {"index": index}})
        wait(lambda: (focused_pane() or {}).get("kind") == "agent", 3)
    wait(lambda: (focused_pane() or {}).get("kind") not in (None, "terminal"), 30)
    # The agent page loads: the focused pane stops changing.
    wait_stable(lambda: json.dumps(focused_pane(), sort_keys=True), "the agent page", timeout=15, interval=0.25, reads=6,
                raise_on_timeout=False)
    pane = focused_pane() or {}
    reply = key("k", ["cmd"])
    row("agent composer Cmd-K", "no cmux action", f"focused={pane.get('kind')} handled_by={reply.get('handled_by')} action={reply.get('action')}",
        not reply.get("action") and pane.get("kind") != "terminal")
    rpc("debug.window_snapshot", {"path": os.path.join(opts.out, "keys-agent.png")})


try:
    main()
finally:
    cleanup()
    print("\nRESULT", "PASS" if ROWS and all(r[3] for r in ROWS) else "FAIL", f"({sum(r[3] for r in ROWS)}/{len(ROWS)})")
    sys.exit(0 if ROWS and all(r[3] for r in ROWS) else 1)
