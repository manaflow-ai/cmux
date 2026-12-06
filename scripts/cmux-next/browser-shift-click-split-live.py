#!/usr/bin/env python3
"""Live check: Shift-click on a link in a browser page opens it in the split on the right (Lawrence 2026-12-06).

  scripts/cmux-next/browser-shift-click-split-live.py --tag <tag> [--out DIR] [--app PATH] [--engines webkit,chromium]

Launches the tagged app (no activation, automation socket, empty config: cmux's default `browser.links`) and
serves a local page with three links. For each engine it opens the page in a new workspace
(`openBrowser.<engine>`) and clicks through `browser.page.mouse` (trusted input: AppKit events for WebKit,
DevTools input for Chromium). Checks:

  1. Shift-click on a link opens it in a new split right of the page (one pane becomes two, the right one
     shows the link), never a new window or workspace;
  2. a second Shift-click reuses that split: a tab there, never a third pane;
  3. a plain click still loads the link in the page's own tab (no new tab, no new pane).

Before the change a Shift-click opened a new window (Chrome's default). Window snapshots
(`debug.window_snapshot`, no screen recording needed) are the before/after frames: frame-<engine>-0-start,
-1-first-shift-click, -2-second-shift-click. GUI host only (cmux-lawrence-2). The app quits and the tag's
daemons stop at the end. Exits 1 when a check fails.
"""
import argparse, glob, http.server, json, os, plistlib, socket, subprocess, sys, tempfile, threading, time
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind, a macOS Local Network ask: tests/test_python_http_server_no_lookup.py

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from tag_teardown import TagTeardown  # noqa: E402
from safe_log import safe_print  # noqa: E402
import build_names  # noqa: E402

parser = argparse.ArgumentParser()
parser.add_argument("--tag", required=True)
parser.add_argument("--out", default=os.environ.get("NX_ARTIFACTS") or tempfile.mkdtemp(prefix="browser-shift-click-"))
parser.add_argument("--app", help="tagged .app (default: found in DerivedData)")
parser.add_argument("--engines", default="webkit,chromium")
opts = parser.parse_args()
os.makedirs(opts.out, exist_ok=True)
SOCKETS = []  # the app's control socket paths (build_names), set once APP is known
failures = []

PAGE = """<!doctype html><title>Links</title>
<style>body{font:28px -apple-system;margin:60px} a{display:block;margin:28px 0}</style>
<h1>Shift-click a link</h1>
<a id="a" href="/page-a">Link A: Shift-click opens it on the right</a>
<a id="b" href="/page-b">Link B: Shift-click again, a tab there</a>
<a id="c" href="/page-c">Link C: a plain click loads it here</a>"""


class Page(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        name = self.path.strip("/") or "start"
        body = (PAGE if name == "start" else f"<!doctype html><title>{name}</title><h1 style='font:40px -apple-system;margin:60px'>{name}</h1>").encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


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


def workspaces():
    return (rpc("snapshot.get").get("topology") or {}).get("workspaces") or []


def panes(workspace):
    """`workspace`'s panes, each `{"id", "tabs": [{"id", "kind", "url", ...}]}` (`snapshot.get`)."""
    for listed in workspaces():
        if listed.get("id") == workspace:
            return [pane for screen in listed.get("screens") or [] for pane in screen.get("panes") or []]
    return []


def urls(pane):
    return [t.get("url") or "" for t in (pane or {}).get("tabs") or [] if t.get("kind") == "browser"]


def windows():
    return len(rpc("debug.focus").get("windows") or [])


def snap(name):
    """The window as the app draws it (no screen recording needed), one frame of the before/after."""
    time.sleep(0.8)  # sleep-ok: the page's first paint before the frame
    rpc("debug.window_snapshot", {"path": os.path.join(opts.out, f"frame-{name}.png")})


def link_point(tab, element):
    return rpc("browser.page.eval", {"tab": tab, "script": f"""
        (() => {{
            const link = document.getElementById('{element}');
            if (!link) return null;
            const {{left, top, width, height}} = link.getBoundingClientRect();
            const x = left + Math.min(width, 200) / 2, y = top + height / 2;
            return document.elementFromPoint(x, y) === link ? {{x, y}} : null;
        }})()"""}).get("value")


def click(tab, element, modifiers):
    point = quiet_wait(lambda: link_point(tab, element), 20)
    if not check(bool(point), f"link {element} is on the page ({point})"):
        return {}
    reply = rpc("browser.page.mouse", {"tab": tab, "kind": "click", "x": point["x"], "y": point["y"], "modifiers": modifiers})
    safe_print(f"click {element} {modifiers}: {reply}", flush=True)
    check(reply.get("native") is True, f"the click on {element} is native input ({reply})")
    return reply


def check_engine(engine, base):
    made = rpc("action.run", {"action": "workspace new", "args": {"cwd": SCRATCH, "focus": True}, "origin": "script"})
    workspace = (made.get("created") or [None])[0]
    if not check(bool(workspace), f"{engine}: a new workspace ({made})"):
        return
    opened = rpc("action.run", {"action": f"openBrowser.{engine}", "args": {"url": base}, "origin": "script"}, timeout=120)
    def page_tab():
        for pane in panes(workspace):
            for tab in pane.get("tabs") or []:
                if tab.get("kind") == "browser" and (tab.get("url") or "").startswith(base):
                    return pane, tab["id"]
        return None
    found = quiet_wait(page_tab, 90)
    if not check(bool(found), f"{engine}: the page opens ({opened})"):
        return
    home, tab = found
    loaded = quiet_wait(lambda: rpc("browser.page.eval", {"tab": tab, "script": "document.readyState === 'complete' && !!document.getElementById('c')"}).get("value"), 60)
    check(bool(loaded), f"{engine}: the page loads")
    # The page shows in its pane, as when the person clicks in it (the frames show the page, not the shell).
    rpc("action.run", {"action": "palette.goToTab", "target": {"kind": "tab", "id": tab}, "origin": "script"})
    quiet_wait(lambda: next((p for p in panes(workspace) if p.get("selected_tab") == tab), None), 10)
    start_panes, start_windows, start_workspaces = len(panes(workspace)), windows(), len(workspaces())
    others = lambda: [p for p in panes(workspace) if p.get("id") != home.get("id")]
    snap(f"{engine}-0-start")

    # 1. Shift-click: a new split on the right shows the link; no new window or workspace.
    click(tab, "a", ["shift"])
    right = quiet_wait(lambda: next((p for p in others() if any("/page-a" in u for u in urls(p))), None), 20)
    check(bool(right), f"{engine}: Shift-click opens the link in a new pane beside the page ({json.dumps(panes(workspace))[:500]})")
    check(len(panes(workspace)) == start_panes + 1, f"{engine}: one split ({start_panes} -> {len(panes(workspace))} panes)")
    check(windows() == start_windows, f"{engine}: no new window ({start_windows} -> {windows()})")
    check(len(workspaces()) == start_workspaces, f"{engine}: no new workspace ({start_workspaces} -> {len(workspaces())})")
    snap(f"{engine}-1-first-shift-click")

    # 2. A second Shift-click reuses that split: a tab there, no third pane.
    click(tab, "b", ["shift"])
    reused = quiet_wait(lambda: next((p for p in others() if any("/page-b" in u for u in urls(p))), None), 20)
    check(bool(reused) and bool(right) and reused.get("id") == right.get("id"), f"{engine}: the second link is a tab in the same right pane")
    check(len(panes(workspace)) == start_panes + 1, f"{engine}: still one split ({len(panes(workspace))} panes)")
    snap(f"{engine}-2-second-shift-click")

    # 3. A plain click still loads the link in the page's own tab.
    before = [p.get("tabs") for p in panes(workspace)]
    click(tab, "c", [])
    here = quiet_wait(lambda: next((t for p in panes(workspace) for t in p.get("tabs") or [] if t.get("id") == tab and "/page-c" in (t.get("url") or "")), None), 20)
    check(bool(here), f"{engine}: a plain click loads the link in its own tab")
    check(len([t for p in panes(workspace) for t in p.get("tabs") or []]) == len([t for tabs in before for t in tabs or []]),
          f"{engine}: a plain click opens no tab")


APP = opts.app or next(iter(sorted(glob.glob(os.path.expanduser(
    f"~/Library/Developer/Xcode/DerivedData/*/Build/Products/Debug/cmux DEV {opts.tag}.app")))), None)
if not APP:
    sys.exit(f"no tagged app for {opts.tag}")
with open(os.path.join(APP, "Contents/Info.plist"), "rb") as f:
    INFO = plistlib.load(f)
BINARY = os.path.join(APP, "Contents/MacOS", INFO["CFBundleExecutable"])
SCRATCH = tempfile.mkdtemp(prefix=f"browser-shift-click-{opts.tag}-")
CONFIG = os.path.join(SCRATCH, "cmux.json")
with open(CONFIG, "w") as f:
    f.write("{}\n")
SOCKETS[:] = build_names.socket_paths(build_names.of_app(APP, os.environ["HOME"])["socket"], os.environ["HOME"])
server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Page)
threading.Thread(target=server.serve_forever, daemon=True).start()
BASE = f"http://127.0.0.1:{server.server_address[1]}/"
teardown = TagTeardown(APP)
teardown.install()
for stale in SOCKETS:
    if os.path.lexists(stale):
        os.unlink(stale)
app = subprocess.Popen([BINARY], env={
    "HOME": os.environ["HOME"], "USER": os.environ.get("USER", ""), "TMPDIR": os.environ.get("TMPDIR", "/tmp"),
    "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "CMUX_NEXT_SOCKET_MODE": "automation", "CMUX_NEXT_NO_ACTIVATE": "1",
    "CMUX_NEXT_TEST_WINDOW_SCREEN": "last", "CMUX_NEXT_CONFIG_FILE": CONFIG,
    "CMUX_NEXT_TEST_WINDOW_FRAME": "40,40,1400,800"},
    stdout=open(os.path.join(opts.out, "app.log"), "w"), stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL)
safe_print(f"app pid {app.pid}, page {BASE}, out {opts.out}", flush=True)
try:
    check(bool(quiet_wait(lambda: any(os.path.exists(p) for p in SOCKETS) and "error" not in rpc("debug.focus"), 180)), "app socket")
    if not quiet_wait(lambda: rpc("debug.focus").get("windows"), 20):
        rpc("action.run", {"action": "newWindow", "origin": "script"})
    check(bool(quiet_wait(lambda: rpc("debug.focus").get("windows"), 60)), "a window")
    settings = rpc("settings.get", {"path": "browser.links.shiftClick"})
    safe_print(f"browser.links.shiftClick: {settings}", flush=True)
    for engine in [e.strip() for e in opts.engines.split(",") if e.strip()]:
        check_engine(engine, BASE)
    rpc("debug.window_snapshot", {"path": os.path.join(opts.out, "after.png")})
finally:
    rpc("action.run", {"action": "quitEndSessions"})
    try:
        app.wait(timeout=20)
    except subprocess.TimeoutExpired:
        app.kill()  # the exact PID this script started
        app.wait()
    teardown.end()
    server.shutdown()

print(f"RESULT {'FAIL' if failures else 'PASS'} ({len(failures)} failed)", flush=True)
sys.exit(1 if failures else 0)
