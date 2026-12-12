#!/usr/bin/env python3
"""Live check: a tab the person returns to after closing a popup it opened keeps its page (no reload, no blank).

Lawrence, 2026-12-01 (video, Gmail in cmux-next): a Cmd-click on a mail opened a new tab (window.open, same site,
with opener); Cmd-W about half a second later, while that tab still loaded, returned to Gmail blank, and Gmail
then loaded from scratch (count changed, typed search gone). Chrome keeps the opener's page as it was.

  scripts/cmux-next/popup-close-while-loading-live.py [--app PATH] [--tag TAG] [--out DIR] [--record] [--delays 0.15,0.4]

Each round: a real click in page A runs window.open('/slow/b.html') (page B answers after 1.2 s), Cmd-W after
DELAY seconds, then A must keep its document (`window.__boot`, typed text, not `document.wasDiscarded`).
`--record` takes real full-display shots (CuaDriver's own Screen Recording grant) from just before the click to
3 s after Cmd-W, and reads a patch inside page A's screen area in each. GUI host with cua-driver only
(cmux-lawrence-2). Exits 1 on a failure.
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


def page_area(tab):
    """Page `tab`'s area on screen, in points: (x, y, width, height); None when the page does not answer."""
    geo = js("JSON.stringify([window.screenX, window.screenY, window.outerHeight - window.innerHeight, "
             "window.innerWidth, window.innerHeight])", tab)
    if not geo:
        return None
    x, y, top, w, h = json.loads(geo)
    return x, y + top, w, h


def screen_windows():
    """On-screen windows, front to back (CGWindowListCopyWindowInfo): pid, owner, layer, alpha, bounds in points."""
    import ctypes, ctypes.util
    cf, cg, vp = ctypes.CDLL(ctypes.util.find_library("CoreFoundation")), ctypes.CDLL(ctypes.util.find_library("CoreGraphics")), ctypes.c_void_p
    cg.CGWindowListCopyWindowInfo.restype, cg.CGWindowListCopyWindowInfo.argtypes = vp, [ctypes.c_uint32, ctypes.c_uint32]
    cf.CFArrayGetCount.restype, cf.CFArrayGetCount.argtypes = ctypes.c_long, [vp]
    cf.CFArrayGetValueAtIndex.restype, cf.CFArrayGetValueAtIndex.argtypes = vp, [vp, ctypes.c_long]
    cf.CFDictionaryGetValue.restype, cf.CFDictionaryGetValue.argtypes = vp, [vp, vp]
    cf.CFStringCreateWithCString.restype, cf.CFStringCreateWithCString.argtypes = vp, [vp, ctypes.c_char_p, ctypes.c_uint32]
    cf.CFNumberGetValue.restype, cf.CFNumberGetValue.argtypes = ctypes.c_bool, [vp, ctypes.c_int, vp]
    cf.CFStringGetCString.restype, cf.CFStringGetCString.argtypes = ctypes.c_bool, [vp, ctypes.c_char_p, ctypes.c_long, ctypes.c_uint32]
    cf.CFRelease.argtypes = [vp]
    key = lambda name: cf.CFStringCreateWithCString(None, name.encode(), 0x08000100)
    def num(d, name, default=0.0):
        v = cf.CFDictionaryGetValue(d, key(name))
        out = ctypes.c_double()
        return out.value if v and cf.CFNumberGetValue(v, 13, ctypes.byref(out)) else default
    def text(d, name):
        v, buf = cf.CFDictionaryGetValue(d, key(name)), ctypes.create_string_buffer(512)
        return buf.value.decode(errors="replace") if v and cf.CFStringGetCString(v, buf, 512, 0x08000100) else ""
    rows, info = [], cg.CGWindowListCopyWindowInfo(1 | 16, 0)  # on screen only, no desktop elements
    for i in range(cf.CFArrayGetCount(info) if info else 0):
        d = cf.CFArrayGetValueAtIndex(info, i)
        b = cf.CFDictionaryGetValue(d, key("kCGWindowBounds"))
        rows.append({"pid": int(num(d, "kCGWindowOwnerPID")), "owner": text(d, "kCGWindowOwnerName"),
                     "id": int(num(d, "kCGWindowNumber")), "layer": int(num(d, "kCGWindowLayer")),
                     "alpha": num(d, "kCGWindowAlpha", 1.0),
                     "bounds": [num(b, k) for k in ("X", "Y", "Width", "Height")] if b else [0, 0, 0, 0]})
    if info:
        cf.CFRelease(info)
    return rows


def window_on_top_at(x, y):
    """The window a click at (x, y) points reaches: the frontmost visible one there (menu bar and status layers aside)."""
    for w in screen_windows():
        bx, by, bw, bh = w["bounds"]
        # Notification Center keeps a display-sized window that passes clicks through outside its banners.
        if w["owner"] == "Notification Center" and bw * bh >= 1000 * 600:
            continue
        if 0 <= w["layer"] < 24 and w["alpha"] > 0 and bx <= x < bx + bw and by <= y < by + bh:
            return w
    return None


def bring_app_front():
    """Asks CuaDriver to make the test app's largest window the focused, frontmost one."""
    mine = [w for w in screen_windows() if w["pid"] == app.pid and w["layer"] == 0]
    window = max(mine, key=lambda w: w["bounds"][2] * w["bounds"][3])["id"] if mine else None
    return cua("bring_to_front", {"pid": app.pid, **({"window_id": window} if window else {})})


def real_click_element(element_id, tab):
    """A real click (CuaDriver) on an element of page `tab`; False when the page did not give its place."""
    rect, area = js(f"JSON.stringify(document.getElementById('{element_id}').getBoundingClientRect())", tab), page_area(tab)
    if not rect or not area:
        print(f"real click on #{element_id}: page gave no place (rect {rect!r}, area {area!r})", flush=True)
        return False
    r = json.loads(rect)
    front = bring_app_front()
    # A real click goes to whatever window is on top there: never into another app (on cmux-lawrence-2, 2026-12-02,
    # a cmux NIGHTLY window and a system memory dialog covered the test app, and the clicks went into the NIGHTLY).
    # The first point inside the element that the test app's window owns (a dialog can cover part of it).
    top = None
    for fx in (0.5, 0.8, 0.9, 0.2, 0.1):
        x, y = area[0] + r["x"] + r["width"] * fx, area[1] + r["y"] + r["height"] / 2
        top = window_on_top_at(x, y)
        if top and top["pid"] == app.pid:
            break
    if not top or top["pid"] != app.pid:
        print(f"real click on #{element_id} at ({x:.0f}, {y:.0f}): NOT SENT, the window on top there is "
              f"{(top or {}).get('owner')!r} pid {(top or {}).get('pid')} (front: {json.dumps(front)[:160]})", flush=True)
        return False
    reply = cua("click", {"x": round(x * SCALE), "y": round(y * SCALE), "scope": "desktop"})
    print(f"real click on #{element_id} at ({x:.0f}, {y:.0f}):", (reply.get("summary") or json.dumps(reply))[:120],
          "| front:", (front.get("summary") or json.dumps(front))[:80], flush=True)
    return True


def desktop_shot(path):
    """The whole display, in screen pixels, through CuaDriver (its own Screen Recording grant)."""
    reply = cua("get_desktop_state", {"screenshot_out_file": path})
    return os.path.exists(path) and os.path.getsize(path) > 0, reply


def same_document(before, after, what):
    if not after:
        check(False, f"{what}: page A answers again")
        return
    how = "kept" if after["boot"] == before["boot"] else (
        "discarded by Chromium and reloaded" if after["discarded"] else f"reloaded ({after['nav'] or 'load'}, load #{after['loads']})")
    check(after["boot"] == before["boot"] and not after["discarded"], f"{what}: page A keeps its document ({how})")
    check(after.get("typed") == before.get("typed"), f"{what}: the typed text stays ({after.get('typed')!r})")


def frame_page(path, area):
    """Which page a display shot shows in page A's screen area `area` (points: x, y, width, height): A, B, C, else
    "other" (blank, gray). One pixel, the mean of a patch low and right in that area (plain page background on each
    test page), through `sips` (every Mac has it)."""
    scratch = tempfile.mkdtemp(prefix="frame-")
    try:
        x, y, w, h = (round(v * SCALE) for v in area)
        crop, out = os.path.join(scratch, "c.png"), os.path.join(scratch, "p.bmp")
        # Two calls: sips refuses a crop and a resample in one. sips -c takes height, width; --cropOffset y, x.
        subprocess.run(["sips", "-c", str(h // 10), str(w // 5), "--cropOffset", str(y + h * 3 // 4), str(x + w * 7 // 10),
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
    """Real full-display shots, one after another, from just before the click until `seconds` later (CuaDriver)."""

    def __init__(self, folder, seconds, area):
        self.folder, self.seconds, self.area, self.rows = folder, seconds, area, []
        self.stop_at = None  # set at Cmd-W: the shots go on until 3 s after it
        os.makedirs(folder, exist_ok=True)
        self.thread = threading.Thread(target=self.run, daemon=True)

    def start(self):
        self.began = time.monotonic()
        self.thread.start()
        until(lambda: len(self.rows) >= 1 and "ready", 5)

    def run(self):
        index = 0
        while time.monotonic() < (self.stop_at or self.began + self.seconds):
            path = os.path.join(self.folder, f"shot-{index:03d}.png")
            begun = time.monotonic()
            ok, _ = desktop_shot(path)
            if ok:
                self.rows.append((begun, time.monotonic(), path))
            index += 1

    def check(self, close_sent):
        self.thread.join(timeout=max(0.0, (self.stop_at or self.began + self.seconds) - time.monotonic()) + 15)
        lines, late = [], []
        for begun, ended, path in self.rows:
            page, rgb = frame_page(path, self.area)
            at, to = (begun - close_sent) * 1000, (ended - close_sent) * 1000
            lines.append(f"{at:+8.0f} .. {to:+8.0f} ms  {page:5}  #%02x%02x%02x  {os.path.basename(path)}" % rgb)
            if at >= SHOW_BUDGET_MS and page not in ("A", "empty"):
                late.append(f"{at:.0f} ms {page}")
        with open(os.path.join(opts.out, "close-shots.txt"), "w") as f:
            f.write("\n".join(lines) + "\n")
        print("close shots (ms from Cmd-W, page):\n  " + "\n  ".join(lines), flush=True)
        if lines and all("empty" in line for line in lines):
            check(False, "popup closed: every display shot is transparent (no pixels): no picture evidence")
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
        area = page_area(tab_a)
        # Shots from just before the click to 3 s after Cmd-W: what the pane shows while B opens, and after the close.
        shots = CloseShots(os.path.join(opts.out, f"round{index + 1}-shots"), 30.0, area) if opts.record and area else None
        if shots:
            shots.start()
        # The click's point comes from the page's own screen place, which can lag a window move: up to 3 clicks.
        opened, clicked = None, time.monotonic()
        for attempt in range(3):
            if not real_click_element("open", tab_a):
                continue
            clicked = time.monotonic()
            opened = until(lambda: len(tabs()) > count and "opened", 4)
            if opened:
                break
        safe_print(f"  new tab after {(time.monotonic() - clicked) * 1000:.0f} ms" if opened else "  no new tab", flush=True)
        check(bool(opened), f"{what}: the click opens page B's tab")
        if not opened:
            # What was on the display instead (a window over the app, a dialog): the reason the click opened nothing.
            ok, _ = desktop_shot(os.path.join(opts.out, f"round{index + 1}-missed-click.png"))
            safe_print(f"  display shot of the missed click: {ok}", flush=True)
            if shots:
                shots.thread.join(timeout=shots.seconds + 15)
            continue  # no Cmd-W: it would close page A itself
        until(lambda: time.monotonic() - clicked >= delay and "due", delay + 1)
        close_sent = time.monotonic()
        if shots:
            shots.stop_at = close_sent + 3.0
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
        # The closed tab must be gone: its page left in Chromium is the active tab of the pane's window, so the pane
        # shows it in page A's place. Counted by tabs: an app of the same tag restores tabs of earlier runs (the
        # same site, another port), and `debug.cef_pages` gives an origin without its port.
        left = tabs()
        check(len(left) == count, f"{what}: the closed tab is gone ({len(left)} tabs, {count} before the click)")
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
