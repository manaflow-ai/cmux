#!/usr/bin/env python3
"""Real Shift-drags of links out of a cmux browser page (Lawrence 2026-12-03: "if i drag a chrome link, i want to
be able to hold shift to then open it as a split. and show a liquid glass toast ... idk if this will interfere with
any websites tho?").

  nx-remote --needs input --input-reason "real CGEvent link drags with Shift out of a cmux browser page" \
    --input-minutes 20 --app-from-fleet cmux --tag T --ref SHA -- \
    python3 scripts/cmux-next/link-shift-drag-live.py --app "$NX_APP" --out "$NX_ARTIFACTS/drag"

Launches the tagged app (automation socket, no activation), and per case makes a fresh workspace with a browser pane
that shows a local test page and a terminal pane beside it, then drags with real CGEvents at the HID tap (the page
starts a native drag session from its own link, as a person's drag does). The test page logs every drag event it sees
(dragstart, drag, dragenter, dragover, dragleave, drop, dragend, with shiftKey and the target id) into the DOM, read
back with `browser.page.eval`. Per case it records: the page's event log, the layout's drop highlight and the drag
hint (`debug.drop_highlight` report's `link`, new builds) while the pointer holds, a window snapshot then, and the panes and browser tabs
after the drop. Writes OUT/result.json, OUT/<case>-hold.png. `--clip` records the screen (screencapture -v) of the
cases named in `--clip-cases`.

Exit 0 when every case's expectation holds (`--expect after`), or always 0 with `--expect none` (a before run that
only records what today's build does).
"""
import argparse, ctypes, ctypes.util, http.server, json, os, socket, subprocess, sys, threading, time, uuid

parser = argparse.ArgumentParser()
parser.add_argument("--app", required=True)
parser.add_argument("--out", required=True)
parser.add_argument("--only", default="", help="comma-separated case names (default: all)")
parser.add_argument("--expect", default="after", choices=["after", "none"])
parser.add_argument("--clip", action="store_true")
parser.add_argument("--clip-cases", default="shift-terminal-right-edge,shift-window-right-edge")
parser.add_argument("--sites", action="store_true", help="drag on real public sites instead of the test page")
opts = parser.parse_args()
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from bench_launch import require_no_person_mac  # noqa: E402
require_no_person_mac("link-shift-drag-live")  # it posts real input (CGEventPost): never on a person's Mac
from tag_teardown import TagTeardown  # noqa: E402
os.makedirs(opts.out, exist_ok=True)

APP = opts.app
TAG = os.environ.get("NX_APP_TAG") or os.path.basename(APP).removesuffix(".app").split(" ")[-1]
SOCK = f"/tmp/cmux-debug-{TAG}.sock"
HOME = os.environ["HOME"]
CUA = os.path.expanduser("~/.local/bin/cua-driver")
APP_FRAME = (40, 40, 1300, 820)
R = {"tag": TAG, "cases": {}, "setup": {}, "failures": []}


def say(*parts):
    print(*parts, flush=True)


def save():
    with open(os.path.join(opts.out, "result.json"), "w") as f:
        json.dump(R, f, indent=1, default=str)


def rpc(method, params=None, timeout=30):
    try:
        c = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM); c.settimeout(timeout); c.connect(SOCK)
        c.sendall((json.dumps({"id": 1, "method": method, "params": params or {}}) + "\n").encode())
        buf = b""
        while not buf.endswith(b"\n"):
            ch = c.recv(1 << 22)
            if not ch:
                break
            buf += ch
        c.close()
        reply = json.loads(buf)
        return reply.get("result") if reply.get("ok", True) and "result" in reply else reply
    except (OSError, ValueError) as error:
        return {"error": str(error)}


def until(fn, seconds, step=0.2):
    end = time.time() + seconds
    value = fn()
    while not value and time.time() < end:
        time.sleep(step)  # harness wait for another process, not app code
        value = fn()
    return value


def cua(tool, args, timeout=60):
    try:
        p = subprocess.run([CUA, "call", tool, json.dumps(args)], capture_output=True, text=True, timeout=timeout)
        return json.loads(p.stdout)
    except (subprocess.TimeoutExpired, ValueError) as error:
        return {"error": str(error)}


# --- the test page ---
PAGE = """<!doctype html><html><head><title>drag probe</title><style>
body{font:15px -apple-system;margin:0;padding:24px;background:#fff;color:#111}
a,div,img,span{display:block;margin:14px 0}
#zone{height:110px;border:2px dashed #888;display:flex;align-items:center;justify-content:center}
#custom,#lib{width:220px;padding:10px;background:#ddeeff}
pre#log{display:none}
</style></head><body>
<a id="link" href="/target?case=link">Plain link: drag me</a>
<a id="blocked" href="/target?case=blocked">Link whose dragstart is cancelled</a>
<div id="custom" draggable="true">Draggable div with custom data</div>
<div id="lib">Pointer-events drag library card</div>
<img id="pic" width="120" height="60" alt="pic" draggable="true" src="data:image/svg+xml;utf8,<svg xmlns='http://www.w3.org/2000/svg' width='120' height='60'><rect width='120' height='60' fill='%23c33'/></svg>">
<span id="text">some plain words to select</span>
<span id="urltext">https://example.com/selected-url</span>
<div id="zone">page drop zone (handles drops)</div>
<ul id="sortable"><li id="sortA">Sortable row A</li><li id="sortB">Sortable row B</li></ul>
<a id="pdnd" href="/target?case=pdnd" style="width:220px;padding:10px;background:#efe">Card link with a drag library</a>
<pre id="log"></pre>
<script>
const log = document.getElementById('log');
const rec = (e) => {
  const t = e.target && e.target.id ? e.target.id : (e.target && e.target.nodeName) || '';
  const types = e.dataTransfer ? Array.from(e.dataTransfer.types || []).join('|') : '';
  log.textContent += JSON.stringify({t: e.type, s: e.shiftKey, id: t, ty: types, x: e.clientX, y: e.clientY}) + '\\n';
};
for (const name of ['dragstart','dragend','dragenter','dragleave','drop','drag','dragover']) window.addEventListener(name, rec, true);
window.addEventListener('mousemove', (e) => { document.body.dataset.mx = e.clientX; document.body.dataset.my = e.clientY; document.body.dataset.sx = e.screenX; document.body.dataset.sy = e.screenY; }, true);
document.getElementById('blocked').addEventListener('dragstart', (e) => e.preventDefault());
document.getElementById('custom').addEventListener('dragstart', (e) => { e.dataTransfer.setData('application/x-probe', 'card-7'); e.dataTransfer.setData('text/plain', 'card-7'); });
const zone = document.getElementById('zone');
zone.addEventListener('dragover', (e) => e.preventDefault());
zone.addEventListener('drop', (e) => { e.preventDefault(); zone.dataset.dropped = (zone.dataset.dropped || '') + e.dataTransfer.getData('text/uri-list') + ';'; });
const lib = document.getElementById('lib'); let held = null;
lib.addEventListener('pointerdown', (e) => { held = [e.clientX, e.clientY]; lib.setPointerCapture(e.pointerId); e.preventDefault(); });
lib.addEventListener('pointermove', (e) => { if (held) lib.style.transform = `translate(${e.clientX - held[0]}px, ${e.clientY - held[1]}px)`; });
lib.addEventListener('pointerup', () => { held = null; lib.dataset.moved = lib.style.transform; lib.style.transform = ''; });
</script>
<script type="module">
// Real drag libraries, as sites ship them: SortableJS (native drag, text/plain) and Atlassian's pragmatic drag and
// drop (native drag with its own data type; Trello, Jira and Confluence boards), on a card that is a link.
try {
  const {default: Sortable} = await import('https://esm.sh/sortablejs@1.15.6');
  Sortable.create(document.getElementById('sortable'), {forceFallback: false});
  document.body.dataset.sortable = 'ready';
} catch (e) { document.body.dataset.sortable = 'failed ' + e; }
try {
  const {draggable} = await import('https://esm.sh/@atlaskit/pragmatic-drag-and-drop@1.7.4/element/adapter');
  draggable({element: document.getElementById('pdnd'), getInitialData: () => ({card: 7})});
  document.body.dataset.pdnd = 'ready';
} catch (e) { document.body.dataset.pdnd = 'failed ' + e; }
</script></body></html>"""


class Page(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = (PAGE if self.path.startswith("/page") else f"<!doctype html><title>target {self.path}</title><p>{self.path}</p>").encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/html")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


http.server.HTTPServer.server_bind = lambda s: (http.server.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", "127.0.0.1"), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind
server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Page)
threading.Thread(target=server.serve_forever, daemon=True).start()
BASE = f"http://127.0.0.1:{server.server_address[1]}"

# --- CoreGraphics input (the SSH session has the Accessibility grant) ---
cg = ctypes.cdll.LoadLibrary(ctypes.util.find_library("CoreGraphics"))


class P(ctypes.Structure):
    _fields_ = [("x", ctypes.c_double), ("y", ctypes.c_double)]


cg.CGEventCreateMouseEvent.restype = ctypes.c_void_p
cg.CGEventCreateMouseEvent.argtypes = [ctypes.c_void_p, ctypes.c_uint32, P, ctypes.c_uint32]
cg.CGEventCreateKeyboardEvent.restype = ctypes.c_void_p
cg.CGEventCreateKeyboardEvent.argtypes = [ctypes.c_void_p, ctypes.c_uint16, ctypes.c_bool]
cg.CGEventSetFlags.argtypes = [ctypes.c_void_p, ctypes.c_uint64]
cg.CGEventPost.argtypes = [ctypes.c_uint32, ctypes.c_void_p]
cg.CFRelease.argtypes = [ctypes.c_void_p]
cg.CGEventSetIntegerValueField.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.c_int64]
SHIFT_FLAG, SHIFT_KEY, ESC_KEY = 0x20000, 56, 53
FLAGS = [0]


def mouse(kind, x, y):
    e = cg.CGEventCreateMouseEvent(None, kind, P(x, y), 0)
    if kind in (1, 2, 6):
        cg.CGEventSetIntegerValueField(e, 1, 1)  # kCGMouseEventClickState: a single press
    if FLAGS[0]:
        cg.CGEventSetFlags(e, FLAGS[0])
    cg.CGEventPost(0, e)
    cg.CFRelease(e)


def key_event(code, down, flags):
    e = cg.CGEventCreateKeyboardEvent(None, code, down)
    cg.CGEventSetFlags(e, flags)
    cg.CGEventPost(0, e)
    cg.CFRelease(e)


def shift(down):
    FLAGS[0] = SHIFT_FLAG if down else 0
    key_event(SHIFT_KEY, down, FLAGS[0])
    time.sleep(0.06)  # sleep-ok: a person's key press is an event stream with this interval


def escape():
    key_event(ESC_KEY, True, FLAGS[0]); time.sleep(0.04)  # sleep-ok: real key press duration
    key_event(ESC_KEY, False, FLAGS[0]); time.sleep(0.1)  # sleep-ok: gap after the key


def glide(a, b, steps, dt=0.02):
    for i in range(1, steps + 1):
        t = i / steps
        mouse(6, a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t); time.sleep(dt)  # sleep-ok: real drag cadence


def jiggle(p, n=6):
    for i in range(n):
        mouse(6, p[0] + (i % 2), p[1]); time.sleep(0.06)  # sleep-ok: small moves while held: draggingUpdated


def press_drag(src, waypoints, during=None, release=True):
    """Real drag: rest, press and hold on `src`, a few small moves (the page starts its drag session), then each
    waypoint (point, action) in turn; `during` runs at the last waypoint (the hold snapshot), then the release."""
    mouse(5, *src); time.sleep(0.15)  # sleep-ok: pointer rests on the source before the press
    mouse(1, *src); time.sleep(0.25)  # sleep-ok: press and hold: the gesture itself
    for i in range(1, 6):
        mouse(6, src[0] + i * 2, src[1] + i); time.sleep(0.03)  # sleep-ok: past the drag slop, real cadence
    at = (src[0] + 10, src[1] + 5)
    for point, action in waypoints:
        glide(at, point, 24)
        at = point
        if action:
            action()
        jiggle(at)
    held = during() if during else None
    jiggle(at, 3)
    if release:
        mouse(2, *at)
    time.sleep(0.4)  # sleep-ok: the drop's work lands before the next read (read below with until())
    if FLAGS[0]:
        shift(False)
    mouse(5, at[0] + 3, at[1] + 3)  # a move after the drop, as a person's hand does
    return held


# --- app state ---
def window_bounds():
    found = cua("list_windows", {})
    rows = found.get("windows") or (found.get("structuredContent") or {}).get("windows") or []
    mine = [w for w in rows if (w.get("app_name") or "").endswith(TAG) and w.get("is_on_screen") and (w.get("bounds") or {}).get("width", 0) > 400]
    # The main window is the largest (the app may show a smaller window too: a sign-in or a what's-new card).
    mine.sort(key=lambda w: -(w["bounds"].get("width", 0) * w["bounds"].get("height", 0)))
    return mine[0]["bounds"] if mine else None


def box(r):
    """`debug.pane_chrome`'s rects are [x, y, width, height] (window points, top-left origin)."""
    return {"x": r[0], "y": r[1], "width": r[2], "height": r[3]} if isinstance(r, list) else r


def panes():
    reply = rpc("debug.pane_chrome") or {}
    windows = reply.get("windows") or []
    found = windows[0].get("panes") or [] if windows else []
    return [dict(p, **{k: box(p[k]) for k in ("cell", "border", "strip") if p.get(k) is not None}) for p in found]


def tabs():
    return rpc("browser.page.tabs", {"all": True}).get("tabs") or []


def page_eval(tab, script):
    return (rpc("browser.page.eval", {"tab": tab, "script": script}, timeout=20) or {}).get("value")


def shot(name):
    return rpc("debug.window_snapshot", {"kind": "main", "path": os.path.join(opts.out, f"{name}.png")}, timeout=20)


def hold_state():
    report = rpc("debug.drop_highlight", {"report": True}) or {}
    return {"highlight": report, "hint": report.get("link") if isinstance(report, dict) else None}


def new_workspace():
    """A fresh workspace at the top of the sidebar (one terminal pane), shown."""
    before = {p.get("pane") for p in panes()}
    made = rpc("action.run", {"action": "workspace.newAtTop", "args": {}, "focus": True, "origin": "script"}, 60)
    until(lambda: len(panes()) == 1 and {p.get("pane") for p in panes()} != before, 15)
    return made


def setup_case(url=None):
    """A fresh workspace: its terminal pane and the test page (or `url`) in a browser split beside it."""
    made = new_workspace()
    opened = rpc("browser.open_split", {"url": url or BASE + "/page", "focus": True, "idempotency_key": f"mutation_{uuid.uuid4().hex}"}, 40)
    tab = opened.get("tab_id") if isinstance(opened, dict) else None
    # A new workspace's one pane takes the page as a tab: split a terminal off to its right.
    if len(panes()) < 2:
        rpc("action.run", {"action": "splitRight", "wait": True, "focus": False, "origin": "script",
                           "idempotency_key": f"mutation_{uuid.uuid4().hex}"}, 60)
    until(lambda: len(panes()) >= 2, 15)
    if not url:
        until(lambda: page_eval(tab, "document.readyState") == "complete" and page_eval(tab, "!!document.getElementById('link')"), 30)
        until(lambda: page_eval(tab, "!!(document.body.dataset.sortable && document.body.dataset.pdnd)"), 20)
    time.sleep(0.8)  # sleep-ok: the split's spring lands (pane frames read next)
    return {"workspace": made, "opened": opened, "tab": tab}


def screen_panes():
    b = window_bounds()
    if not b:
        return None, []
    to_screen = lambda r: {"x": b["x"] + r["x"], "y": b["y"] + r["y"], "w": r["width"], "h": r["height"]}
    cells = [dict(p, cellS=to_screen(p["cell"]), borderS=to_screen(p["border"]), stripS=to_screen(p["strip"])) for p in panes()]
    return b, sorted(cells, key=lambda p: p["cellS"]["x"])


CALIB = []


def calibrate(tab, cells, mx_script):
    """Which pane shows the page, and the page's client-to-screen offset: the real pointer moves over each pane's
    middle and the page reports clientX/Y when it is over the page."""
    CALIB.clear()
    for index, cell in enumerate(cells):
        c = cell["borderS"]
        probe = (c["x"] + c["w"] * 0.5, c["y"] + c["h"] * 0.6)
        page_eval(tab, mx_script[1])
        mouse(5, *probe); time.sleep(0.15); mouse(5, probe[0] + 1, probe[1]); time.sleep(0.25)  # sleep-ok: real moves
        mx = page_eval(tab, mx_script[0])
        CALIB.append({"pane": cell.get("pane"), "probe": probe, "mx": mx})
        if mx and mx[0] is not None:
            return index, (probe[0] + 1 - mx[0], probe[1] - mx[1])
    return None, None


TEST_PAGE_MX = ("document.body.dataset.mx === undefined ? null : [+document.body.dataset.mx, +document.body.dataset.my]",
                "delete document.body.dataset.mx; delete document.body.dataset.my; 1")


def geometry(tab):
    """Screen points (top-left origin) of the page's elements and of the panes."""
    b, cells = screen_panes()
    if not b or len(cells) < 2:
        return None
    page_index, off = calibrate(tab, cells, TEST_PAGE_MX)
    if page_index is None:
        return None
    rects = page_eval(tab, "Object.fromEntries(['link','blocked','custom','lib','pic','text','urltext','zone','sortA','pdnd'].map(i => {"
                           "const r = document.getElementById(i).getBoundingClientRect(); return [i, [r.left + (i === 'zone' ? r.width / 2 : 8), r.top + r.height / 2, r.width]]; }))") or {}
    el = {k: (v[0] + off[0], v[1] + off[1]) for k, v in rects.items()}
    others = [c for i, c in enumerate(cells) if i != page_index]
    return {"bounds": b, "panes": cells, "page": cells[page_index], "terminal": others[0], "off": off, "el": el}


def reset_log(tab):
    page_eval(tab, "document.getElementById('log').textContent = ''; document.getElementById('zone').dataset.dropped = ''; 1")


def page_log(tab):
    text = page_eval(tab, "document.getElementById('log').textContent") or ""
    rows = [json.loads(line) for line in text.splitlines() if line.strip()]
    # One row per change of (event, shift, target): the drag and dragover repeats vary with timing only.
    sig = []
    for r in rows:
        key = (r["t"], r["s"], r["id"])
        if not sig or sig[-1] != key:
            sig.append(key)
    return {"count": len(rows), "signature": [list(k) for k in sig],
            "zone_dropped": page_eval(tab, "document.getElementById('zone').dataset.dropped || ''"),
            "lib_moved": page_eval(tab, "document.getElementById('lib').dataset.moved || ''")}


def triple_click(p):
    """A real triple click: it selects the paragraph under `p` as a person does (a script's selection gave Chromium
    no text drag: 2026-12-04 runs, the URL and text selection cases logged no page event)."""
    mouse(5, *p)
    for n in (1, 2, 3):
        for kind in (1, 2):
            e = cg.CGEventCreateMouseEvent(None, kind, P(*p), 0)
            cg.CGEventSetIntegerValueField(e, 1, n)  # kCGMouseEventClickState
            cg.CGEventPost(0, e)
            cg.CFRelease(e)
            time.sleep(0.03)  # sleep-ok: a real click's press and release
    time.sleep(0.6)  # sleep-ok: past the double-click interval, so the next press starts a drag, not a 4th click


def select(tab, element):
    page_eval(tab, f"(() => {{ const r = document.createRange(); r.selectNodeContents(document.getElementById('{element}'));"
                   " const s = getSelection(); s.removeAllRanges(); s.addRange(r); return s.toString(); }})()")


# --- cases ---
def edge(pane, side, inset=6):
    c = pane["borderS"]
    mid_y = c["y"] + c["h"] * 0.55
    return {"left": (c["x"] + inset, mid_y), "right": (c["x"] + c["w"] - inset, mid_y),
            "top": (c["x"] + c["w"] / 2, c["y"] + inset + 40), "bottom": (c["x"] + c["w"] / 2, c["y"] + c["h"] - inset),
            "center": (c["x"] + c["w"] / 2, mid_y)}[side]


def run_case(name, plan, expect):
    say("case", name)
    case = {"plan": plan, "expect": expect}
    R["cases"][name] = case
    try:
        s = setup_case()
        tab = s["tab"]
        case["setup"] = {k: s[k] for k in ("tab",)}
        case["libs"] = page_eval(tab, "[document.body.dataset.sortable, document.body.dataset.pdnd]")
        g = until(lambda: geometry(tab), 20, 0.5)
        if not g:
            case["error"] = "no geometry"
            case["diag"] = {"bounds": window_bounds(), "panes": [[p.get("pane"), p.get("cell")] for p in panes()], "calib": list(CALIB),
                            "page": page_eval(tab, "[location.href, document.readyState, document.hasFocus()]")}
            shot(f"{name}-nogeo")
            R["failures"].append(name)
            return
        case["panes_before"] = len(g["panes"])
        tabs_before = {t.get("id") for t in tabs()}
        page_pane, term_pane = g["page"], g["terminal"]
        src = g["el"][plan.get("source", "link")]
        # One click on the page's drop zone first: the app runs without activation, and the press that activates
        # its window starts no drag (2026-12-04: the first case of each run logged no page event at all).
        mouse(5, *g["el"]["zone"]); mouse(1, *g["el"]["zone"]); time.sleep(0.08)  # sleep-ok: a real click's hold
        mouse(2, *g["el"]["zone"]); time.sleep(0.3)  # sleep-ok: the activation settles before the gesture
        if plan.get("select"):
            select(tab, plan["select"])
        reset_log(tab)
        if plan.get("select"):
            triple_click(src)
        to = {"terminal": term_pane, "page": page_pane}[plan.get("pane", "terminal")]
        dest = plan.get("point") and plan["point"](g) or (edge(to, plan.get("side", "right")) if plan.get("side") != "zone" else g["el"]["zone"])
        mid = (src[0] + 60, src[1] + 40)
        waypoints = [(mid, None)]
        if plan.get("shift") == "before-dest":
            waypoints.append((dest, lambda: shift(True)))
        elif plan.get("shift") == "press-release":
            waypoints += [(dest, lambda: shift(True)), (dest, lambda: case.setdefault("mid", hold_state()) and shift(False))]
        else:
            waypoints.append((dest, None))
        if plan.get("shift") == "from-start":
            shift(True)
        clip = None
        if opts.clip and name in opts.clip_cases.split(","):
            clip = subprocess.Popen(["screencapture", "-x", "-v", "-V", "6", os.path.join(opts.out, f"{name}.mov")],
                                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            time.sleep(0.8)  # sleep-ok: the recorder's first frame lands before the gesture

        def during():
            state = hold_state()
            state["shot"] = shot(f"{name}-hold")
            if plan.get("escape"):
                escape()
            return state

        case["hold"] = press_drag(src, waypoints, during=during)
        if clip:
            clip.wait(20)
        until(lambda: len(panes()) != case["panes_before"] or None, 3)
        case["panes_after"] = len(panes())
        case["new_tabs"] = [{"id": t.get("id"), "url": t.get("url")} for t in tabs() if t.get("id") not in tabs_before]
        case["page"] = page_log(tab)
        case["after_hint"] = (rpc("debug.drop_highlight", {"report": True}) or {}).get("link")
        shot(f"{name}-after")
        if FLAGS[0]:
            shift(False)
        ok, why = expect(case)
        case["ok"], case["why"] = ok, why
        if not ok and opts.expect == "after":
            R["failures"].append(name)
        say(("PASS " if ok else "FAIL ") + name, why, json.dumps({k: case.get(k) for k in ("panes_before", "panes_after", "new_tabs")})[:400])
    except Exception as error:  # noqa: BLE001 (one case's failure must not stop the others)
        case["error"] = repr(error)
        R["failures"].append(name)
    finally:
        if FLAGS[0]:
            shift(False)
        save()


opened_link = lambda c: any("/target?case=link" in (t.get("url") or "") for t in c.get("new_tabs") or [])
opened_url = lambda part: (lambda c: any(part in (t.get("url") or "") for t in c.get("new_tabs") or []))
nothing_opened = lambda c: not c.get("new_tabs") and c.get("panes_after") == c.get("panes_before")
hint_said = lambda c: "Shift" in str(((c.get("hold") or {}).get("hint") or {}).get("hint_text") or "")


def page_saw_shift_drop(c):
    return any(k[0] == "drop" for k in (c.get("page") or {}).get("signature", [])) and "link" in (c.get("page") or {}).get("zone_dropped", "")


CASES = {
    # Without Shift: as today. The hint shows (a link drag), nothing new opens over the terminal's edge.
    "noshift-terminal-right-edge": ({"side": "right"}, lambda c: (hint_said(c) and (c["panes_after"] == c["panes_before"]), "hint shown, no split without Shift")),
    "noshift-page-zone": ({"pane": "page", "side": "zone"}, lambda c: (page_saw_shift_drop(c) and nothing_opened(c), "the page's own drop zone takes the drop")),
    # With Shift: the layout's targets.
    "shift-terminal-right-edge": ({"side": "right", "shift": "before-dest"}, lambda c: (opened_link(c) and c["panes_after"] == c["panes_before"] + 1, "split right of the terminal with the link")),
    "shift-page-left-edge": ({"pane": "page", "side": "left", "shift": "before-dest"}, lambda c: (opened_link(c) and c["panes_after"] == c["panes_before"] + 1, "split left of the page with the link")),
    "shift-window-right-edge": ({"point": lambda g: (g["panes"][-1]["cellS"]["x"] + g["panes"][-1]["cellS"]["w"] - 2, g["panes"][-1]["cellS"]["y"] + g["panes"][-1]["cellS"]["h"] * 0.5), "shift": "before-dest"},
                                lambda c: (opened_link(c) and c["panes_after"] == c["panes_before"] + 1, "the window's right edge: a split there (a new column in a columns layout)")),
    "shift-terminal-tab-bar": ({"point": lambda g: (g["terminal"]["stripS"]["x"] + g["terminal"]["stripS"]["w"] * 0.6, g["terminal"]["stripS"]["y"] + g["terminal"]["stripS"]["h"] / 2), "shift": "before-dest"},
                               lambda c: (opened_link(c) and c["panes_after"] == c["panes_before"], "new tab in the terminal's pane")),
    "shift-page-zone": ({"pane": "page", "side": "zone", "shift": "before-dest"}, lambda c: (page_saw_shift_drop(c) and nothing_opened(c), "the page keeps its own drop zone with Shift")),
    "shift-press-release": ({"side": "right", "shift": "press-release"}, lambda c: (nothing_opened(c), "Shift released before the drop: nothing opens")),
    "shift-escape": ({"side": "right", "shift": "before-dest", "escape": True}, lambda c: (nothing_opened(c), "Escape cancels")),
    # The page's own drags never get our targets.
    "shift-custom-data": ({"source": "custom", "side": "right", "shift": "before-dest"}, lambda c: (nothing_opened(c) and not hint_said(c), "custom page data: no hint, no target")),
    "shift-dragstart-cancelled": ({"source": "blocked", "side": "right", "shift": "before-dest"}, lambda c: (nothing_opened(c) and not hint_said(c), "a cancelled dragstart starts no drag")),
    "shift-pointer-library": ({"source": "lib", "side": "right", "shift": "before-dest"}, lambda c: (nothing_opened(c) and not hint_said(c), "a pointer-events card: no native drag")),
    "shift-image": ({"source": "pic", "side": "right", "shift": "before-dest"}, lambda c: (nothing_opened(c) and not hint_said(c), "an image is not a link")),
    "shift-text-selection": ({"source": "text", "select": "text", "side": "right", "shift": "before-dest"}, lambda c: (nothing_opened(c) and not hint_said(c), "plain text is not a link")),
    "shift-sortable-row": ({"source": "sortA", "side": "right", "shift": "before-dest"}, lambda c: (nothing_opened(c) and not hint_said(c), "a SortableJS row is the page's drag")),
    "shift-pdnd-card-link": ({"source": "pdnd", "side": "right", "shift": "before-dest"}, lambda c: (nothing_opened(c) and not hint_said(c), "a link card a drag library owns is the page's drag")),
    "noshift-pdnd-card-link": ({"source": "pdnd", "side": "right"}, lambda c: (nothing_opened(c) and not hint_said(c), "a link card a drag library owns: no hint")),
    "shift-url-selection": ({"source": "urltext", "select": "urltext", "side": "right", "shift": "before-dest"}, lambda c: (opened_url("example.com/selected-url")(c), "a selection that is exactly one URL opens")),
}


# --- real sites (`--sites`): public pages, no sign-in. Each drags its first `selector` element to the terminal's
# right edge, once without Shift and once with it, and records the page's drag events, the drag's types, the hint and
# what opened. "kind" says what the site's drag is: a link (the layout's Shift targets are meant to take it), the
# page's own (a library's native drag with its data, or pointer events: the targets must never show).
SITES = [
    {"name": "Google Maps (pan the map)", "url": "https://www.google.com/maps/@40.7128,-74.006,13z", "selector": "canvas, #scene", "kind": "page"},
    {"name": "Trello public board (card)", "url": "https://trello.com/b/nC8QJJoZ/trello-development-roadmap", "selector": "a[href*='/c/']", "kind": "either"},
    {"name": "GitHub Projects public roadmap (item)", "url": "https://github.com/orgs/github/projects/4247/views/1", "selector": "a[href*='/issues/']", "kind": "either"},
    {"name": "Linear changelog (link)", "url": "https://linear.app/changelog", "selector": "main a[href^='/changelog/']", "kind": "link"},
    {"name": "Notion help center (link)", "url": "https://www.notion.com/help", "selector": "main a[href^='/help/']", "kind": "link"},
    {"name": "Figma community (file card)", "url": "https://www.figma.com/community", "selector": "a[href*='/community/file/']", "kind": "either"},
    {"name": "Wikipedia (text selection)", "url": "https://en.wikipedia.org/wiki/Hyperlink", "selector": "#mw-content-text p:not(.mw-empty-elt)", "kind": "text"},
    {"name": "Google Drive, signed out (link)", "url": "https://workspace.google.com/products/drive/", "selector": "main a[href^='http']", "kind": "link"},
]
SITE_PROBE = """(() => { if (window.__probe) return 'again'; window.__probe = []; const rec = (e) => window.__probe.push([e.type, e.shiftKey,
  e.dataTransfer ? Array.from(e.dataTransfer.types || []).join('|') : '']);
  for (const n of ['dragstart','dragend','drop','dragenter']) window.addEventListener(n, rec, true);
  window.addEventListener('mousemove', (e) => { window.__mx = [e.clientX, e.clientY]; }, true); return 'ok'; })()"""


SITE_DISMISS = """(() => { const words = /^(reject all|okay, got it|got it|no thanks|dismiss|close)$/i; const done = [];
  for (const b of document.querySelectorAll('button, [role=button]')) { const t = (b.innerText || b.getAttribute('aria-label') || '').trim();
    const r = b.getBoundingClientRect(); if (words.test(t) && r.width > 0 && r.height > 0) { b.click(); done.push(t); if (done.length > 2) break; } }
  return done; })()"""
SITE_PICK = """((sel) => { const all = Array.from(document.querySelectorAll(sel)).slice(0, 40); let first = null;
  for (const e of all) { e.scrollIntoView({block: 'center'}); const r = e.getBoundingClientRect(); if (r.width < 4 || r.height < 4) continue;
    const x = r.left + Math.min(20, r.width / 2), y = r.top + r.height / 2, hit = document.elementFromPoint(x, y);
    const row = [x, y, e.tagName, e.getAttribute('href'), e.getAttribute('draggable'), !!hit && (e === hit || e.contains(hit))];
    if (row[5] && e.getAttribute('draggable') !== 'false') return row; first = first || row; }
  return first; })"""


def site_drag(site, with_shift):
    s = setup_case(site["url"])
    tab = s["tab"]
    sel = json.dumps(site["selector"])
    until(lambda: page_eval(tab, f"document.readyState === 'complete' && !!document.querySelector({sel})"), 40, 0.5)
    time.sleep(1.0)  # sleep-ok: the page settles after load (its own scripts lay out)
    row = {"with_shift": with_shift, "tab": tab, "title": page_eval(tab, "document.title")}
    page_eval(tab, SITE_PROBE)
    b, cells = screen_panes()
    if not b or len(cells) < 2:
        row["error"] = "no window or panes"
        return row
    # A consent banner or a board's welcome dialog covers the page on a first visit (2026-12-05 run: Trello's "About
    # this board", Notion's cookie card took the press): close it, then drag the first match that is on top at its point.
    row["dismissed"] = page_eval(tab, SITE_DISMISS)
    time.sleep(0.5)  # sleep-ok: the dialog's close animation ends before the element is hit-tested
    rect = page_eval(tab, f"({SITE_PICK})({sel})")
    page_index, off = calibrate(tab, cells, ("window.__mx || null", "window.__mx = null; 1"))
    if page_index is None or not rect:
        row["error"] = f"no calibration or element ({rect})"
        return row
    ps = cells
    terminal = [c for i, c in enumerate(cells) if i != page_index][0]
    if site["kind"] == "text":
        page_eval(tab, f"(() => {{ const r = document.createRange(); r.selectNodeContents(document.querySelector({sel})); getSelection().removeAllRanges(); getSelection().addRange(r); return 1; }})()")
    src = (rect[0] + off[0], rect[1] + off[1])
    row["element"] = rect[2:]  # tag, href, the draggable attribute, on top at its point
    before_panes, before_tabs = len(ps), {t.get("id") for t in tabs()}
    dest = edge(terminal, "right")
    before = rpc("debug.drop_highlight", {"report": True}) or {}
    waypoints = [((src[0] + 60, src[1] + 40), None), (dest, (lambda: shift(True)) if with_shift else None)]
    row["hold"] = press_drag(src, waypoints, during=hold_state)
    until(lambda: len(panes()) != before_panes or None, 3)
    after = rpc("debug.drop_highlight", {"report": True}) or {}
    link_before, link_after = (before.get("link") or {}), (after.get("link") or {})
    row["captures"] = (link_after.get("shift_captures") or 0) - (link_before.get("shift_captures") or 0)
    row["types"] = link_after.get("last_types")
    row["hint"] = ((row["hold"] or {}).get("hint") or {}).get("hint_text")
    row["page_events"] = page_eval(tab, "window.__probe ? window.__probe.slice(0, 12) : null")
    row["panes_added"] = len(panes()) - before_panes
    row["new_tabs"] = [t.get("url") for t in tabs() if t.get("id") not in before_tabs]
    shot(f"site-{SITES.index(site)}-{'shift' if with_shift else 'noshift'}-after")
    say(site["name"], "shift" if with_shift else "noshift", json.dumps({k: row.get(k) for k in ("element", "captures", "hint", "panes_added", "new_tabs", "page_events")})[:600])
    return row


def run_sites():
    R["sites"] = []
    for site in SITES:
        entry = {"site": site["name"], "url": site["url"], "kind": site["kind"]}
        R["sites"].append(entry)
        for with_shift in (False, True):
            try:
                entry["shift" if with_shift else "noshift"] = site_drag(site, with_shift)
            except Exception as error:  # noqa: BLE001 (one site must not stop the others)
                entry["shift" if with_shift else "noshift"] = {"error": repr(error)}
            finally:
                if FLAGS[0]:
                    shift(False)
                save()

cases = [c for c in opts.only.split(",") if c] or list(CASES)
if os.path.exists(SOCK):
    os.unlink(SOCK)
config = os.path.join(opts.out, "cmux.json")
with open(config, "w") as f:
    f.write("{}\n")
env = {"HOME": HOME, "USER": os.environ.get("USER", ""), "TMPDIR": os.environ.get("TMPDIR", "/tmp"), "SHELL": "/bin/zsh",
       "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "CMUX_NEXT_NO_ACTIVATE": "1", "CMUX_NEXT_SOCKET_MODE": "automation",
       "CMUX_NEXT_TEST_WINDOW_SCREEN": "0", "CMUX_NEXT_TEST_WINDOW_FRAME": ",".join(map(str, APP_FRAME)),
       "CMUX_NEXT_CONFIG_FILE": config, "CMUX_DEV_BACKEND_MODE": "local", "ACPMUX_AGENT_LAUNCH": "deny", "NX_REMOTE": "1"}
teardown = TagTeardown(APP)
teardown.install()
proc = subprocess.Popen([os.path.join(APP, "Contents/MacOS/cmux DEV")], env=env, cwd=opts.out, stdin=subprocess.DEVNULL,
                        stdout=open(os.path.join(opts.out, "app.log"), "a"), stderr=subprocess.STDOUT, start_new_session=True)
code = 1
try:
    R["setup"]["up"] = bool(until(lambda: os.path.exists(SOCK) and "error" not in (rpc("debug.focus") or {"error": 1}), 180, 0.5))
    rpc("debug.appearance", {"mode": "light"})
    R["setup"]["base"] = BASE
    if opts.sites:
        run_sites()
    else:
        for name in cases:
            plan, expect = CASES[name]
            run_case(name, plan, expect)
    code = 1 if (R["failures"] and opts.expect == "after") else 0
finally:
    save()
    try:
        rpc("action.run", {"id": "quitEndSessions"})
        proc.wait(30)
    except Exception:  # noqa: BLE001
        pass
    teardown.end()
    server.shutdown()
    say(json.dumps({"failures": R["failures"], "cases": {k: {"ok": v.get("ok"), "why": v.get("why"), "error": v.get("error")} for k, v in R["cases"].items()}}))
sys.exit(code)
