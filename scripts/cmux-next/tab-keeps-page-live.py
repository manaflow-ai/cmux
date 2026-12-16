#!/usr/bin/env python3
"""Live check: a Chromium tab the person comes back to keeps its page (no reload, no discard, its state kept).

Lawrence, 2026-12-01 (video, Gmail in cmux-next): "i think we unload websites way too fast". Cmd-click on a mail
opened Gmail's popout in a new tab; Cmd-W closed it, and the Gmail tab he came back to was blank for a moment.
Chrome keeps such a tab live; it discards a background tab only under real memory pressure.

  scripts/cmux-next/tab-keeps-page-live.py --tag TAG [--app PATH] [--out DIR] [--hidden-minutes N] [--record]

Launches the tagged app on a fresh state root (`CMUX_NEXT_STATE_ROOT`), serves a local page A
that remembers its document (`window.__boot`, a random id set once per load, `document.wasDiscarded`, a typed
field), and checks, each against A's document:

  1. popup:  a real click in A runs `window.open` (same site, with opener, as Gmail's popout); the new tab shows;
             Cmd-W closes it while its pagehide holds the shared renderer 900 ms; A shows again. Again with Cmd
             held, as Lawrence's Cmd-click. A's renderer is busy 800 ms each time A shows, as Gmail's.
  1a. video: the Mac at memory pressure warning (Chromium's moderate notice too); a Cmd-click opens B and Cmd-W
             closes it 1 s and 0.2 s after it shows, while B still loads (Lawrence's two closes in the video).
  2. switch: a tab of another site opens and shows; Cmd-Shift-[ goes back to A, twice.
  3. pressure: the same switch with the app's memory pressure at warning (`debug.hibernation.pressure`).
  4. trim: the critical pressure notice cmux's hidden-page trim sends (CEFHiddenPageTrim), while A is hidden.

`--record` films the run (the main display, a frame on each screen change, through the cua-driver daemon's Screen
Recording grant: a job has none, and a window shot of the app has no page pixels) and reads page A's pane in each
frame: A, B, C, or neither (a blank page area). It fails on a blank of 100 ms or more in the 3 s after any return to
A (Cmd-W on B, Cmd-Shift-[ from C); a blank on the way to B or C is that page loading, as in Chrome, and passes.
OUT/returns.mp4 is the film, OUT/returns-frames.txt the frame by frame read with each return marked.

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
from tab_popup_shown import focused, new_tab, show_popup  # noqa: E402

parser = argparse.ArgumentParser()
parser.add_argument("--tag", default=os.environ.get("NX_APP_TAG"))
parser.add_argument("--app", default=os.environ.get("NX_APP"), help="tagged .app (default: $NX_APP, else DerivedData)")
parser.add_argument("--out", default=os.environ.get("NX_ARTIFACTS") or tempfile.mkdtemp(prefix="tab-keeps-page-"))
parser.add_argument("--hidden-minutes", type=float, default=0,
                    help="instead: keep page A hidden this long, then send the hidden-page trim's notice and show A again")
parser.add_argument("--site", action="append", default=[],
                    help="instead: film Cmd-T/Cmd-W and a tab switch on this real page (repeatable); fails on a blank")
parser.add_argument("--close-repeat", type=int, default=0,
                    help="instead: the video's fast close (Cmd-click, Cmd-W 0.2 s after B opens) this many times")
parser.add_argument("--record", action="store_true", help="film the run and fail on a blank page area in A's pane after a return to A")
parser.add_argument("--b-delay", type=float, default=1.2, help="seconds the server holds page B (Gmail's popout loads)")
opts = parser.parse_args()
if not opts.tag:
    sys.exit("--tag (or $NX_APP_TAG) is required: it names the app's debug socket")
os.makedirs(opts.out, exist_ok=True)
SOCKET = os.environ.get("NX_APP_SOCKET") or f"/tmp/cmux-debug-{opts.tag}.sock"
CUA = os.path.expanduser("~/.local/bin/cua-driver")
TRIM_LEVEL = "critical"  # CEFHiddenPageTrim.level: the notice cmux sends 10 s after a cmux page hides
failures = []

PAGE_A = """<!doctype html><title>page-a</title>
<style>body{font:20px -apple-system;margin:40px;background:#e0b020} button{font-size:22px;padding:18px 30px}</style>
<h1>Page A <span id=boot></span></h1>
<p><button id=open onclick="window.__opened = window.open('/b.html', '_blank'); return false">Open B (window.open)</button></p>
<p><input id=typed placeholder="typed text stays" style="font-size:20px;width:420px"></p>
<div id=heavy style="height:90px;overflow:hidden;filter:blur(0.6px)"></div>
<script>
// Slow to raster, as Gmail is: a page that was hidden draws its first frame again only once these tiles are done.
document.getElementById('heavy').innerHTML = Array.from({length: 2500}, (_, i) =>
  `<span style="display:inline-block;width:9px;height:9px;margin:1px;border-radius:50%;background:hsl(${i % 360},70%,45%);` +
  `box-shadow:0 0 6px 2px hsl(${(i * 7) % 360},80%,50%)"></span>`).join('');
window.__boot = Math.random().toString(36).slice(2);
// Gmail does a lot of work as its tab shows again: page A's renderer is busy 800 ms after each show, so A can draw no
// new frame then. Chrome shows A's last frame meanwhile; an empty page area here is what the video shows.
window.__vis = [];
document.addEventListener('visibilitychange', () => {
  window.__vis.push([Math.round(performance.now()), document.visibilityState]);
  if (!document.hidden) { const end = performance.now() + 800; while (performance.now() < end) {} }
});
document.getElementById('boot').textContent = window.__boot;
const loads = Number(sessionStorage.getItem('loads') || 0) + 1;
sessionStorage.setItem('loads', String(loads));
window.__loads = loads;
</script>"""
PAGE_B = """<!doctype html><title>page-b</title><body style="font:20px -apple-system;margin:40px;background:#2050d0;color:#fff">
<h1>Page B (opened by A)</h1><p>opener: <span id=o></span></p>
<script>document.getElementById('o').textContent = window.opener ? 'yes' : 'no';
// Gmail's popout runs its own script in Gmail's renderer as it closes: the shared renderer is busy for a while, so A
// (same site, its opener, one process) can draw no new frame then. Chrome shows A at once anyway, from its saved frame.
addEventListener('pagehide', () => { const end = performance.now() + 900; while (performance.now() < end) {} });</script>"""
PAGE_C = """<!doctype html><title>page-c</title><body style="font:20px -apple-system;margin:40px;background:#20a040;color:#fff"><h1>Page C</h1>"""
READ_A = "JSON.stringify({boot: window.__boot, loads: window.__loads, discarded: !!document.wasDiscarded, " \
         "nav: (performance.getEntriesByType('navigation')[0] || {}).type || '', typed: document.getElementById('typed').value})"


def check(ok, what):
    print(("ok   " if ok else "FAIL ") + what, flush=True)
    if not ok:
        failures.append(what)
    return ok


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


def select_tab(tab):
    """Shows `tab` by id, as a person's click on its strip tab (`tab.focus`)."""
    rpc("action.run", {"action": "tab.focus", "target": f"tab:{tab}", "focus": True})


# The popup steps' calls (tab_popup_shown.py): which tab shows comes from the tab list, by id.
POPUP_CALLS = argparse.Namespace(tabs=lambda: tabs(), select=select_tab, until=lambda predicate, seconds: until(predicate, seconds))


def close_shown_popup(popup, what):
    """Cmd-W closes the shown tab: only when it is the popup's (else it would close another tab, and the popup stays)."""
    if not check(focused(tabs()) == popup, f"{what}the popup's tab shows as Cmd-W closes it"):
        return False
    key("w", ["command"])
    return True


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


def front_window():
    """Raises the app's main window above every other app's (a GUI host keeps other apps open: a VM window covered
    it on 2026-12-02) and says whether the desktop's frontmost window is now the app's."""
    listed = cua("list_windows", {"pid": app.pid})
    windows = [w for w in ((listed.get("structuredContent") or listed).get("windows") or []) if w.get("is_on_screen", True)]
    area = lambda w: (w.get("bounds") or {}).get("width", 0) * (w.get("bounds") or {}).get("height", 0)
    main = max(windows, key=area, default=None)
    reply = cua("bring_to_front", {"pid": app.pid, **({"window_id": main["window_id"]} if main else {})})
    tree = cua("get_accessibility_tree", {})
    first = next(iter((tree.get("structuredContent") or tree).get("windows") or []), {})
    front = first.get("pid") == app.pid
    safe_print("front window:", main and main.get("window_id"), (reply.get("summary") or json.dumps(reply))[:160],
               "| frontmost:", first.get("app_name"), first.get("title"), flush=True)
    return front


def real_click_element(element_id, modifiers=()):
    rect = js(f"JSON.stringify(document.getElementById('{element_id}').getBoundingClientRect())")
    r = json.loads(rect) if rect else {"x": 0, "y": 0, "width": 0, "height": 0}
    ox, oy = page_origin()
    x, y = ox + r["x"] + r["width"] / 2, oy + r["y"] + r["height"] / 2
    front_window()
    reply = cua("click", {"x": round(x * SCALE), "y": round(y * SCALE), "scope": "desktop",
                          **({"modifier": list(modifiers)} if modifiers else {})})
    print(f"real click{'+' + '+'.join(modifiers) if modifiers else ''} on #{element_id} at ({x:.0f}, {y:.0f}):", (reply.get("summary") or json.dumps(reply))[:120], flush=True)


A_RGB, B_RGB, C_RGB = (0xE0, 0xB0, 0x20), (0x20, 0x50, 0xD0), (0x20, 0xA0, 0x40)


class DisplayFilm:
    """The main display on film: cua-driver's MCP `start_recording` (record_video) on a connection kept open for the
    film's life (the daemon ends a recording when its MCP client goes away)."""

    def __init__(self, folder):
        self.folder = folder
        os.makedirs(folder, exist_ok=True)
        self.proc = subprocess.Popen([CUA, "mcp"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                     stderr=open(os.path.join(folder, "mcp.log"), "w"), text=True)
        self.next_id = 0
        self.request("initialize", {"protocolVersion": "2025-06-18", "capabilities": {},
                                    "clientInfo": {"name": "tab-keeps-page-live", "version": "1"}})
        self.proc.stdin.write(json.dumps({"jsonrpc": "2.0", "method": "notifications/initialized"}) + "\n")
        self.proc.stdin.flush()

    def request(self, method, params):
        self.next_id += 1
        self.proc.stdin.write(json.dumps({"jsonrpc": "2.0", "id": self.next_id, "method": method, "params": params}) + "\n")
        self.proc.stdin.flush()
        while True:
            line = self.proc.stdout.readline()
            if not line:
                return {"error": "cua-driver mcp closed"}
            reply = json.loads(line)
            if reply.get("id") == self.next_id:
                return reply

    def tool(self, name, args):
        reply = self.request("tools/call", {"name": name, "arguments": args})
        result = reply.get("result") or {}
        return result.get("structuredContent") or result or reply

    def start(self):
        reply = self.tool("start_recording", {"output_dir": self.folder, "record_video": True,
                                              "include_accessibility_tree": False})
        safe_print("film start", json.dumps(reply)[:300], flush=True)
        self.started = time.monotonic()

    def stop(self):
        reply = self.tool("stop_recording", {})
        safe_print("film stop", json.dumps(reply)[:300], flush=True)
        self.proc.stdin.close()
        self.proc.wait(timeout=30)
        films = glob.glob(os.path.join(self.folder, "**", "*.mp4"), recursive=True)
        return max(films, key=os.path.getsize) if films else None


def pane_point():
    """A point in page A's pane, in screen points: the middle of the page's lower half (no text there)."""
    geo = js("JSON.stringify([window.screenX, window.screenY, window.outerHeight - window.innerHeight, "
             "window.innerWidth, window.innerHeight])")
    x, y, top, width, height = json.loads(geo)
    return x + width / 2, y + top + height * 0.75


def read_film(film, point, screen_points):
    """Page A's pane in each frame the recorder wrote: (seconds, 'A', 'B' or '-' (neither: a blank or gray page
    area), color). The film has a variable frame rate (a frame when the screen changes): each frame keeps its time."""
    probe = subprocess.run(["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries",
                            "stream=width:frame=pts_time", "-of", "json", film], capture_output=True, text=True)
    info = json.loads(probe.stdout)
    width = info["streams"][0]["width"]
    times = [float(f["pts_time"]) for f in info.get("frames") or [] if "pts_time" in f]
    scale = width / screen_points[0] if screen_points[0] else SCALE
    px, py = int(point[0] * scale), int(point[1] * scale)
    raw = subprocess.run(["ffmpeg", "-v", "error", "-i", film, "-fps_mode", "passthrough", "-vf",
                          f"crop=8:8:{px - 4}:{py - 4},scale=1:1", "-f", "rawvideo", "-pix_fmt", "rgb24", "-"],
                         capture_output=True).stdout
    frames = []
    for n, i in enumerate(range(0, len(raw) - 2, 3)):
        rgb = tuple(raw[i:i + 3])
        near = lambda ref: sum(abs(a - b) for a, b in zip(rgb, ref)) < 60
        frames.append((times[n] if n < len(times) else 0.0, "A" if near(A_RGB) else "B" if near(B_RGB) else "C" if near(C_RGB) else "-", rgb))
    return frames


def blank_runs(frames):
    """Runs of '-' frames in A's pane, each (start s, seconds on screen, what came before, what came after): a run
    lasts until the next frame that is not blank (the screen shows a frame until the next one)."""
    runs, start = [], None
    for i, (at, page, _) in enumerate(frames + [(frames[-1][0] if frames else 0.0, "end", None)]):
        if page == "-" and start is None:
            start = i
        elif page != "-" and start is not None:
            runs.append((frames[start][0], at - frames[start][0], frames[start - 1][1] if start else "start", page))
            start = None
    return runs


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

        def do_GET(self):
            if self.path.startswith("/b.html"):  # a page that takes a moment, as Gmail's popout: the new tab is blank meanwhile
                threading.Event().wait(opts.b_delay)
            super().do_GET()

    servers = []
    for _ in range(2):  # A and B on one site; C on another port, another site's renderer
        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), functools.partial(Handler, directory=root))
        threading.Thread(target=server.serve_forever, daemon=True).start()
        servers.append(server.server_address[1])
    return f"http://127.0.0.1:{servers[0]}/a.html", f"http://localhost:{servers[1]}/c.html"


def popup_round(name, modifiers, tab_a, before):
    """A real click (with `modifiers`) on A's button opens B (window.open, same site, with opener); Cmd-W closes it
    while its pagehide holds the shared renderer. The click's point comes from the page's own screen place, which can
    lag a window move: up to 3 clicks, and no Cmd-W unless B shows (it would close A)."""
    what = f"{name}: " if name != "popup" else ""
    js("(() => { window.__vis.length = 0; return true })()", tab_a)
    before_ids = {t.get("id") for t in tabs()}
    tab_b = None
    for attempt in range(3):
        real_click_element("open", modifiers)
        tab_b = until(lambda: new_tab(before_ids, tabs()), 3)
        if tab_b:
            break
    opened = bool(tab_b) and show_popup(POPUP_CALLS, tab_b)  # a Cmd-click may open B behind A
    check(opened, f"{what}the popup page B opens and shows as a tab")
    if opened:
        check(js("window.opener ? 'yes' : 'no'", tab_b) == "yes", f"{what}page B keeps its opener (as Gmail's popout)")
        until(lambda: None, 1.5)  # the person reads B for a moment
        mark(f"{name} closed with Cmd-W")
        close_shown_popup(tab_b, what)
        check(bool(until(lambda: title() == "page-a", 20)), f"{what}Cmd-W closes B and page A shows again")
        until(lambda: None, 2.5)  # a reload would land in this time
        same_document(before, read_a(tab_a), f"{name} closed with Cmd-W")
    safe_print(f"{name}: page A's visibility", js("JSON.stringify(window.__vis)", tab_a), flush=True)


def video_round(name, close_after, tab_a, before, pressure_notice):
    """The video's path: the Mac at memory pressure warning (the app's own level, and Chromium's moderate notice, which
    the kernel's warning gave it), a real Cmd-click on A's button opens B, and Cmd-W closes B `close_after` s after its
    tab shows, while B still loads (it answers after --b-delay s), as Lawrence closed Gmail's popout."""
    what = f"{name}: "
    rpc("debug.hibernation.pressure", {"level": "warning"})
    js("(() => { window.__vis.length = 0; return true })()", tab_a)
    before_ids = {t.get("id") for t in tabs()}
    tab_b = None
    for attempt in range(3):
        real_click_element("open", ["cmd"])
        tab_b = until(lambda: new_tab(before_ids, tabs()), 3)
        if tab_b:
            break
    check(bool(tab_b), f"{what}the popup's tab opens")
    if tab_b and check(show_popup(POPUP_CALLS, tab_b), f"{what}the pane shows the popup's tab B"):  # it may open behind A
        pressure_notice("moderate")  # A is hidden now
        until(lambda: None, close_after)
        safe_print(f"{name}: closing B while it shows {js('document.title', tab_b)!r}", flush=True)
        mark(f"{name} closed with Cmd-W {close_after:g} s after it opened")
        close_shown_popup(tab_b, what)
        check(bool(until(lambda: title() == "page-a", 20)), f"{what}Cmd-W closes B and page A shows again")
        until(lambda: None, 3.0)  # a reload would land in this time
        left = [(t.get("title"), t.get("url"), t.get("id")) for t in tabs() if "/b.html" in str(t.get("url"))]
        # A tab Cmd-W closed must stay closed: a page B left behind takes A's pane back (the video's second close:
        # Gmail blank, then the popout's frame in Gmail's place).
        check(not left, f"{what}the closed tab B is gone (left: {left})")
        check(title() == "page-a", f"{what}page A still shows 3 s after the close ({title()!r})")
        with open(os.path.join(opts.out, f"journal-{name}.json"), "w") as f:
            json.dump(rpc("debug.journal", {"last": 400}), f, indent=1)
        # Chromium's window requests (one Cmd-click once made two strip tabs: the popup and a tab with no page).
        with open(os.path.join(opts.out, f"cef-{name}.json"), "w") as f:
            json.dump(rpc("debug.cef", {}), f, indent=1)
        strip = [t.get("id") for t in tabs()]
        safe_print(f"{name}: tabs after the close {strip}", flush=True)
        for _, _, tab in left:  # the next steps need A alone
            rpc("browser.page.close", {"tab": tab})
        same_document(before, read_a(tab_a), f"{name}: closed while loading")
    rpc("debug.hibernation.pressure", {"level": "normal"})
    safe_print(f"{name}: page A's visibility", js("JSON.stringify(window.__vis)", tab_a), flush=True)


FILM, MARKS = None, []


def region_frames(film, rect, screen_points):
    """Each frame of `film` as (seconds, 16x16 RGB bytes of `rect` (x, y, w, h in screen points))."""
    info = json.loads(subprocess.run(["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries",
                                      "stream=width:frame=pts_time", "-of", "json", film],
                                     capture_output=True, text=True).stdout)
    scale = info["streams"][0]["width"] / screen_points[0]
    x, y, w, h = (int(v * scale) for v in rect)
    raw = subprocess.run(["ffmpeg", "-v", "error", "-i", film, "-fps_mode", "passthrough", "-vf",
                          f"crop={w}:{h}:{x}:{y},scale=16:16", "-f", "rawvideo", "-pix_fmt", "rgb24", "-"],
                         capture_output=True).stdout
    times = [float(f["pts_time"]) for f in info.get("frames") or [] if "pts_time" in f]
    size = 16 * 16 * 3
    return [(times[i] if i < len(times) else 0.0, raw[i * size:(i + 1) * size]) for i in range(len(raw) // size)]


def flat(pixels):
    """True for a near-uniform patch: an empty page area (white, gray, the pane's ground), not a page's content."""
    channels = [pixels[i::3] for i in range(3)]
    return all(max(c) - min(c) < 12 for c in channels)


def gmail_popouts(name, site_title):
    """Lawrence's video: a real Cmd-click on a mail in the inbox opens its popout tab, and Cmd-W closes it about 1 s,
    then about 0.2 s after it opens (still loading), with Chromium told of moderate memory pressure (the Mac was at
    warning). Gmail's own tab must come back with its page: no blank (`flat` frames), no reload."""
    js("(() => { window.__mark = Math.random().toString(36).slice(2); return true })()")
    for close_after in (1.0, 0.2):
        rect = js("(() => { const r = document.querySelector('tr.zA'); if (!r) return ''; const b = r.getBoundingClientRect();"
                  " return JSON.stringify({x: b.x + b.width * 0.45, y: b.y + b.height / 2}) })()")
        if not check(bool(rect), f"{name}: the inbox has a mail row to Cmd-click"):
            return
        r = json.loads(rect)
        ox, oy = page_origin()
        before_ids = {t.get("id") for t in tabs()}
        front_window()
        cua("click", {"x": round((ox + r["x"]) * SCALE), "y": round((oy + r["y"]) * SCALE), "scope": "desktop",
                      "modifier": ["cmd"]})
        popout = until(lambda: new_tab(before_ids, tabs()), 8)
        if not check(bool(popout), f"{name}: Cmd-click opens the mail's popout tab"):
            continue
        if not check(show_popup(POPUP_CALLS, popout), f"{name}: the pane shows the popout's tab"):  # it may open behind Gmail
            continue
        page = cmux_page_browser()
        if page is not None:
            rpc("debug.cef_page_devtools", {"browser": page, "method": "Memory.simulatePressureNotification",
                                            "params": {"level": "moderate"}})
        until(lambda: None, close_after)
        mark(f"{name}: popout closed with Cmd-W {close_after:g} s after it opened")
        if not close_shown_popup(popout, f"{name}: "):
            continue
        until(lambda: None, 3.0)
        check(title() == site_title, f"{name}: Cmd-W {close_after:g} s after the popout opened shows Gmail again ({title()!r})")
        left = [t.get("url") for t in tabs() if "popout" in str(t.get("url"))]
        check(not left, f"{name}: the closed popout tab is gone ({left})")
        check(bool(js("window.__mark")), f"{name}: Gmail keeps its document after the popout closed {close_after:g} s after opening")


def cmux_page_browser():
    pages = (rpc("debug.cef_pages") or {}).get("pages") or []
    return next((p["browser"] for p in pages if str(p.get("origin", "")).startswith("cmux-page://")), None)


def site_round(url):
    """A real page: it loads, then Cmd-T + Cmd-W and a switch to another tab and back, twice, on film. Each return
    must show the page's content again with no blank (a near-uniform page area) of 100 ms or more."""
    global FILM
    MARKS.clear()
    name = url.split("//", 1)[-1].split("/", 1)[0].split("?")[0].split("#")[0]
    rpc("action.run", {"action": "openBrowser.chromium", "args": {"url": url}, "focus": True})
    # The open can leave the page a background tab (an action run is no person's click): walk to it.
    shown = lambda: js("location.host") == name
    for _ in range(6):
        if until(shown, 10):
            break
        key("]", ["command", "shift"])
    if not check(bool(until(shown, 5)), f"{name}: the page's tab shows (else nothing below is about it)"):
        return
    until(lambda: js("document.readyState") == "complete", 60)
    until(lambda: None, 6.0)  # its late scripts and images
    site_title = title()
    geo = js("JSON.stringify([window.screenX, window.screenY, window.outerHeight - window.innerHeight, "
             "window.innerWidth, window.innerHeight])")
    x, y, top, width, height = json.loads(geo)
    rect = (x + width * 0.1, y + top + height * 0.1, width * 0.8, height * 0.8)
    check(front_window(), f"{name}: the app's window is in front")
    FILM = DisplayFilm(os.path.join(opts.out, f"film-{name}"))
    FILM.start()
    until(lambda: None, 1.0)
    for round_ in range(2):
        key("t", ["command"])
        until(lambda: None, 1.5)
        mark(f"{name}: new tab closed with Cmd-W ({round_ + 1})")
        key("w", ["command"])
        until(lambda: None, 3.0)
        check(title() == site_title, f"{name}: Cmd-W shows the page's tab again ({title()!r}; a blank read without it "
              "is no evidence)")
        rpc("action.run", {"action": "openBrowser.chromium", "args": {"url": "about:blank"}, "focus": True}) if round_ == 0 \
            else key("]", ["command", "shift"])
        until(lambda: None, 1.5)
        mark(f"{name}: tab switch back ({round_ + 1})")
        key("[", ["command", "shift"])
        until(lambda: None, 3.0)
        check(title() == site_title, f"{name}: Cmd-Shift-[ shows the page's tab again ({title()!r})")
    if name == "mail.google.com":
        gmail_popouts(name, site_title)
    # The blank tab of the switch goes, so the next site's open lands next to its own tab only.
    key("]", ["command", "shift"])
    if until(lambda: js("location.href") == "about:blank", 5):
        key("w", ["command"])
    path = FILM.stop()
    FILM = None
    if not path:
        return check(False, f"{name}: the film is written")
    import shutil
    shutil.copy(path, os.path.join(opts.out, f"{name}.mp4"))
    size = cua("get_screen_size", {})
    frames = region_frames(path, rect, (size.get("width") or 1512, size.get("height") or 982))
    lines = []
    for at, label in MARKS:
        after = [(t, flat(px)) for t, px in frames if at - 0.05 <= t <= at + 3]
        blank, start = 0.0, None
        for i, (t, is_flat) in enumerate(after):
            if is_flat and start is None:
                start = t
            if not is_flat and start is not None:
                blank = max(blank, t - start)
                start = None
        if start is not None:
            blank = max(blank, at + 3 - start)
        lines.append(f"{label}: longest blank {blank * 1000:.0f} ms")
        check(blank < 0.1, f"{label}: the page shows again with no blank of 100 ms or more ({blank * 1000:.0f} ms)")
    with open(os.path.join(opts.out, f"{name}-returns.txt"), "w") as f:
        f.write("\n".join(lines) + "\n")
        for t, px in frames:
            f.write(f"{t * 1000:8.0f} ms  {'flat' if flat(px) else 'page'}\n")


def mark(label):
    """A return to page A, at its time on the film."""
    if FILM:
        MARKS.append((time.monotonic() - FILM.started, label))


def check_film(point):
    """Reads page A's pane in each frame of the run's film and fails on a blank of 100 ms or more after any return
    to A (a mark), up to 3 s after it."""
    path = FILM.stop()
    check(bool(path), "the film is written")
    if not path:
        return
    import shutil
    shutil.copy(path, os.path.join(opts.out, "returns.mp4"))
    size = cua("get_screen_size", {})
    frames = read_film(path, point, (size.get("width") or 0, size.get("height") or 0))
    runs = blank_runs(frames)
    with open(os.path.join(opts.out, "returns-frames.txt"), "w") as f:
        f.write(f"# page A's pane at {point} pt; A, B, C = that page, - = neither (blank); > = a return to A\n")
        rows = [(at, f"{page}  #%02x%02x%02x" % rgb) for at, page, rgb in frames] + [(at, f">  {label}") for at, label in MARKS]
        for at, text in sorted(rows):
            f.write(f"{at * 1000:8.0f} ms  {text}\n")
    print(f"film: {len(frames)} frames: {''.join(page for _, page, _ in frames)}", flush=True)
    check("A" in "".join(p for _, p, _ in frames), "the film shows page A in A's pane")
    for at, label in MARKS:
        blanks = [r for r in runs if at - 0.05 <= r[0] <= at + 3 and r[1] >= 0.1 and r[3] == "A"]
        for start, seconds, came_from, went_to in blanks:
            print(f"  {label}: A's pane blank at {(start - at) * 1000:+.0f} ms for {seconds * 1000:.0f} ms", flush=True)
        check(not blanks, f"{label}: A's pane shows A again with no blank of 100 ms or more "
              f"({', '.join(f'{r[1] * 1000:.0f} ms' for r in blanks) or 'none'})")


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
    # No Meet Chief card: on a first run it can come up over the window and take the click meant for page A.
    "CMUX_NEXT_SKIP_ONBOARDING": "1",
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

    def trim_notice(level=TRIM_LEVEL, settle=3.0):
        """The hidden-page trim's notice, through a cmux page (the trim sends it through a hidden chat page)."""
        page = cmux_page()
        if page is None:
            print("note: no cmux page to send the trim's notice through", flush=True)
            return False
        safe_print("pressure notice", level, rpc("debug.cef_page_devtools", {"browser": page, "method": "Memory.simulatePressureNotification",
                                                                  "params": {"level": level}}), flush=True)
        until(lambda: None, settle)  # Chromium's discard runs after the notice, on its own task
        return True

    if opts.close_repeat:
        for i in range(opts.close_repeat):
            for delay in (0.05, 0.2, 0.5):
                video_round(f"fast-close {i + 1} after {delay:g} s", delay, tab_a, before, lambda level: trim_notice(level, settle=0.0))
        safe_print(f"{len(failures)} failure(s); artifacts in {opts.out}", flush=True)
        raise SystemExit(1 if failures else 0)

    if opts.site:
        for url in opts.site:
            site_round(url)
        safe_print(f"{len(failures)} failure(s); artifacts in {opts.out}", flush=True)
        raise SystemExit(1 if failures else 0)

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
        safe_print(f"{len(failures)} failure(s); artifacts in {opts.out}", flush=True)
        raise SystemExit(1 if failures else 0)

    point = pane_point() if opts.record else None
    if opts.record:
        check(front_window(), "the app's window is in front of every other app's (the film and the click need it)")
        FILM = DisplayFilm(os.path.join(opts.out, "film"))
        FILM.start()
        until(lambda: None, 1.0)  # A on film first

    # 1. popup: window.open from a real click, then Cmd-W; again with Cmd held (Lawrence's Cmd-click in Gmail).
    for name, modifiers in (("popup", []), ("popup-cmd", ["cmd"])):
        popup_round(name, modifiers, tab_a, before)
    # 1a. the video's path: pressure warning, Cmd-click, Cmd-W about 1 s and 0.2 s after B opens (B still loading).
    for name, close_after in (("video-1s", 1.0), ("video-0.2s", 0.2)):
        video_round(name, close_after, tab_a, before, lambda level: trim_notice(level, settle=0.0))
    # 1b. a new tab (Cmd-T, as the video's second round), then Cmd-W back to A.
    key("t", ["command"])
    check(bool(until(lambda: title() != "page-a" or len([t for t in tabs()]) > 1, 10)), "Cmd-T opens a new tab")
    until(lambda: None, 1.5)
    mark("new tab closed with Cmd-W")
    key("w", ["command"])
    check(bool(until(lambda: title() == "page-a", 20)), "Cmd-W closes the new tab and page A shows again")
    until(lambda: None, 2.5)
    same_document(before, read_a(tab_a), "new tab closed with Cmd-W")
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
        mark(f"tab switch {round_ + 1} back to A")
        key("[", ["command", "shift"])
        check(bool(until(lambda: title() == "page-a", 20)), f"switch {round_ + 1}: page A shows again")
        until(lambda: None, 2.0)
        same_document(before, read_a(tab_a), f"tab switch {round_ + 1}")

    # 3. the same switch under the app's memory pressure warning (the Mac in the video was at warning).
    safe_print("pressure", rpc("debug.hibernation.pressure", {"level": "warning"}), flush=True)
    key("]", ["command", "shift"])
    check(bool(until(lambda: title() == "page-c", 30)), "under pressure: page C shows")
    until(lambda: None, 3.0)
    mark("back to A under memory pressure warning")
    key("[", ["command", "shift"])
    check(bool(until(lambda: title() == "page-a", 20)), "under pressure: page A shows again")
    until(lambda: None, 2.0)
    same_document(before, read_a(tab_a), "tab switch under memory pressure warning")
    rpc("debug.hibernation.pressure", {"level": "normal"})

    # 4. the hidden-page trim's notice while A is hidden (browser-process wide, as the trim sends it).
    key("]", ["command", "shift"])
    check(bool(until(lambda: title() == "page-c", 30)), "trim: page C shows")
    if trim_notice():
        mark("back to A after the hidden-page trim's notice")
        key("[", ["command", "shift"])
        check(bool(until(lambda: title() == "page-a", 20)), "trim: page A shows again")
        until(lambda: None, 2.0)
        same_document(before, read_a(tab_a), "a recently shown tab after the hidden-page trim's notice")
    with open(os.path.join(opts.out, "crashes.json"), "w") as f:
        json.dump(rpc("debug.crashes"), f, indent=1)
    if FILM:
        check_film(point)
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
