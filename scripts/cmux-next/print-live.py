#!/usr/bin/env python3
"""Live check: File > Print… (cx-d0d.20) and a page's own window.print() (cx-d0d.64) in both engines.

  scripts/cmux-next/print-live.py --tag <tag> [--out DIR] [--app PATH] [--engines chromium,webkit]

Launches the tagged app (no activation, automation socket, empty config), serves a test
page and runs the Print… action (`browserPrint`, the File menu's and the palette's) on it:

  - Chromium: its print preview opens over the page (a Chromium dialog window attached to
    the page window), as the page's own window.print() does; closing the tab closes it;
  - WebKit: the system print panel opens as a sheet on the tab's window. Then the page's own
    window.print() opens it too, and its script goes on once Escape cancels the panel.

The checks dismiss each preview or panel and save snapshots to --out.
GUI host only (a capture mini). Exits 1 when a check fails.
"""
import argparse, functools, glob, http.server, json, os, plistlib, socket, subprocess, sys, tempfile, threading, time
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind, a macOS Local Network ask: tests/test_python_http_server_no_lookup.py

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from tag_teardown import TagTeardown  # noqa: E402
from safe_log import safe_print  # noqa: E402  (a line before a kill never skips the kill)
from state_wait import wait_stable  # noqa: E402
import in_tree_mode  # noqa: E402

parser = argparse.ArgumentParser()
parser.add_argument("--tag", required=True)
parser.add_argument("--out", default=os.environ.get("NX_ARTIFACTS") or tempfile.mkdtemp(prefix="print-live-"))
parser.add_argument("--app", help="tagged .app (default: found in DerivedData)")
parser.add_argument("--engines", default="chromium,webkit")
opts = parser.parse_args()
os.makedirs(opts.out, exist_ok=True)
SOCKET = f"/tmp/cmux-debug-{opts.tag}.sock"
PAGE = """<!doctype html><title>print test</title><h1>Print me</h1><p>cmux print test page.</p>
"""
failures = []
TAB = None


def check(ok, what):
    print(("ok   " if ok else "FAIL ") + what, flush=True)
    if not ok:
        failures.append(what)


def rpc(method, params=None, timeout=30):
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


def wait_for(predicate, what, seconds=20):
    value = quiet_wait(predicate, seconds)
    check(bool(value), what)
    return value


def windows():
    return rpc("debug.focus").get("windows") or []


def focused_pane(window):
    entry = next((w for w in windows() if w.get("id") == window), None)
    return ((entry or {}).get("model") or {}).get("pane")


def page(script):
    return rpc("browser.page.eval", {"script": script, **({"tab": TAB} if TAB else {})}).get("value")


def prompts(respond=None):
    reply = rpc("debug.browser.prompts", {**({"tab": TAB} if TAB else {}), **({"respond": respond} if respond else {})})
    if respond:
        print("respond", respond, reply, flush=True)
    return reply.get("prompts") or []


def run(engine, script, gesture=True):
    """Runs `script` in the page, with a user gesture unless `gesture` is False; whether it ran."""
    if engine == "chromium":
        reply = rpc("debug.cef.devtools", {"method": "Runtime.evaluate", "params": {"expression": script, "userGesture": gesture}})
        ok = "error" not in reply and "exceptionDetails" not in json.dumps(reply)
    else:
        ok = page(script) is not None
    if not ok:
        print("note: the script did not run:", script, flush=True)
    return ok


def window_list():
    reply = rpc("debug.window_list")
    if "error" in reply:
        check(False, f"debug.window_list answers ({reply})")
    return reply.get("windows") or []


def snapshot(window, name):
    rpc("debug.window_snapshot", {"window": window["id"], "path": os.path.join(opts.out, name + ".png")}, timeout=30)


def settled(window):
    """The window's entry once its frame stops moving (a sheet or preview slides in), for its snapshot."""
    def entry():
        return next((w for w in window_list() if w.get("id") == window["id"]), None)
    found = wait_stable(lambda: (entry() or {}).get("frame"), f"window {window['id']}'s frame", timeout=10,
                        interval=0.1, raise_on_timeout=False)
    return entry() or window if found is not None else window


def print_page(engine):
    reply = rpc("action.run", {"action": "browserPrint", "origin": "script", "focus": True})
    check(reply.get("ran") is True, f"{engine}: the Print… action runs ({reply})")


def chromium_preview():
    """Chromium's print preview: a visible Chromium dialog window over the page window."""
    windows = window_list()
    pages = {w["id"] for w in windows if w.get("kind") == "CefNSWindow"}
    return [w for w in windows if w.get("visible") and w.get("kind") == "NativeWidgetMacNSWindow" and w.get("parent") in pages]


def sheets(main):
    return [w for w in window_list() if w.get("visible") and w.get("kind") == "sheet" and w.get("parent") == main]


def open_print_page(engine, url):
    global TAB
    action = "openBrowser.chromium" if engine == "chromium" else "openBrowser.webkit"
    opened = rpc("action.run", {"action": action, "args": {"url": url}, "focus": True})
    TAB = next((tab for tab in (opened.get("created") or []) if tab.startswith("tab_")), None)
    if TAB is None:
        check(False, f"{engine}: could not open the print fixture ({opened})")
        return False
    ready = f"location.href === {json.dumps(url)} && document.readyState === 'complete' && document.title === 'print test'"
    if not wait_for(lambda: page(ready), f"{engine}: the print fixture loads in {TAB}", 60):
        return False
    # The page's window is listed: wait for the main window entry, then for the list to stop changing.
    quiet_wait(lambda: any(w.get("kind") == "main" for w in window_list()), 10)
    wait_stable(window_list, "the window list after the page load", timeout=10, interval=0.1, raise_on_timeout=False)
    return True


def run_engine(engine):
    global TAB
    print(f"== {engine}", flush=True)
    url = serve()
    if engine == "chromium":
        for trigger, image in (("Print…", "chromium-print-preview"), ("window.print()", "chromium-window-print-preview")):
            if not open_print_page(engine, url):
                return
            if chromium_preview():
                check(False, f"{engine}: a preview was already open before {trigger}")
                return
            if trigger == "Print…":
                selected = rpc("browser.page.select_tab", {"tab": TAB})
                check("error" not in selected, f"{engine}: the print fixture tab is selected ({selected})")
                print_page(engine)
            else:
                scheduled = page("setTimeout(() => window.print(), 0); true")
                check(scheduled is True, f"{engine}: the page schedules window.print()")
            shown = quiet_wait(chromium_preview, 10)
            check(bool(shown), f"{engine}: {trigger} opens Chromium's print preview over the page ({window_list()})")
            if shown:
                snapshot(settled(shown[0]), image)
            closed = rpc("action.run", {"action": "closeTab", "origin": "script", "target": f"tab:{TAB}", "wait": True})
            check(closed.get("ran") is True, f"{engine}: closed the tab that requested {trigger} ({closed})")
            if shown:
                wait_for(lambda: not chromium_preview(), f"{engine}: closing the tab dismisses the {trigger} preview", 10)
    else:
        if not open_print_page(engine, url):
            return
        main = next((w["id"] for w in window_list() if w.get("kind") == "main"), None)
        check(not sheets(main), f"{engine}: no sheet before Print…")
        print_page(engine)
        shown = quiet_wait(lambda: sheets(main), 10)
        check(bool(shown), f"{engine}: Print… opens the system print panel as a sheet on the window ({window_list()})")
        if shown:
            snapshot(settled(shown[0]), "webkit-print-panel")
            snapshot(next(w for w in window_list() if w["id"] == main), "webkit-window")
        rpc("debug.key", {"key": "escape"})
        check(bool(quiet_wait(lambda: not sheets(main), 10)), f"{engine}: Escape cancels the print panel")
        # window.print() blocks the page until the panel ends: called from a timer so the
        # eval answers, with the title set after it returns (the page cannot answer an
        # eval while blocked, so "printed" only after Escape shows it waited).
        page("setTimeout(() => { window.print(); document.title = 'printed'; }, 0); true")
        shown = quiet_wait(lambda: sheets(main), 10)
        check(bool(shown), f"{engine}: the page's window.print() opens the system print panel ({window_list()})")
        if shown:
            snapshot(settled(shown[0]), "webkit-window-print-panel")
            rpc("debug.key", {"key": "escape"})
            check(bool(quiet_wait(lambda: not sheets(main), 10)), f"{engine}: Escape cancels the page's print panel")
            check(bool(quiet_wait(lambda: page("document.title") == "printed", 10)),
                  f"{engine}: the page's script goes on after the panel ({page('document.title')!r})")
    TAB = None


def serve():
    root = tempfile.mkdtemp(prefix="print-page-")
    with open(os.path.join(root, "index.html"), "w") as f:
        f.write(PAGE)
    handler = functools.partial(http.server.SimpleHTTPRequestHandler, directory=root)
    handler.log_message = lambda *args: None
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return f"http://127.0.0.1:{server.server_address[1]}/index.html"


APP = opts.app or next(iter(sorted(glob.glob(os.path.expanduser(
    f"~/Library/Developer/Xcode/DerivedData/*/Build/Products/Debug/cmux DEV {opts.tag}.app")))), None)
if not APP:
    sys.exit(f"no tagged app for {opts.tag}")
with open(os.path.join(APP, "Contents/Info.plist"), "rb") as f:
    INFO = plistlib.load(f)
BINARY = os.path.join(APP, "Contents/MacOS", INFO["CFBundleExecutable"])
SCRATCH = tempfile.mkdtemp(prefix=f"print-live-{opts.tag}-")
CONFIG = os.path.join(SCRATCH, "cmux.json")
with open(CONFIG, "w") as f:
    f.write("{}\n")
teardown = TagTeardown(APP)
teardown.install()
if os.path.exists(SOCKET):
    os.unlink(SOCKET)
CHROMIUM = "chromium" in opts.engines.split(",")
LAUNCH_ENV = {
    "HOME": os.environ["HOME"], "USER": os.environ.get("USER", ""), "TMPDIR": os.environ.get("TMPDIR", "/tmp"),
    "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "CMUX_NEXT_SOCKET_MODE": "automation", "CMUX_NEXT_NO_ACTIVATE": "1",
    "CMUX_NEXT_TEST_WINDOW_SCREEN": "last", "CMUX_NEXT_CONFIG_FILE": CONFIG,
    "CMUX_NEXT_TEST_WINDOW_FRAME": "40,40,1200,800"}
# Chromium's print preview is found by its page window (chromium_preview), a child window that exists only with
# in-tree pages off, and they are on by default.
app = subprocess.Popen([BINARY], env=in_tree_mode.apply("off", LAUNCH_ENV) if CHROMIUM else LAUNCH_ENV,
    stdout=open(os.path.join(opts.out, "app.log"), "w"), stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL)
safe_print(f"app pid {app.pid}, out {opts.out}", flush=True)
try:
    wait_for(lambda: os.path.exists(SOCKET) and "error" not in rpc("debug.focus"), "app socket", 180)
    if not windows():
        rpc("action.run", {"action": "newWindow", "origin": "script"})
    window = (wait_for(lambda: windows(), "a window", 60) or [{}])[0].get("id")
    if not quiet_wait(lambda: focused_pane(window), 15):
        rpc("action.run", {"action": "newTab", "origin": "script", "focus": True})
    wait_for(lambda: focused_pane(window), "a focused pane", 60)
    if CHROMIUM:
        in_tree_problem = in_tree_mode.mismatch("off", in_tree_mode.read(rpc))
        check(in_tree_problem is None, in_tree_problem or "in-tree pages are off")
        if in_tree_problem:
            raise SystemExit(1)  # the finally quits the app; failures past this would only echo this one
    for engine in opts.engines.split(","):
        run_engine(engine)
finally:
    rpc("action.run", {"action": "quitEndSessions"})
    try:
        app.wait(timeout=20)
    except subprocess.TimeoutExpired:
        app.kill()  # the exact PID this script started
        app.wait()
    teardown.end()

print(f"{len(failures)} failure(s); artifacts in {opts.out}")
sys.exit(1 if failures else 0)
