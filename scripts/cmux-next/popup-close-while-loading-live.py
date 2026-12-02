#!/usr/bin/env python3
"""Live check: a tab the person returns to after closing a popup it opened keeps its page (no reload, no blank).

Lawrence, 2026-12-01 (video, Gmail in cmux-next): a Cmd-click on a mail opened a new tab (window.open, same site,
with opener); Cmd-W about half a second later, while that tab still loaded, returned to Gmail blank, and Gmail
then loaded from scratch (count changed, typed search gone). Chrome keeps the opener's page as it was.

  scripts/cmux-next/popup-close-while-loading-live.py [--app PATH] [--tag TAG] [--out DIR] [--record] [--delays 0.15,0.4]

Each round: a real click in page A runs window.open('/slow/b.html') (page B answers after 1.2 s), Cmd-W after
DELAY seconds, then A must keep its document (`window.__boot`, typed text, not `document.wasDiscarded`).
`--record` takes real window shots after Cmd-W. GUI host with cua-driver only (cmux-lawrence-2). Exits 1 on a failure.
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
parser.add_argument("--record", action="store_true")
parser.add_argument("--delays", default="0.15,0.4,0.9,2.0", help="seconds from the click to Cmd-W, one round each")
opts = parser.parse_args()
os.makedirs(opts.out, exist_ok=True)
if opts.record and not os.environ.get("NX_CAPTURE"):  # noqa
    sys.exit("--record needs $NX_CAPTURE (an nx-remote GUI job on cmux-lawrence-2)")
SOCKET = os.environ.get("NX_APP_SOCKET") or f"/tmp/cmux-debug-{opts.tag}.sock"
CUA = os.path.expanduser("~/.local/bin/cua-driver")
failures = []
SHOW_BUDGET_MS = 250  # Chrome: A's saved frame shows in the frame after the close
COLORS = {"A": (0xf4, 0xf1, 0xea), "B": (0xdd, 0xe8, 0xf5), "C": (0xe5, 0xf2, 0xe0)}

PAGE_A = """<!doctype html><title>page-a</title>
<style>body{font:20px -apple-system;margin:40px;background:#f4f1ea} button{font-size:22px;padding:18px 30px}</style>
<h1>Page A <span id=boot></span></h1>
<p><button id=open onclick="window.__opened = window.open('/slow/b.html', '_blank'); return false">Open B (window.open)</button></p>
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


def frame_page(path):
    """Which page a window shot shows in its page area (A, B, C), else "other" (blank, gray): one pixel, the mean
    of a patch low and right in the window, through `sips` (every Mac has it)."""
    scratch = tempfile.mkdtemp(prefix="frame-")
    try:
        size = subprocess.run(["sips", "-g", "pixelWidth", "-g", "pixelHeight", path], capture_output=True, text=True).stdout.split()
        w, h = int(size[size.index("pixelWidth:") + 1]), int(size[size.index("pixelHeight:") + 1])
        crop, out = os.path.join(scratch, "c.png"), os.path.join(scratch, "p.bmp")
        # Two calls: sips refuses a crop and a resample in one.
        subprocess.run(["sips", "-c", str(h // 10), str(w // 5), "--cropOffset", str(h * 3 // 4), str(w * 7 // 10),
                        path, "--out", crop], capture_output=True)
        subprocess.run(["sips", "-z", "1", "1", "-s", "format", "bmp", crop, "--out", out], capture_output=True)
        data = open(out, "rb").read()
        offset = int.from_bytes(data[10:14], "little")
        b, g, r, a = data[offset], data[offset + 1], data[offset + 2], data[offset + 3]
        if a == 0:
            return "empty", (0, 0, 0)  # a transparent capture: the helper got no pixels of the window
    except (OSError, ValueError, IndexError):
        return "other", (0, 0, 0)
    finally:
        subprocess.run(["rm", "-rf", scratch])
    best = min(COLORS, key=lambda k: sum((x - y) ** 2 for x, y in zip(COLORS[k], (r, g, b))))
    return (best if sum((x - y) ** 2 for x, y in zip(COLORS[best], (r, g, b))) < 300 else "other"), (r, g, b)


class CloseShots:
    """Real shots of the app's window, one after another, from just before Cmd-W (`$NX_CAPTURE shot --pid`)."""

    def __init__(self, folder, seconds):
        self.folder, self.seconds, self.rows, self.t0 = folder, seconds, [], None
        os.makedirs(folder, exist_ok=True)
        self.thread = threading.Thread(target=self.run, daemon=True)

    def start(self):
        self.began = time.monotonic()
        self.thread.start()
        until(lambda: len(self.rows) >= 1 and "ready", 5)

    @staticmethod
    def main_window():
        """The app's largest on-screen window: a plain `shot --pid` takes the first one listed, a thin strip at times."""
        try:
            out = subprocess.run(["bash", os.environ["NX_CAPTURE"], "windows", "--pid", str(app.pid)],
                                 capture_output=True, text=True, timeout=20).stdout
            result = json.loads(out).get("result") or {}
            windows = (result.get("structuredContent") or {}).get("windows") or []
        except (OSError, ValueError, subprocess.TimeoutExpired):
            return None
        def area(w):
            b = w.get("bounds") or w.get("frame") or w
            return float(b.get("width") or b.get("w") or 0) * float(b.get("height") or b.get("h") or 0)
        windows = [w for w in windows if w.get("is_on_screen", True)] or windows
        return max(windows, key=area).get("window_id") if windows else None

    def run(self):
        index, window = 0, self.main_window()
        # The page draws in Chromium's own child window: compose every on-screen window of the app into one shot.
        target = ["--with-popups"] + (["--window-id", str(window)] if window else [])
        with open(os.path.join(self.folder, "windows.json"), "w") as f:
            f.write(subprocess.run(["bash", os.environ["NX_CAPTURE"], "windows", "--all-layers", "--pid", str(app.pid)],
                                   capture_output=True, text=True, timeout=20).stdout)
        while time.monotonic() - self.began < self.seconds:
            path = os.path.join(self.folder, f"shot-{index:03d}.png")
            begun = time.monotonic()
            subprocess.run(["bash", os.environ["NX_CAPTURE"], "shot", "--pid", str(app.pid), *target, "--out", path],
                           capture_output=True, timeout=10)
            if os.path.exists(path):
                self.rows.append((begun, time.monotonic(), path))
            index += 1

    def check(self, close_sent):
        self.thread.join(timeout=self.seconds + 15)
        lines, late = [], []
        for begun, ended, path in self.rows:
            page, rgb = frame_page(path)
            at, to = (begun - close_sent) * 1000, (ended - close_sent) * 1000
            lines.append(f"{at:+8.0f} .. {to:+8.0f} ms  {page:5}  #%02x%02x%02x  {os.path.basename(path)}" % rgb)
            if at >= SHOW_BUDGET_MS and page not in ("A", "empty"):
                late.append(f"{at:.0f} ms {page}")
        with open(os.path.join(opts.out, "close-shots.txt"), "w") as f:
            f.write("\n".join(lines) + "\n")
        print("close shots (ms from Cmd-W, page):\n  " + "\n  ".join(lines), flush=True)
        if lines and all("empty" in line for line in lines):
            print("shots unusable: every capture is transparent (no pixels of the window); the page checks above stand", flush=True)
            return
        after = [r for r in self.rows if (r[0] - close_sent) * 1000 >= SHOW_BUDGET_MS]
        check(len(after) >= 3, f"popup closed: {len(after)} real shots after {SHOW_BUDGET_MS} ms")
        check(not late, f"popup closed: page A is on screen from {SHOW_BUDGET_MS} ms after Cmd-W while B's pagehide "
                        f"(B loading or closing) (shots of something else: {late[:8]})")




SLOW_S = 1.2  # page B's response waits this long: Cmd-W can land while B still loads, as in Lawrence's video


def serve():
    root = tempfile.mkdtemp(prefix="popup-close-pages-")
    for name, body in (("a.html", PAGE_A), ("b.html", PAGE_B)):
        with open(os.path.join(root, name), "w") as f:
            f.write(body)

    class Handler(http.server.SimpleHTTPRequestHandler):
        def guess_type(self, path):
            return "text/html"

        def translate_path(self, path):
            if path.startswith("/slow/"):
                threading.Event().wait(SLOW_S)  # the slow response itself (server side, not a test sync)
                path = path[len("/slow"):]
            return super().translate_path(path)

        def log_message(self, *args):
            pass

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), functools.partial(Handler, directory=root))
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return f"http://127.0.0.1:{server.server_address[1]}/a.html"


APP = opts.app or next(iter(sorted(glob.glob(os.path.expanduser(
    f"~/Library/Developer/Xcode/DerivedData/*/Build/Products/Debug/cmux DEV {opts.tag}.app")))), None)
if not APP:
    sys.exit(f"no tagged app for {opts.tag}")
if not os.path.exists(CUA):
    sys.exit(f"no {CUA}: run on a GUI host with cua-driver")
with open(os.path.join(APP, "Contents/Info.plist"), "rb") as f:
    INFO = plistlib.load(f)
BINARY = os.path.join(APP, "Contents/MacOS", INFO["CFBundleExecutable"])
SCRATCH = tempfile.mkdtemp(prefix="popup-close-")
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
    "CMUX_NEXT_TEST_WINDOW_FRAME": "60,60,1100,760"},
    stdout=open(os.path.join(opts.out, "app.log"), "w"), stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL)
print(f"app pid {app.pid}, scale {SCALE}, out {opts.out}", flush=True)
try:
    check(bool(until(lambda: os.path.exists(SOCKET) and "error" not in (rpc("debug.focus") or {"error": 1}), 180)), "app socket")
    if not until(lambda: (rpc("debug.surfaces") or {}).get("windows"), 30):
        rpc("action.run", {"action": "newWindow", "origin": "script"})

    def focused_pane():
        for window in (rpc("debug.surfaces") or {}).get("windows") or []:
            for pane in window.get("panes") or []:
                if pane.get("focused"):
                    return pane
        return None

    if not until(focused_pane, 15):
        rpc("action.run", {"action": "newTab", "origin": "script", "focus": True})
    check(bool(until(focused_pane, 60)), "a focused pane")
    url_a = serve()
    reply = rpc("action.run", {"action": "openBrowser.chromium", "args": {"url": url_a}, "focus": True})
    tab_a = next((t for t in (reply or {}).get("created", []) if str(t).startswith("tab_")), None)
    safe_print("page A tab", tab_a, json.dumps(reply)[:160], flush=True)
    check(bool(until(lambda: title() == "page-a", 90)), "page A loads in a Chromium tab")
    for index, delay in enumerate(float(d) for d in opts.delays.split(",")):
        what = f"round {index + 1}: Cmd-W {delay:g} s after the click (B answers after {SLOW_S:g} s)"
        js(f"(() => {{ document.getElementById('typed').value = 'search {index}'; return true }})()", tab_a)
        before = read_a(tab_a)
        safe_print(what, "A before", before, flush=True)
        count = len(tabs())
        # The click's point comes from the page's own screen place, which can lag a window move: up to 3 clicks.
        opened = None
        for attempt in range(3):
            real_click_element("open")
            clicked = time.monotonic()
            opened = until(lambda: len(tabs()) > count and "opened", 4)
            if opened:
                break
        safe_print(f"  new tab after {(time.monotonic() - clicked) * 1000:.0f} ms" if opened else "  no new tab", flush=True)
        check(bool(opened), f"{what}: the click opens page B's tab")
        if not opened:
            continue  # no Cmd-W: it would close page A itself
        until(lambda: time.monotonic() - clicked >= delay and "due", delay + 1)
        shots = CloseShots(os.path.join(opts.out, f"round{index + 1}-shots"), 3.0) if opts.record else None
        if shots:
            shots.start()
        close_sent = time.monotonic()
        key("w", ["command"])
        check(bool(until(lambda: title() == "page-a", 20)), f"{what}: page A shows again")
        until(lambda: None, 3.0)  # a reload would land in this time
        safe_print("  tabs", [(t.get("title"), t.get("id")) for t in tabs()], flush=True)
        safe_print("  shown page", js("JSON.stringify({title: document.title, url: location.href})"), flush=True)
        same_document(before, read_a(tab_a), what)
        with open(os.path.join(opts.out, f"round{index + 1}-journal.json"), "w") as f:
            json.dump(rpc("debug.journal", {"last": 800}), f, indent=1)
        pages = rpc("debug.cef_pages")
        with open(os.path.join(opts.out, f"round{index + 1}-pages.json"), "w") as f:
            json.dump(pages, f, indent=1)
        # The closed tab's page must be gone: a page B left in Chromium is the active tab of the pane's window,
        # so the pane shows it in page A's place (A's own page reads as kept, hidden behind it).
        # A and B share a site; `debug.cef_pages` gives an origin without its port: one page of it (A) must be left.
        site = "http://127.0.0.1"
        left = [p for p in (pages or {}).get("pages") or [] if str(p.get("origin", "")).rstrip("/") == site]
        check(len(left) == 1, f"{what}: the closed tab's page B is gone ({len(left)} pages of the site: {json.dumps(left)[:300]})")
        if shots:
            shots.check(close_sent)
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
