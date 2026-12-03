#!/usr/bin/env python3
"""Live check: a Chromium tab the person comes back to keeps its page (no reload, no discard, its state kept).

Lawrence, 2026-12-01 (video, Gmail in cmux-next): "i think we unload websites way too fast". Cmd-click on a mail
opened Gmail's popout in a new tab; Cmd-W closed it, and the Gmail tab he came back to was blank for a moment.
Chrome keeps such a tab live; it discards a background tab only under real memory pressure.

  scripts/cmux-next/tab-keeps-page-live.py --tag TAG [--app PATH] [--out DIR] [--hidden-minutes N]

Launches the tagged app on a fresh state root (`CMUX_NEXT_STATE_ROOT`), serves a local page A
that remembers its document (`window.__boot`, a random id set once per load, `document.wasDiscarded`, a typed
field), and checks, each against A's document:

  1. popup:  a real click in A runs `window.open` (same site, with opener, as Gmail's popout); the new tab shows;
             Cmd-W closes it while its pagehide holds the shared renderer 900 ms; A shows again.
  2. switch: a tab of another site opens and shows; Cmd-Shift-[ goes back to A, twice.
  3. pressure: the same switch with the app's memory pressure at warning (`debug.hibernation.pressure`).
  4. trim: the critical pressure notice cmux's hidden-page trim sends (CEFHiddenPageTrim), while A is hidden.

`--hidden-minutes N` instead keeps A hidden N minutes (past Chromium's 10 min protection from its urgent discard),
then sends the trim's notice and checks A (measured 2026-12-01 on cmux-lawrence-2, N = 10.5: kept).

A changed `__boot` (or `wasDiscarded`) is a reload: the check fails and names how A came back. GUI host with
cua-driver only (cmux-lawrence-2, `nx-remote --needs input`): the click is real input, so `window.open` has the
person's activation. Exits 1 when a check fails. OUT/journal-popup.json has step 1's content lifecycle: Chromium's
tab removed, BEFORE_CLOSE, then A's show (2026-12-01: 0.5 ms from removed to BEFORE_CLOSE, 3 ms to A's show).
"""
import argparse, functools, glob, http.server, json, os, plistlib, socket, subprocess, sys, tempfile, threading, time
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind, a macOS Local Network ask: tests/test_python_http_server_no_lookup.py

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from tag_teardown import TagTeardown  # noqa: E402
from safe_log import safe_print  # noqa: E402  (a line in a cleanup path never skips the kill)

parser = argparse.ArgumentParser()
parser.add_argument("--tag", default=os.environ.get("NX_APP_TAG"))
parser.add_argument("--app", default=os.environ.get("NX_APP"), help="tagged .app (default: $NX_APP, else DerivedData)")
parser.add_argument("--out", default=os.environ.get("NX_ARTIFACTS") or tempfile.mkdtemp(prefix="tab-keeps-page-"))
parser.add_argument("--hidden-minutes", type=float, default=0,
                    help="instead: keep page A hidden this long, then send the hidden-page trim's notice and show A again")
opts = parser.parse_args()
if not opts.tag:
    sys.exit("--tag (or $NX_APP_TAG) is required: it names the app's debug socket")
os.makedirs(opts.out, exist_ok=True)
SOCKET = os.environ.get("NX_APP_SOCKET") or f"/tmp/cmux-debug-{opts.tag}.sock"
CUA = os.path.expanduser("~/.local/bin/cua-driver")
TRIM_LEVEL = "critical"  # CEFHiddenPageTrim.level: the notice cmux sends 10 s after a cmux page hides
failures = []

PAGE_A = """<!doctype html><title>page-a</title>
<style>body{font:20px -apple-system;margin:40px;background:#f4f1ea} button{font-size:22px;padding:18px 30px}</style>
<h1>Page A <span id=boot></span></h1>
<p><button id=open onclick="window.__opened = window.open('/b.html', '_blank'); return false">Open B (window.open)</button></p>
<p><input id=typed placeholder="typed text stays" style="font-size:20px;width:420px"></p>
<script>
window.__boot = Math.random().toString(36).slice(2);
document.getElementById('boot').textContent = window.__boot;
const loads = Number(sessionStorage.getItem('loads') || 0) + 1;
sessionStorage.setItem('loads', String(loads));
window.__loads = loads;
</script>"""
PAGE_B = """<!doctype html><title>page-b</title><body style="font:20px -apple-system;margin:40px;background:#dde8f5">
<h1>Page B (opened by A)</h1><p>opener: <span id=o></span></p>
<script>document.getElementById('o').textContent = window.opener ? 'yes' : 'no';
// Gmail's popout runs its own script in Gmail's renderer as it closes: the shared renderer is busy for a while, so A
// (same site, its opener, one process) can draw no new frame then. Chrome shows A at once anyway, from its saved frame.
addEventListener('pagehide', () => { const end = performance.now() + 900; while (performance.now() < end) {} });</script>"""
PAGE_C = """<!doctype html><title>page-c</title><body style="font:20px -apple-system;margin:40px;background:#e5f2e0"><h1>Page C</h1>"""
READ_A = "JSON.stringify({boot: window.__boot, loads: window.__loads, discarded: !!document.wasDiscarded, " \
         "nav: (performance.getEntriesByType('navigation')[0] || {}).type || '', typed: document.getElementById('typed').value})"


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
    return reply.get("result") if reply.get("ok") else {"error": reply.get("error")}


def until(predicate, seconds):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:  # bounded wait for the app's own state
        value = predicate()
        if value:
            return value
        time.sleep(0.2)
    return None


def cua(tool, params):
    try:
        out = subprocess.run([CUA, "call", tool, json.dumps(params)], capture_output=True, text=True, timeout=60).stdout
        return json.loads(out)
    except (OSError, subprocess.TimeoutExpired, ValueError) as error:
        return {"error": str(error)}


def js(expression, tab=None):
    params = {"script": expression}
    if tab:
        params["tab"] = tab
    reply = rpc("browser.page.eval", params) or {}
    return reply.get("value") if isinstance(reply, dict) else None


def title():
    return js("document.title")


def read_a(tab):
    raw = js(READ_A, tab)
    try:
        return json.loads(raw) if raw else None
    except ValueError:
        return None


def key(name, modifiers):
    reply = rpc("debug.key", {"key": name, "modifiers": modifiers})
    if isinstance(reply, dict) and reply.get("error"):
        print("debug.key", name, modifiers, json.dumps(reply)[:200], flush=True)


def tabs():
    reply = rpc("browser.page.tabs") or {}
    return reply.get("tabs") or [] if isinstance(reply, dict) else []


def page_origin():
    geo = js("JSON.stringify([window.screenX, window.screenY, window.outerHeight - window.innerHeight])")
    x, y, top = json.loads(geo) if geo else (0, 0, 0)
    return x, y + top


def real_click_element(element_id):
    rect = js(f"JSON.stringify(document.getElementById('{element_id}').getBoundingClientRect())")
    r = json.loads(rect) if rect else {"x": 0, "y": 0, "width": 0, "height": 0}
    ox, oy = page_origin()
    x, y = ox + r["x"] + r["width"] / 2, oy + r["y"] + r["height"] / 2
    cua("bring_to_front", {"pid": app.pid})
    reply = cua("click", {"x": round(x * SCALE), "y": round(y * SCALE), "scope": "desktop"})
    print(f"real click on #{element_id} at ({x:.0f}, {y:.0f}):", (reply.get("summary") or json.dumps(reply))[:120], flush=True)


def same_document(before, after, what):
    if not after:
        check(False, f"{what}: page A answers again")
        return
    how = "kept" if after["boot"] == before["boot"] else (
        "discarded by Chromium and reloaded" if after["discarded"] else f"reloaded ({after['nav'] or 'load'}, load #{after['loads']})")
    check(after["boot"] == before["boot"] and not after["discarded"], f"{what}: page A keeps its document ({how})")
    check(after.get("typed") == before.get("typed"), f"{what}: the typed text stays ({after.get('typed')!r})")


def serve():
    root = tempfile.mkdtemp(prefix="tab-keeps-pages-")
    for name, body in (("a.html", PAGE_A), ("b.html", PAGE_B), ("c.html", PAGE_C)):
        with open(os.path.join(root, name), "w") as f:
            f.write(body)

    class Handler(http.server.SimpleHTTPRequestHandler):
        def guess_type(self, path):
            return "text/html"

        def log_message(self, *args):
            pass

    servers = []
    for _ in range(2):  # A and B on one site; C on another port, another site's renderer
        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), functools.partial(Handler, directory=root))
        threading.Thread(target=server.serve_forever, daemon=True).start()
        servers.append(server.server_address[1])
    return f"http://127.0.0.1:{servers[0]}/a.html", f"http://localhost:{servers[1]}/c.html"


APP = opts.app or next(iter(sorted(glob.glob(os.path.expanduser(
    f"~/Library/Developer/Xcode/DerivedData/*/Build/Products/Debug/cmux DEV {opts.tag}.app")))), None)
if not APP:
    sys.exit(f"no tagged app for {opts.tag}")
if not os.path.exists(CUA):
    sys.exit(f"no {CUA}: run on a GUI host with cua-driver")
with open(os.path.join(APP, "Contents/Info.plist"), "rb") as f:
    INFO = plistlib.load(f)
BINARY = os.path.join(APP, "Contents/MacOS", INFO["CFBundleExecutable"])
SCRATCH = tempfile.mkdtemp(prefix="tab-keeps-page-")
CONFIG = os.path.join(SCRATCH, "cmux.json")
with open(CONFIG, "w") as f:
    f.write("{}\n")
SCALE = float(cua("get_screen_size", {}).get("scale_factor") or 2.0)
teardown = TagTeardown(APP)
teardown.install()
if os.path.exists(SOCKET):
    os.unlink(SOCKET)
app = subprocess.Popen([BINARY], env={
    "HOME": os.environ["HOME"], "USER": os.environ.get("USER", ""), "TMPDIR": os.environ.get("TMPDIR", "/tmp"),
    "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "CMUX_NEXT_SOCKET_MODE": "automation",
    "CMUX_NEXT_TEST_WINDOW_SCREEN": "main", "CMUX_NEXT_CONFIG_FILE": CONFIG,
    # A fresh state root: no tabs restored from an earlier run, no sign-in, no shared Chromium profile.
    "CMUX_NEXT_STATE_ROOT": os.path.join(SCRATCH, "state"),
    "CMUX_NEXT_TEST_WINDOW_FRAME": "60,60,1100,760"},
    stdout=open(os.path.join(opts.out, "app.log"), "w"), stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL)
print(f"app pid {app.pid}, scale {SCALE}, out {opts.out}", flush=True)

try:
    check(bool(until(lambda: os.path.exists(SOCKET) and "error" not in (rpc("debug.focus") or {"error": 1}), 180)), "app socket")

    def focused_pane():
        for window in (rpc("debug.surfaces") or {}).get("windows") or []:
            for pane in window.get("panes") or []:
                if pane.get("focused"):
                    return pane
        return None

    if not until(lambda: (rpc("debug.surfaces") or {}).get("windows"), 30):
        rpc("action.run", {"action": "newWindow", "origin": "script"})
    if not until(focused_pane, 15):
        rpc("action.run", {"action": "newTab", "origin": "script", "focus": True})
    check(bool(until(focused_pane, 60)), "a focused pane")
    url_a, url_c = serve()
    replies = []

    def open_a():  # a fresh window's pane reaches the daemon a moment after the app shows it ("unknown pane")
        replies.append(rpc("action.run", {"action": "openBrowser.chromium", "args": {"url": url_a}, "focus": True}))
        return next((t for t in (replies[-1] or {}).get("created", []) if str(t).startswith("tab_")), None)
    tab_a = until(open_a, 30)
    safe_print("page A tab", tab_a, json.dumps(replies[-1])[:160], f"after {len(replies)} tries", flush=True)
    check(bool(until(lambda: title() == "page-a", 90)), "page A loads in a Chromium tab")
    js("(() => { document.getElementById('typed').value = 'search text'; return true })()", tab_a)
    before = read_a(tab_a)
    safe_print("page A", before, flush=True)

    def cmux_page():
        pages = (rpc("debug.cef_pages") or {}).get("pages") or []
        return next((p["browser"] for p in pages if str(p.get("origin", "")).startswith("cmux-page://")), None)

    def trim_notice():
        """The hidden-page trim's notice, through a cmux page (the trim sends it through a hidden chat page)."""
        page = cmux_page()
        if page is None:
            print("note: no cmux page to send the trim's notice through", flush=True)
            return False
        safe_print("trim notice", rpc("debug.cef_page_devtools", {"browser": page, "method": "Memory.simulatePressureNotification",
                                                                  "params": {"level": TRIM_LEVEL}}), flush=True)
        until(lambda: None, 3.0)  # Chromium's discard runs after the notice, on its own task
        return True

    if opts.hidden_minutes:
        rpc("action.run", {"action": "openBrowser.chromium", "args": {"url": url_c}, "focus": True})
        check(bool(until(lambda: title() == "page-c", 30)), "page C shows; page A is hidden")
        hidden_at = time.monotonic()
        until(lambda: time.monotonic() - hidden_at >= opts.hidden_minutes * 60 and "done", opts.hidden_minutes * 60 + 5)
        sent = trim_notice()
        key("[", ["command", "shift"])
        check(bool(until(lambda: title() == "page-a", 20)), "page A shows again")
        until(lambda: None, 2.0)  # a reload would land in this time
        if sent:
            same_document(before, read_a(tab_a), f"a tab hidden {opts.hidden_minutes:g} min, after the hidden-page trim's notice")
        print(f"{len(failures)} failure(s); artifacts in {opts.out}", flush=True)
        raise SystemExit(1 if failures else 0)

    # 1. popup: window.open from a real click, then Cmd-W. The click's point comes from the page's own screen place,
    # which can lag a window move: up to 3 clicks, and no Cmd-W unless B shows (it would close A).
    opened = False
    for attempt in range(3):
        real_click_element("open")
        if until(lambda: title() == "page-b", 8):
            opened = True
            break
    check(opened, "the popup page B opens and shows as a tab")
    if opened:
        check(js("window.opener ? 'yes' : 'no'") == "yes", "page B keeps its opener (as Gmail's popout)")
        until(lambda: None, 1.5)  # the person reads B for a moment
        key("w", ["command"])
        check(bool(until(lambda: title() == "page-a", 20)), "Cmd-W closes B and page A shows again")
        until(lambda: None, 2.5)  # a reload would land in this time
        same_document(before, read_a(tab_a), "popup closed with Cmd-W")
    with open(os.path.join(opts.out, "journal-popup.json"), "w") as f:  # the content lifecycle steps of the close
        json.dump(rpc("debug.journal", {"last": 600}), f, indent=1)
    safe_print("tabs after close", [(t.get("title"), t.get("id")) for t in tabs()], flush=True)

    # 2. switch: another site's tab, then back.
    before = read_a(tab_a)
    for round_ in range(2):
        if round_ == 0:
            rpc("action.run", {"action": "openBrowser.chromium", "args": {"url": url_c}, "focus": True})
            # The open may leave C a background tab next to A (an action run is no person's click): the key shows it.
            if not until(lambda: title() == "page-c", 5):
                key("]", ["command", "shift"])
        else:
            key("]", ["command", "shift"])
        shows_c = bool(until(lambda: title() == "page-c", 30))
        if not shows_c:
            safe_print("focused page", title(), "tabs", [(t.get("title"), t.get("url"), t.get("id")) for t in tabs()],
                       "surfaces", json.dumps(rpc("debug.surfaces"))[:1500], flush=True)
        check(shows_c, f"switch {round_ + 1}: page C shows")
        until(lambda: None, 1.0)
        key("[", ["command", "shift"])
        check(bool(until(lambda: title() == "page-a", 20)), f"switch {round_ + 1}: page A shows again")
        until(lambda: None, 2.0)
        same_document(before, read_a(tab_a), f"tab switch {round_ + 1}")

    # 3. the same switch under the app's memory pressure warning (the Mac in the video was at warning).
    safe_print("pressure", rpc("debug.hibernation.pressure", {"level": "warning"}), flush=True)
    key("]", ["command", "shift"])
    check(bool(until(lambda: title() == "page-c", 30)), "under pressure: page C shows")
    until(lambda: None, 3.0)
    key("[", ["command", "shift"])
    check(bool(until(lambda: title() == "page-a", 20)), "under pressure: page A shows again")
    until(lambda: None, 2.0)
    same_document(before, read_a(tab_a), "tab switch under memory pressure warning")
    rpc("debug.hibernation.pressure", {"level": "normal"})

    # 4. the hidden-page trim's notice while A is hidden (browser-process wide, as the trim sends it).
    key("]", ["command", "shift"])
    check(bool(until(lambda: title() == "page-c", 30)), "trim: page C shows")
    if trim_notice():
        key("[", ["command", "shift"])
        check(bool(until(lambda: title() == "page-a", 20)), "trim: page A shows again")
        until(lambda: None, 2.0)
        same_document(before, read_a(tab_a), "a recently shown tab after the hidden-page trim's notice")
    with open(os.path.join(opts.out, "crashes.json"), "w") as f:
        json.dump(rpc("debug.crashes"), f, indent=1)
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
