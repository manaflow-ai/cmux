#!/usr/bin/env python3
"""Live check: Shift-click on a link opens it in the split on the right (Lawrence 2026-12-06).

  scripts/cmux-next/shift-click-split-live.py --tag <tag> [--out DIR] [--app PATH]

Launches the tagged app (no activation, automation socket, empty config) as a recording build
(`CMUX_NEXT_TEST_RECORD_EXTERNAL_OPENS=1`). A terminal prints two web links and a plain line;
`debug.terminal.links {click, keys: ["shift"]}` presses and releases through the terminal view's
own mouse handlers. Checks:

  1. Shift-click on a link opens it in a new split right of the terminal (one pane becomes two,
     the right one shows the page), recorded as `browser-split:`;
  2. a second Shift-click reuses that split: a tab there, never a third pane;
  3. Shift-click off any link (an empty row) opens nothing (it stays a selection);
  4. Shift-click on a link in an agent chat goes the same way (`browser-split:`);
  5. Open Link in Split Right (`browser.link.openInSplit`, the menu row, palette and CLI) from the
     terminal lands in the same right pane.

GUI host only (cmux-lawrence-2). The app quits and the tag's daemons stop at the end.
Exits 1 when a check fails.
"""
import argparse, glob, json, os, plistlib, socket, subprocess, sys, tempfile, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from tag_teardown import TagTeardown  # noqa: E402
from safe_log import safe_print  # noqa: E402
from state_wait import wait_until  # noqa: E402
import build_names  # noqa: E402

parser = argparse.ArgumentParser()
parser.add_argument("--tag", required=True)
parser.add_argument("--out", default=os.environ.get("NX_ARTIFACTS") or tempfile.mkdtemp(prefix="shift-click-split-"))
parser.add_argument("--app", help="tagged .app (default: found in DerivedData)")
opts = parser.parse_args()
os.makedirs(opts.out, exist_ok=True)
SOCKETS = []  # the app's control socket paths (build_names), set once APP is known
failures = []
LINK_A, LINK_B, LINK_C, LINK_D = (f"https://example.com/shift-{name}" for name in "abcd")


def check(ok, what):
    print(("ok   " if ok else "FAIL ") + what, flush=True)
    if not ok:
        failures.append(what)
    return ok


def rpc(method, params=None, timeout=30):
    path = next((p for p in SOCKETS if os.path.exists(p)), SOCKETS[0] if SOCKETS else "")
    try:
        conn = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        conn.settimeout(timeout)
        conn.connect(path)
        conn.sendall((json.dumps({"id": 1, "method": method, "params": params or {}}) + "\n").encode())
        buf = b""
        while not buf.endswith(b"\n"):
            chunk = conn.recv(1 << 20)
            if not chunk:
                break
            buf += chunk
        conn.close()
        reply = json.loads(buf)
    except (OSError, ValueError) as error:
        return {"error": str(error)}
    result = reply.get("result") if reply.get("ok") else {"error": reply.get("error")}
    return result if isinstance(result, dict) else {"value": result}


def quiet_wait(predicate, seconds):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:  # bounded wait for the app's own state
        value = predicate()
        if value:
            return value
        time.sleep(0.25)
    return None


TERMINAL = None
WORKSPACE = None


def panes():
    """The fixture workspace's panes, each `{"id", "tabs": [{"kind", "url", ...}]}` (`snapshot.get`)."""
    for listed in (rpc("snapshot.get").get("topology") or {}).get("workspaces") or []:
        if listed.get("id") == WORKSPACE:
            return [pane for screen in listed.get("screens") or [] for pane in screen.get("panes") or []]
    return []


def pane_of(tab):
    return next((pane for pane in panes() if any(t.get("id") == tab for t in pane.get("tabs") or [])), None)


def browser_urls(pane):
    return [t.get("url") or "" for t in (pane or {}).get("tabs") or [] if t.get("kind") == "browser"]


def others():
    terminal = pane_of(TERMINAL)
    return [pane for pane in panes() if pane is not terminal and pane.get("id") != (terminal or {}).get("id")]


def row_of(text):
    """The viewport row whose line is `text`, read now: a split narrows the terminal and the shell redraws its
    prompt, so the printed lines move down after the first Shift-click."""
    rows = terminal_text().split("\n")
    return next((i for i, line in enumerate(rows) if line.strip() == text), None)


def shift_click(text):
    """Shift-hover (the link filter answers), then a Shift-click on column 4 of the row that shows `text`
    (an int: that viewport row)."""
    row = text if isinstance(text, int) else row_of(text)
    check(row is not None, f"the terminal shows {text!r}")
    rpc("debug.terminal.links", {"clear": True})
    for _ in range(2):
        rpc("debug.terminal.links", {"tab": TERMINAL, "hover": [4, row], "keys": ["shift"]})
        time.sleep(0.5)  # test harness: the filter's off-main answer and the pointer sent again
    reply = rpc("debug.terminal.links", {"tab": TERMINAL, "click": [4, row], "keys": ["shift"]})
    safe_print(f"shift-click row {row} ({text}): hovered={reply.get('hovered')!r}", flush=True)
    shift_click.hovered = reply.get("hovered")
    time.sleep(1.5)  # sleep-ok: observation window; the open runs after the click returns
    return rpc("debug.terminal.links").get("opened") or []


def snap(name):
    """The window as the app draws it (no screen recording needed), one frame of the before/after clip."""
    time.sleep(0.6)  # sleep-ok: the page's first paint before the frame
    rpc("debug.window_snapshot", {"path": os.path.join(opts.out, f"frame-{name}.png")})


def terminal_text():
    for window in rpc("debug.surfaces", {"text": True}).get("windows") or []:
        for pane in window.get("panes") or []:
            if pane.get("selected_tab") == TERMINAL:
                return pane.get("text") or (pane.get("surface") or {}).get("text") or ""
    return ""


APP = opts.app or next(iter(sorted(glob.glob(os.path.expanduser(
    f"~/Library/Developer/Xcode/DerivedData/*/Build/Products/Debug/cmux DEV {opts.tag}.app")))), None)
if not APP:
    sys.exit(f"no tagged app for {opts.tag}")
with open(os.path.join(APP, "Contents/Info.plist"), "rb") as f:
    INFO = plistlib.load(f)
BINARY = os.path.join(APP, "Contents/MacOS", INFO["CFBundleExecutable"])
SCRATCH = tempfile.mkdtemp(prefix=f"shift-click-split-{opts.tag}-")
CONFIG = os.path.join(SCRATCH, "cmux.json")
GHOSTTY = os.path.join(SCRATCH, "ghostty")
with open(GHOSTTY, "w") as f:
    f.write("link-previews = true\n")
with open(CONFIG, "w") as f:
    f.write("{}\n")
SOCKETS[:] = build_names.socket_paths(build_names.of_app(APP, os.environ["HOME"])["socket"], os.environ["HOME"])
teardown = TagTeardown(APP)
teardown.install()
for stale in SOCKETS:
    if os.path.lexists(stale):
        os.unlink(stale)
app = subprocess.Popen([BINARY], env={
    "HOME": os.environ["HOME"], "USER": os.environ.get("USER", ""), "TMPDIR": os.environ.get("TMPDIR", "/tmp"),
    "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "CMUX_NEXT_SOCKET_MODE": "automation", "CMUX_NEXT_NO_ACTIVATE": "1",
    "CMUX_NEXT_TEST_WINDOW_SCREEN": "last", "CMUX_NEXT_CONFIG_FILE": CONFIG, "CMUX_NEXT_GHOSTTY_CONFIG": GHOSTTY,
    "CMUX_NEXT_TEST_WINDOW_FRAME": "40,40,1400,800", "CMUX_NEXT_TEST_RECORD_EXTERNAL_OPENS": "1"},
    stdout=open(os.path.join(opts.out, "app.log"), "w"), stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL)
safe_print(f"app pid {app.pid}, out {opts.out}", flush=True)
try:
    check(bool(quiet_wait(lambda: any(os.path.exists(p) for p in SOCKETS) and "error" not in rpc("debug.focus"), 180)), "app socket")
    if not quiet_wait(lambda: rpc("debug.focus").get("windows"), 20):
        rpc("action.run", {"action": "newWindow", "origin": "script"})
    check(bool(quiet_wait(lambda: rpc("debug.focus").get("windows"), 60)), "a window")
    made = rpc("action.run", {"action": "workspace new", "args": {"cwd": SCRATCH, "focus": True}, "origin": "script"})
    WORKSPACE = (made.get("created") or [None])[0]

    def fixture_terminal():
        global TERMINAL
        for pane in panes():
            for tab in pane.get("tabs") or []:
                if tab.get("kind") in ("terminal", "pty") and "error" not in rpc("debug.terminal.links", {"open": "", "tab": tab["id"]}):
                    TERMINAL = tab["id"]
                    return TERMINAL
        return None

    if not quiet_wait(fixture_terminal, 10):
        for index in range(1, 10):
            rpc("action.run", {"action": "selectWorkspaceByNumber", "args": {"index": index}})
            if quiet_wait(fixture_terminal, 3):
                break
    check(bool(quiet_wait(fixture_terminal, 30)), "the new workspace's terminal")
    wait_until(lambda: terminal_text().strip(), "the shell's prompt", timeout=20, raise_on_timeout=False)
    rpc("action.run", {"action": "terminal.sendText", "target": {"kind": "tab", "id": TERMINAL}, "origin": "script",
                       "args": {"text": f"clear && printf '%s\\n%s\\n%s\\n' {LINK_A} {LINK_B} 'plain words here'\n"}})
    wait_until(lambda: (lambda rows: len(rows) > 2 and rows[0].startswith(LINK_A) and rows[1].startswith(LINK_B))(terminal_text().split("\n")),
               "the printed links", timeout=20, raise_on_timeout=False)
    check(len(panes()) == 1, f"the workspace starts with one pane ({len(panes())})")

    snap("0-start")
    # 1. Shift-click on a link: a new split on the right shows it.
    opened = shift_click(LINK_A)
    check(f"browser-split:{LINK_A}" in opened, f"Shift-click on a link asks for the split on the right ({opened})")
    right = quiet_wait(lambda: next((p for p in others() if any(LINK_A in u for u in browser_urls(p))), None), 15)
    check(bool(right), f"the link shows in a new pane beside the terminal ({json.dumps(panes())[:600]})")
    check(len(panes()) == 2, f"one split, two panes ({len(panes())})")
    snap("1-first-shift-click")

    # 2. A second Shift-click reuses that split: a tab there, no third pane.
    opened = shift_click(LINK_B)
    check(f"browser-split:{LINK_B}" in opened, f"the second Shift-click asks for the split on the right ({opened})")
    reused = quiet_wait(lambda: next((p for p in others() if any(LINK_B in u for u in browser_urls(p))), None), 15)
    check(bool(reused) and right and reused.get("id") == right.get("id"), "the second link is a tab in the same right pane")
    check(len(panes()) == 2, f"still two panes ({len(panes())})")
    snap("2-second-shift-click")

    # 3. Shift-click on plain text opens nothing.
    # An empty row well below the output: the shell's redraws after the split move the printed lines, and
    # the text this script reads lags the screen, so a text row could be a link by the time of the click.
    opened = shift_click(30)
    check(shift_click.hovered is None, f"no link under the pointer on the empty row ({shift_click.hovered!r})")
    check(opened == [], f"Shift-click off any link opens nothing ({opened})")
    check(len(panes()) == 2, f"plain text adds no pane ({len(panes())})")
    snap("3-plain-text")

    # 4. An agent chat's Shift-clicked link takes the same path.
    rpc("action.run", {"action": "palette.goToTab", "target": {"kind": "tab", "id": TERMINAL}, "origin": "script"})
    rpc("debug.terminal.links", {"clear": True})
    reply = rpc("debug.terminal.links", {"agentLink": LINK_C, "keys": ["shift"]})
    time.sleep(1.5)  # sleep-ok: observation window
    opened = rpc("debug.terminal.links").get("opened") or []
    check(reply.get("agentOpened") is True and f"browser-split:{LINK_C}" in opened, f"an agent chat's Shift-click asks for the split ({reply}, {opened})")
    check(bool(quiet_wait(lambda: any(LINK_C in u for p in others() for u in browser_urls(p)), 15)), "the chat's link shows on the right")

    # 5. The catalog action from the terminal (menu row, palette, CLI): the same right pane.
    ran = rpc("action.run", {"action": "browser.link.openInSplit", "target": {"kind": "tab", "id": TERMINAL}, "origin": "script", "args": {"url": LINK_D}})
    check("error" not in ran, f"Open Link in Split Right runs ({ran})")
    check(bool(quiet_wait(lambda: any(LINK_D in u for u in browser_urls(right and next((p for p in panes() if p.get("id") == right.get("id")), None))), 15)),
          f"Open Link in Split Right lands in the same right pane ({json.dumps(panes())[:600]})")
    check(len(panes()) == 2, f"still two panes after the action ({len(panes())})")
    shot = os.path.join(opts.out, "after.png")
    rpc("debug.window_snapshot", {"path": shot})
finally:
    rpc("action.run", {"action": "quitEndSessions"})
    try:
        app.wait(timeout=20)
    except subprocess.TimeoutExpired:
        app.kill()  # the exact PID this script started
        app.wait()
    teardown.end()

print(f"RESULT {'FAIL' if failures else 'PASS'} ({len(failures)} failed)", flush=True)
sys.exit(1 if failures else 0)
