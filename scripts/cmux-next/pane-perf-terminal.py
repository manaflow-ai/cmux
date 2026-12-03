#!/usr/bin/env python3
"""Pane layout motion, measured in a real window (panes-perf, Lawrence 2026-10-21: "work purely on the panes
bonsplit + columns performance thing + animations").

Launches a tagged cmux-next app (scratch config, empty Ghostty config). For each --layouts entry (COLSxROWS
terminals, each fed --scrollback lines, optionally streaming) it times every pane action as one gesture until
the panes rest:

  split       Cmd-D on the focused pane (splitRight)
  close       closing the pane that split made (closePane)
  column      New Column (newColumn), then its close (column-close)
  zoom        Cmd-Shift-Enter (toggleSplitZoom) and back (unzoom)
  window      Window > Zoom (the titlebar double-click's resize path) and back (window-unzoom)
  drag        the first vertical divider pressed and dragged 120 pt out and back, one event per 120 Hz frame
              (not applicable to a one-column layout, 1xN: it has no vertical divider; no rows then)
  keys        a held key resize: resizePaneRight pressed 4 times at key-repeat pace (33 ms), then resizePaneLeft
              4 times (Ctrl-Cmd-Right / Left by default, through the action path, which takes the key-resize hold); 4 steps
              of 5% each way stay inside the pane minimums, so the split ends where it started
  scroll      (--browser) the page scrolled 1500 px down and back over about 1 s, one step per page animation frame
  idle        nothing for 1 s: with --browser the page keeps animating, so this is the Chromium pump at rest
  page        a browser page opening on the right (splitBrowserRight, Leo's "opening up a new thing on the
              right"), then its close (page-close)

The bench app activates and its window is key, as for a person: CMUX_NEXT_NO_ACTIVATE is removed from the bench
environment, and once the app that the bench started answers, the bench opens its bundle through LaunchServices
(`open`, which brings that running app to the front and starts no second copy, as a Dock click,
close-flash-bench.py and the film kits' `capture-host launch --activate` do), because macOS does not let an app
that a script started take the front from the app in front. Each layout reads whether the window really is key (`debug.window_list`)
when it starts: a layout measured with a window that is not key is named `<layout>-inactive` (rows
`panes.<action>.<layout>-inactive.*`), so it is never compared with rows of a key window. The window goes on the
main screen at the STRESS size (perf-stress-session.py `place_window`). A layout asked for and not measured (a
STRESS shape refused, a Chromium page that never ran) fails the run, --gate or not.

Per action: display frame intervals p50/p95/p99/max and missed frames (`debug.frames`), the layout's main-thread
work per frame (`debug.motion` clock), each Core Animation commit (`debug.motion` work `ca.commit`: with Chromium
pages it holds the resize wait of fork API 27), frames the springs moved (`moving_frames`: a pane or divider
spring, or the strip camera: New Column moves only the camera), grids sent to the PTY owner
(`debug.window_transition`) and hangs (`debug.hangs`). With --record, a second pass records each action with
`debug.window_record` (frames/ in --out; the recording itself costs frames, so it never runs in the timed pass).
The window action also samples its size once per display frame (`debug.motion trace_*`), reports the active
resize's p95/max interval, missed intervals and largest geometry step, and rejects a snap, a no-op or a failed restore even without
--gate. Run this script from the candidate checkout against both the base and candidate app for an A/B.

With --browser-engine webkit the probe page and the --pages pages are WebKit pages instead (no `debug.cef` counters
change then; Lawrence 2026-11-05: "resize webviews (both chrome and webkit) more often").

With --browser the top-left pane of each layout shows a Chromium page instead of a fed terminal (a local probe: a
requestAnimationFrame loop counting into window.__frames, a spinner, a tall grid of cards; the first split terminal
takes --stream), and each action pair starts with that pane focused. Per action it adds the change of `debug.cef`'s
pump counters (pump_runs, pump_ms, pump_long, pump_now_req, pump_delayed_req), its tracker counters (trk_clip_reads,
trk_occl_reads, trk_clip_builds, trk_clip_hits, trk_clip_ms, trk_posts, trk_skips; None on builds without them), of the page's own animation
frames (page_frames), of `debug.layers` divider catcher panel updates and child window reorders (catcher_updates, reorders), and
the fork geometry posts per moving frame (posts_per_frame). A layout whose page never runs fails one row and is skipped.
The report's `in_tree` is the app's page mode (`debug.cef` `in_tree`, in_tree_mode.py), read once the first Chromium
page runs: `on` (in-tree pages), `off` (the default), or `unsupported_fork: ...` (an engine before fork API 39 keeps
child-window pages). This script keeps the mode the app was launched with.

Usage: pane-perf-terminal.py --tag <tag> --app PATH [--layouts 1x2,4x2,6x5] [--browser]
       [--browser-engine chromium|webkit]
       [--actions split,close,column,zoom,window,drag,keys,scroll,idle,page] [--rounds 3] [--scrollback 5000] [--stream]
       [--record] [--json PATH] [--out DIR] [--gate] [--missed-budget N]
"""
import argparse, glob, json, math, os, pathlib, signal, subprocess, sys, tempfile, time
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind, a macOS Local Network ask: tests/test_python_http_server_no_lookup.py

parser = argparse.ArgumentParser()
parser.add_argument("--tag", required=True)
parser.add_argument("--app", required=True)
parser.add_argument("--layouts", default="1x2,4x2,6x5",
                    help="COLSxROWS terminal grids, and `stress`: the STRESS session (perf-stress-session.py)")
parser.add_argument("--stress-selected", default="terminal", choices=["terminal", "chromium"],
                    help="layout `stress`: what each pane of the measured workspace shows")
parser.add_argument("--actions", default="split,close,column,zoom,drag")
parser.add_argument("--rounds", type=int, default=3)
parser.add_argument("--scrollback", type=int, default=5000)
parser.add_argument("--stream", action="store_true", help="keep output streaming in the first terminal")
parser.add_argument("--record", action="store_true", help="record each action once (a separate, untimed pass)")
parser.add_argument("--browser", action="store_true", help="the top-left pane shows a Chromium page (pump and tracker counters)")
parser.add_argument("--browser-engine", default="chromium", choices=["chromium", "webkit"],
                    help="with --browser: the engine of the probe page and the --pages pages")
parser.add_argument("--sample", default="", help="LAYOUT:ACTION[,...]: `sample` the app while it repeats ACTION")
parser.add_argument("--sample-repeats", type=int, default=8)
parser.add_argument("--content", default="terminal", choices=["terminal", "chromium"],
                    help="what the workspace's first pane shows: a terminal, or a Chromium page (splits start from it)")
parser.add_argument("--pages", type=int, default=0,
                    help="with --browser: this many more panes of each layout (the first ones split) show a Chromium page "
                         "(a static page beside the probe: every page the window holds is re-placed on a motion frame)")
parser.add_argument("--page-resize-work-ms", type=float, default=0,
                    help="with --browser: the probe page's resize handler keeps the page busy this long, as a page that lays "
                         "itself out again in script does (the AWS console: 2 to 4 frames); the gap counts read it")
parser.add_argument("--film", type=int, default=0,
                    help="with --browser: after the rounds, this many takes of each action as a movie of every composited "
                         "frame (`debug.motion record_*`, ScreenCaptureKit), in <out>/films/ and <out>/films.tgz; the probe "
                         "page gets a magenta bar on its right and bottom edges, so a frame where the page's backdrop shows "
                         "past them is a gap frame (scripts/cmux-next/film-page-gap.py counts them)")
parser.add_argument("--film-actions", default="",
                    help="with --film: film only these actions (comma list, e.g. zoom,close); the others of the sequence "
                         "still run between takes, unfilmed, so each filmed action starts from its layout")
parser.add_argument("--light-pass", action="store_true",
                    help="with --browser and --page-resize-work-ms: after each layout's rounds and films, the same rounds "
                         "again with the probe page's resize work off (rows named <layout>-light), in the same app and build")
parser.add_argument("--json")
parser.add_argument("--out", default="/tmp")
parser.add_argument("--gate", action="store_true", help="fail on the budget rows")
parser.add_argument("--missed-budget", type=int, default=0)
opts, _unknown = parser.parse_known_args()
TAG, APP = opts.tag, os.path.abspath(opts.app.rstrip("/"))
SOCKET = f"/tmp/cmux-debug-{TAG}.sock"
CLI = os.path.join(APP, "Contents/Resources/bin/cmux")
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from bench_launch import BenchApp, LaunchError  # noqa: E402  the shared GUI launch (session check, failure report)
import bench_background  # noqa: E402  background daemon CPU per round (a reader drops a round over its limit)
from state_wait import wait_stable, wait_until  # noqa: E402
import in_tree_mode  # noqa: E402  the page mode the report records


def _readable(fds, timeout=None):
    """The FDS (fds or objects with fileno()) ready to read within TIMEOUT seconds (None: no limit), as
    select.select's first list. Through poll(): select.select() refuses an fd at or above FD_SETSIZE (1024)."""
    import select
    poller = select.poll()
    for f in fds:
        poller.register(f, select.POLLIN)
    got = {fd for fd, _ in poller.poll(None if timeout is None else min(max(0.0, timeout) * 1000, 2**31 - 1))}
    return [f for f in fds if (f if isinstance(f, int) else f.fileno()) in got]


def load_stress():
    """perf-stress-session.py as a module: the STRESS builder and the shared window placement."""
    import importlib.util
    spec = importlib.util.spec_from_file_location("perf_stress_session", os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                                                                   "perf-stress-session.py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


STRESS_MODULE = load_stress()
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "ci", "frame-pacing"))
from golden import THRESHOLDS as MOTION_THRESHOLDS, motion as frame_motion, percentile  # noqa: E402  the shared display-frame analysis
# 30 panes in 6 columns leave ~230 pt each: the 200 pt default minimum refused the timed split there
# ("not enough room to split this pane"), so the 30-pane split row measured nothing.
CONFIG = {"layout": {"minimumPaneWidth": 80, "minimumPaneHeight": 32}}
WINDOW = STRESS_MODULE.WINDOW_SIZE  # every layout's window: the STRESS size, placed by `place_window`
PAGE = None  # a local page for a Chromium pane (`serve_page`)


def serve_page():
    """Serves one page with text and layout on 127.0.0.1 for the Chromium pane; returns its URL."""
    import http.server, threading
    body = ("<!doctype html><title>pane</title><h1>pane</h1>" + "<p>" + "lorem ipsum dolor sit amet " * 600 + "</p>").encode()

    class Page(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            self.send_response(200)
            self.send_header("Content-Type", "text/html")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *args):
            pass
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Page)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return f"http://127.0.0.1:{server.server_address[1]}/"
ROWS, LAUNCHED = [], []
BENCH = None  # the BenchApp of this run
MEASURED = False  # the app came up and the layouts ran: without it the run fails, --gate or not
UNMEASURED = []  # layouts asked for and not measured: any fails the run, --gate or not
PROBE = {}  # --browser: the probe page's tab id
app = None
PROBE_PAGE = """<!doctype html><meta charset="utf-8"><title>Pane probe</title>
<style>
html,body{margin:0;background:#0b5d3b;color:#fff;font:600 18px -apple-system,sans-serif}
header{position:sticky;top:0;display:flex;align-items:center;gap:12px;height:64px;padding:0 20px;background:#08402a}
#spin{width:24px;height:24px;border-radius:6px;background:#fff}
.grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(150px,1fr));gap:12px;padding:20px}
.grid div{height:96px;border-radius:12px;background:#15895a}
</style>
<header><i id="spin"></i><span>Pane probe</span></header>
<div class="grid">""" + "<div></div>" * 240 + """</div>
<script>
window.__frames = 0;
window.__rz = [];
const spin = document.getElementById('spin');
window.__work = 0;
addEventListener('resize', () => { const end = performance.now() + __work; while (performance.now() < end); });
requestAnimationFrame(function frame() {
  window.__frames++;
  // After the frame's resize work: the time the page is laid out at this size, not the frame's start.
  if (__rz.length < 20000) __rz.push([performance.timeOrigin + performance.now(), innerWidth, innerHeight]);
  spin.style.transform = 'rotate(' + (window.__frames * 6 % 360) + 'deg)';
  requestAnimationFrame(frame);
});
</script>
"""
# 1500 px down and back over about 1 s, one step per page animation frame; returns at once (the measure covers it).
SCROLL_SCRIPT = """(() => { const start = performance.now(); let at = 0;
  requestAnimationFrame(function step(now) {
    const t = Math.max(0, Math.min(1, (now - start) / 1000)), to = Math.round(1500 * (1 - Math.abs(1 - 2 * t)));
    window.scrollBy(0, to - at); at = to;
    if (t < 1) requestAnimationFrame(step);
  });
  return true; })()"""
# --browser: per action, the change of each `debug.cef` counter (result key, object, counter), then the page's frames.
CEF_DELTAS = [("pump_runs", "pump", "work_runs"), ("pump_ms", "pump", "work_ms"), ("pump_long", "pump", "long_work_runs"),
              ("pump_now_req", "pump", "immediate_requests"), ("pump_delayed_req", "pump", "delayed_requests"),
              ("trk_clip_reads", "tracker", "clip_reads"), ("trk_occl_reads", "tracker", "occlusion_reads"),
              ("trk_clip_builds", "tracker", "clip_builds"), ("trk_clip_hits", "tracker", "clip_hits"),
              ("trk_clip_ms", "tracker", "clip_ms"),
              ("trk_posts", "tracker", "geometry_posts"), ("trk_skips", "tracker", "geometry_skips"),
              ("trk_fence_joined", "tracker", "fence_joined"), ("trk_fence_ms", "tracker", "fence_join_ms"),
              # A page that drew ahead for a commit (CEFCommitPageWait; no commit waits for it): how it laid out.
              ("trk_commit_answered", "tracker", "commit_answered"), ("trk_commit_bound", "tracker", "commit_at_bound"),
              ("trk_commit_left", "tracker", "commit_left"), ("trk_answer_late", "tracker", "commit_answer_late"),
              ("trk_answer_failed", "tracker", "commit_answer_failed"), ("trk_answer_ms", "tracker", "commit_answer_ms")]
# --browser: per action, the change of `debug.layers` counters of the first window (divider catcher panel moves, child
# window reorders); None on builds without them.
LAYER_DELTAS = [("catcher_updates", "divider_catcher_updates"), ("reorders", "reorders")]
BROWSER_KEYS = ([key for key, _, _ in CEF_DELTAS] + ["page_frames"] + [key for key, _ in LAYER_DELTAS] + ["posts_per_frame"]
                + ["gap_frames", "gap_delay_frames", "gap_layout_lag"])
BROWSER_HEADS = ["pump", "pumpms", "long", "nowreq", "dlyreq", "clipr", "occlr", "clipb", "cliph", "clipms", "posts", "skips",
                 "fencej", "fencems", "answ", "bound", "left", "late", "fail", "ansms", "rAF", "catch", "reord", "post/f", "gap", "delay", "lag"]
# --browser: the layout actions whose page gap is measured (`page_gap`): a split, a close, a zoom or unzoom of the panes.
GAP_ACTIONS = ("split", "close", "split-down", "close-down", "column", "column-close", "zoom", "unzoom")


def page_gap(trace, rz, refresh_ms, started_ms):
    """The probe page's white gap in one layout action (Lawrence 2026-11-20: a zoomed AWS console showed its old,
    narrower frame beside its backdrop for 2 to 4 frames). Per display frame of `debug.motion trace_*` (`page` rows,
    CEFHostView+MotionSample: the page area's size at 7 and 12, the browser id at 13) the page's own layout then
    (`window.__rz`, its last animation frame by that frame's time, as browser_resize.py lines the clocks up) is narrower
    or shorter than its page area: the page's frame does not cover its pane there. The probe's host is the one whose
    area had the probe's size when the action began and changed in it (none changed: the first that matched).
    Returns (gap frames, display frames from the action's call to the area's change, frames from that change to the
    page's first layout at the area's final size), each None when not measured."""
    page = sorted((float(r[0]), float(r[1]), float(r[2])) for r in rz or [] if isinstance(r, list) and len(r) >= 3)
    rows = {}
    for sample in (trace or {}).get("samples") or []:
        for row in sample.get("page") or []:
            if isinstance(row, list) and len(row) >= 14:
                rows.setdefault(row[13], []).append((float(row[4]), float(row[7]), float(row[12])))
    if not page or not rows or not refresh_ms:
        return None, None, None
    near = lambda a, b: abs(a - b) <= 1.0
    start = next((p for p in page if p[0] <= started_ms), page[0])
    matched = [key for key, series in rows.items() if near(series[0][1], start[1]) and near(series[0][2], start[2])]
    changed = [key for key in matched if any(not near(w, rows[key][0][1]) or not near(h, rows[key][0][2]) for _, w, h in rows[key])]
    if not matched:
        return None, None, None
    series = rows[(changed or matched)[0]]
    gap = 0
    for wall, width, height in series:
        shown = [p for p in page if p[0] <= wall + refresh_ms / 2]
        if shown and (shown[-1][1] < width - 1.0 or shown[-1][2] < height - 1.0):
            gap += 1
    first_w, first_h = series[0][1], series[0][2]
    change = next((i for i, (_, w, h) in enumerate(series) if not near(w, first_w) or not near(h, first_h)), None)
    if change is None:
        return gap, None, None
    delay = sum(1 for wall, _, _ in series[:change] if wall >= started_ms)
    final_w, final_h = series[-1][1], series[-1][2]
    laid = next((t for t, w, h in page if t >= series[change][0] - refresh_ms / 2 and near(w, final_w) and near(h, final_h)), None)
    lag = round(max(0.0, (laid - series[change][0]) / refresh_ms), 2) if laid is not None else None
    return gap, delay, lag
WINDOW_ACTIONS = ("window-zoom", "window-unzoom")
STILL = ("drag", "scroll", "idle", *WINDOW_ACTIONS)  # actions that move no layout spring
WINDOW_RESTORE = None  # before each window-zoom, checked after its paired window-unzoom
# Window geometry is sampled from the native display-link trace and cross-checked against the
# action's display-frame probe. Keep this acceptance local to the window rows: other action rows
# retain their existing informational missed-frame semantics. The 15% tolerance matches the
# virtual-display readiness check in split-spring.sh; this proves native geometry pacing, not the
# final composited pixels or absence of a tear (the separate recording/readback remains required).
WINDOW_TARGET_HZ = 120.0
WINDOW_REFRESH_TOLERANCE = 0.15
WINDOW_MAX_STEP = MOTION_THRESHOLDS["window_resize"]["max_step"]
WINDOW_MIN_INTERMEDIATE = MOTION_THRESHOLDS["window_resize"]["min_intermediate"]


def finite_nonnegative(value):
    """Whether a native counter or interval is a real, non-negative number."""
    return (isinstance(value, (int, float)) and not isinstance(value, bool)
            and math.isfinite(value) and value >= 0)


def rpc(method, params=None, timeout=30):
    import socket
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


def action(name, args=None, settle=0.0, timeout=60, focus=True):
    reply = rpc("action.run", {"action": name, "args": args or {}, "focus": focus, "origin": "script"}, timeout=timeout)
    if settle:
        layout_still(f"the layout after {name}", timeout=max(10.0, settle * 10))
    return reply


GEOMETRY = ("id", "pane", "kind", "focused", "selected_tab", "shown_tab", "cell", "grid", "border", "frame", "toolbar")


def layout_signature():
    """The panes' geometry and focus (debug.surfaces, no text: a streaming terminal never holds still) and the
    window's divider areas (debug.layers)."""
    panes = [{k: p.get(k) for k in GEOMETRY} for w in ((rpc("debug.surfaces") or {}).get("windows") or [])
             for p in w.get("panes", [])]
    layers = rpc("debug.layers")
    window = ((layers or {}).get("windows") or [{}])[0] if isinstance(layers, dict) else {}
    return json.dumps([panes, window.get("frame"), window.get("divider_areas_in_window")], sort_keys=True, default=str)


def layout_still(what, timeout=10.0):
    """Until the panes, focus and dividers hold still (the action's layout landed)."""
    wait_stable(layout_signature, what, timeout=timeout, interval=0.05, reads=4, raise_on_timeout=False)


def wait(check, seconds, step=0.1):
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


def row(check, expected, observed, ok):
    ROWS.append((check, expected, observed, ok))
    print(f"{'PASS' if ok else 'FAIL'} | {check} | {expected} | {observed}", flush=True)


def feed(stream=False):
    text = f"seq 1 {opts.scrollback}\r" if opts.scrollback else ""
    if stream:
        text += "while :; do echo \"$RANDOM $RANDOM $RANDOM streaming output line\"; sleep 0.004; done\r"
    if text:
        action("terminal.sendText", {"text": text})


def page_eval(script):
    """The probe page's value of `script`, None when it did not run."""
    reply = rpc("browser.page.eval", {"script": script, "tab": PROBE["tab"]}, timeout=20) if PROBE.get("tab") else None
    return reply.get("value") if isinstance(reply, dict) and "error" not in reply else None


def open_page():
    """The probe page in a new Chromium tab of the focused pane: a script's openBrowser opens there, selected and
    focused (TabLifecycle.newBrowser, PaneController.newBrowserTab). Returns an error, or None once its loop runs."""
    PROBE.clear()
    path = os.path.join(opts.out, "pane-perf-probe.html")
    page = PROBE_PAGE.replace("window.__work = 0;", f"window.__work = {max(0.0, opts.page_resize_work_ms)};")
    if opts.film:
        # The page's own right and bottom edges, in a color nothing else in the window has (film-page-gap.py).
        page = page.replace("</style>", "#edge-r{position:fixed;top:0;right:0;bottom:0;width:12px;background:#ff00ff}"
                            "#edge-b{position:fixed;left:0;right:0;bottom:0;height:12px;background:#ff00ff}</style>"
                            ).replace("<header>", "<i id=\"edge-r\"></i><i id=\"edge-b\"></i><header>")
    open(path, "w").write(page)
    # The URL goes under `args` (a top-level `url` opens the New Tab page).
    verb = f"openBrowser.{opts.browser_engine}"
    opened = action(verb, {"url": pathlib.Path(path).resolve().as_uri()}, timeout=120)  # --out may be relative
    if isinstance(opened, dict) and opened.get("error"):
        return f"{verb} refused: {opened['error']}"

    def ready():  # the focused tab: the page's once it lands
        reply = rpc("browser.page.eval", {"script": "document.readyState === 'complete' && window.__frames > 2"}, timeout=20)
        if isinstance(reply, dict) and reply.get("value") is True and reply.get("tab"):
            PROBE["tab"] = reply["tab"]
            return True
        return None
    if not wait(ready, 60, step=0.5):
        cef = rpc("debug.cef")
        cef = cef if isinstance(cef, dict) else {}
        return (f"the probe page never ran in a {opts.browser_engine} tab within 60 s ({verb} {json.dumps(opened)[:160]}; "
                f"debug.cef state {cef.get('state')} unavailable {json.dumps(cef.get('unavailable'))[:160]})")
    # Until the page painted a few more frames and the layout holds still.
    first = page_eval("window.__frames") or 0
    wait_until(lambda: (page_eval("window.__frames") or 0) >= first + 5, "the probe page's next frames", timeout=10,
               interval=0.05, raise_on_timeout=False)
    layout_still("the layout with the probe page")
    return None


def focus_page():
    """Focuses the probe page's tab, so the next action acts on its (the Chromium) pane."""
    if PROBE.get("tab"):
        rpc("action.run", {"action": "tab.focus", "target": f"tab:{PROBE['tab']}", "focus": True, "origin": "script"})
        # Until the focused pane shows the probe page's tab.
        focused = lambda: any(p.get("focused") and p.get("selected_tab") == PROBE["tab"]  # noqa: E731
                              for w in ((rpc("debug.surfaces") or {}).get("windows") or []) for p in w.get("panes", []))
        if not wait_until(focused, "the probe page's tab to take focus", timeout=10, interval=0.05, raise_on_timeout=False):
            print("  (the probe page's tab never read focused in 10 s)", flush=True)


def layout(columns, rows):
    """A fresh workspace of columns x rows terminals, each fed; ends focused on the top-left one. With --browser the
    top-left one shows the probe page instead (the first split terminal takes --stream). Returns an error or None."""
    action("workspace.newAtBottom", settle=1.5)
    pending = [opts.stream]  # the first terminal fed streams
    pages = [opts.pages if opts.browser else 0]

    def fed():
        if pages[0] > 0:  # --pages: this pane shows a Chromium page instead of a terminal
            pages[0] -= 1
            global PAGE
            PAGE = PAGE or serve_page()
            action(f"openBrowser.{opts.browser_engine}", {"url": PAGE}, settle=1.5, timeout=120)
            return
        feed(pending.pop() if pending else False)
    if opts.browser:
        problem = open_page()
        if problem:
            return problem
    else:
        fed()
    if opts.content == "chromium":
        global PAGE
        PAGE = PAGE or serve_page()
        reply = action("openBrowser", {"url": PAGE, "engine": "chromium"}, settle=3.0)
        print(f"  (chromium pane: {reply})", flush=True)
    for _ in range(columns - 1):
        action("splitRight", settle=0.6)
        fed()
    for column in range(columns):
        for _ in range(rows - 1):
            action("splitDown", settle=0.6)
            fed()
        for _ in range(rows - 1):
            action("focusUp", settle=0.2)
        if column < columns - 1:
            action("focusLeft", settle=0.2)
    action("equalizeSplits", settle=0.8)
    for _ in range(columns):
        action("focusLeft", settle=0.15)
    focus_page()
    if opts.scrollback:
        # Until every terminal printed seq's last line (or, the streaming one, its stream).
        last = str(opts.scrollback)

        def filled():
            panes = [p for w in ((rpc("debug.surfaces", {"text": True}) or {}).get("windows") or []) for p in w.get("panes", [])
                     if p.get("kind") == "terminal"]
            return bool(panes) and all(any(line.strip() == last for line in (p.get("text") or "").splitlines())
                                       or "streaming output line" in (p.get("text") or "") for p in panes)
        if not wait_until(filled, "seq to fill every terminal's scrollback", timeout=30, interval=0.1, raise_on_timeout=False):
            print(f"  (not every terminal showed seq's last line {last} in 30 s)", flush=True)
    layout_still("the layout")
    return None


STRESS = {}  # layout `stress`: the session's summary (perf-stress-session.py)


def stress_layout():
    """The STRESS session (perf-stress-session.py), ending on its measured workspace's top-left pane."""
    module = STRESS_MODULE
    builder = module.Stress(rpc, selected=opts.stress_selected)
    try:
        STRESS.update(builder.build())
    except module.StressShapeError as error:
        return str(error)  # a wrong shape is a failed row, never measured as STRESS
    finally:
        STRESS["chat_fallbacks"] = builder.chat_fallbacks
    print("STRESS-SESSION " + json.dumps(STRESS), flush=True)
    return None


def window_state():
    """Whether the app is active with its window key now (`debug.window_list`: a main window's `key`; a key
    window means an active app), and the frontmost app."""
    reply = rpc("debug.window_list")
    windows = (reply or {}).get("windows") if isinstance(reply, dict) else None
    key = any(w.get("key") for w in windows if w.get("kind") == "main" and w.get("visible")) if isinstance(windows, list) else None
    return {"window_key": key, "frontmost": frontmost_app()}


def vertical_divider():
    """The leftmost vertical divider's middle, in the window's top-left points."""
    result = rpc("debug.layers")
    window = ((result or {}).get("windows") or [{}])[0] if isinstance(result, dict) else {}
    height = (window.get("frame") or [0, 0, 0, WINDOW[1]])[3]
    areas = sorted((x + w / 2, height - (y + h / 2)) for x, y, w, h in window.get("divider_areas_in_window") or [] if h > w)
    return areas[0] if areas else None


def drag_divider():
    point = vertical_divider()
    if not point:
        return "no vertical divider"
    x0, y0 = point
    rpc("debug.mouse", {"action": "down", "x": x0, "y": y0})
    x = x0
    path = [3.0] * 40 + [-3.0] * 40  # 120 pt out and back
    for delta in path:
        rpc("debug.mouse", {"action": "drag", "x": x, "y": y0, "to_x": x + delta, "to_y": y0, "steps": 1,
                            "press": False, "release": False})
        x += delta
        time.sleep(1 / 120)  # test harness: one pointer event per 120 Hz frame
    rpc("debug.mouse", {"action": "up", "x": x, "y": y0})
    return None


def key_resize():
    """A held resizePaneRight, then a held resizePaneLeft, on the focused pane: one press per key repeat (33 ms), 4 each
    way, so the split comes back to where it started for the next round."""
    for verb in ["resizePaneRight"] * 4 + ["resizePaneLeft"] * 4:
        reply = action(verb)
        if isinstance(reply, dict) and reply.get("error"):
            return f"{verb}: {reply['error']}"
        time.sleep(0.033)  # test harness: the system's key repeat interval
    return None


def perform(name):
    """Runs one action; returns an error string or None."""
    verbs = {"split": "splitRight", "split-down": "splitDown", "close": "closePane", "close-down": "closePane",
             "column": "newColumn", "column-close": "closePane", "zoom": "toggleSplitZoom", "unzoom": "toggleSplitZoom",
             "window-zoom": "zoomWindow", "window-unzoom": "zoomWindow",
             "page": "splitBrowserRight", "page-close": "closePane"}
    if name == "drag":
        return drag_divider()
    if name == "keys":
        return key_resize()
    if name == "idle":
        time.sleep(1.0)  # sleep-ok: the idle action is 1 s of nothing but the page's own animation, measured
        return None
    if name == "scroll":
        if not PROBE.get("tab"):
            return "scroll needs --browser"
        return None if page_eval(SCROLL_SCRIPT) is True else "the page did not start its scroll"
    reply = action(verbs[name], focus=True)
    return str(reply.get("error")) if isinstance(reply, dict) and reply.get("error") else None


def moving_frames(samples):
    """Display frames the layout moved: per frame a screen steps, its `layout.travel` sample (the points its pane and
    divider springs have left) and the `layout.camera` sample right after it (the strip camera's points left), and the
    `layout.commit` sample of its commit motion (the animations on the pane layers in flight: a split, a close, a zoom
    and an unzoom are one commit whose panes move on the render server, PaneCommitMotion, with no spring). New
    Column moves only the camera (a new column never resizes the columns there, column-scroll.md R3b), so a count of
    `layout.travel` alone read 0 for every New Column; a count of the springs and the camera read 0 for every split,
    close, zoom and unzoom. A tick samples the screen first, then its commit motion (LayoutRootView: `step`, then
    `zoomDim.step`), so a commit sample right after a counted frame's samples is that frame. A build without
    `layout.camera` counts the springs alone; one without `layout.commit`, the springs and the camera."""
    samples = samples if isinstance(samples, list) else []
    count = 0
    counted = -2  # index of the last sample of the last frame counted
    for index, sample in enumerate(samples):
        if not isinstance(sample, dict):
            continue
        if sample.get("name") == "layout.commit":
            if (sample.get("v") or 0) > 0 and counted != index - 1:
                count += 1
                counted = index
            continue
        if sample.get("name") != "layout.travel":
            continue
        after = samples[index + 1] if index + 1 < len(samples) else None
        paired = isinstance(after, dict) and after.get("name") == "layout.camera"
        camera = after.get("v") if paired else 0
        if (sample.get("v") or 0) > 0 or (camera or 0) > 0:
            count += 1
            counted = index + 1 if paired else index
    return count


def not_applicable(step, columns):
    """Why `step` does not apply to a layout of `columns` columns (None when it does, and for STRESS: None
    columns). A drag presses the first vertical divider: a one-column layout (1x2) has none."""
    if step == "drag" and columns == 1:
        return "one column: no vertical divider to drag"
    return None


def activate(app_path, read_state=None, timeout=10.0):
    """Brings the bench app to the front with a key window: LaunchServices opens its bundle (`open`, the running
    app, as a Dock click), then `debug.window_list` is read until a main window is key. An app a script started
    is not let take the front from the app in front by itself (cmux-ad BENCH BASE REDS 2: no fleet run had a key
    window). Returns the last window state."""
    read_state = read_state or window_state
    try:
        subprocess.run(["open", app_path], capture_output=True, timeout=30)
    except (OSError, subprocess.SubprocessError) as error:
        print(f"  (open {app_path}: {error})", flush=True)
    deadline = time.monotonic() + timeout
    state = read_state()
    while not state.get("window_key") and time.monotonic() < deadline:
        time.sleep(0.25)  # test harness: LaunchServices activates the app
        state = read_state()
    return state


def change(before, after):
    """after - before for two numbers (an int when whole), else None."""
    if not all(isinstance(v, (int, float)) and not isinstance(v, bool) for v in (before, after)):
        return None
    value = round(after - before, 2)
    return int(value) if float(value).is_integer() else value


def counter(report, group, key):
    return ((report if isinstance(report, dict) else {}).get(group) or {}).get(key)


def first_window(report):
    windows = (report or {}).get("windows") if isinstance(report, dict) else None
    return windows[0] if windows else {}


def traced_at_rest(what):
    """Until the running debug.motion trace holds a few frames (the geometry at rest before the input)."""
    wait_until(lambda: len((rpc("debug.motion", {"action": "trace_read"}) or {}).get("samples") or []) >= 3,
               f"traced frames of {what}", timeout=5, interval=0.01, raise_on_timeout=False)


def measure(label, name):
    global WINDOW_RESTORE
    window_geometry = first_window(rpc("debug.layers")) if name in WINDOW_ACTIONS else {}
    window_before = window_geometry.get("frame")
    if name == "window-zoom":
        WINDOW_RESTORE = window_before
    gap_traced = opts.browser and name in GAP_ACTIONS and PROBE.get("tab")
    if name in WINDOW_ACTIONS:
        rpc("debug.motion", {"action": "trace_start", "targets": ["window"]})
        traced_at_rest("the window's resting geometry")
    elif gap_traced:
        page_eval("window.__rz.length = 0, true")
        rpc("debug.motion", {"action": "trace_start", "targets": ["page"]})
        traced_at_rest("the page at rest")
    cef_before = rpc("debug.cef") if opts.browser else None  # outside the timed window, like the reads after it
    layers_before = first_window(rpc("debug.layers")) if opts.browser else None
    page_before = page_eval("window.__frames") if opts.browser else None
    rpc("debug.hangs", {"clear": True})
    background = bench_background.sample()
    rpc("debug.motion", {"action": "start"})
    rpc("debug.frames", {"action": "start"})
    rpc("debug.window_transition", {"action": "start"})
    started_ms = time.time() * 1000
    error = perform(name)
    # sleep-ok: the measured window; every row counts frames, commits and grid reports over the same 1.2 s, past
    # the springs' landing (rest is under 0.5 s) and the PTY owner's answer.
    time.sleep(1.2)
    trace = rpc("debug.window_transition", {"action": "stop"}) or {}
    frames = rpc("debug.frames", {"action": "stop"}) or {}
    motion = rpc("debug.motion", {"action": "stop"}) or {}
    background_cpu = bench_background.delta(background)
    window_trace = rpc("debug.motion", {"action": "trace_stop"}) if name in WINDOW_ACTIONS else None
    gap_trace = rpc("debug.motion", {"action": "trace_stop"}) if gap_traced else None
    hangs = rpc("debug.hangs") or {}
    work = (motion.get("work") or {}).get("clock", {}) if isinstance(motion, dict) else {}
    # Each Core Animation commit while recording (MotionCommitProbe): with Chromium pages, how long a page's
    # resize wait (fork API 27 resize sync) held the frame. None on builds without the probe.
    commit = (motion.get("work") or {}).get("ca.commit") if isinstance(motion, dict) else None
    moving = moving_frames(motion.get("samples")) if isinstance(motion, dict) else 0
    hang_list = hangs.get("hangs") if isinstance(hangs, dict) else None
    result = {
        "label": label, "action": name, "error": error,
        "missed": frames.get("missed"), "frames_max_ms": frames.get("max_ms"), "frames_p99_ms": frames.get("p99_ms"),
        "frames_p50_ms": frames.get("p50_ms"), "frames_p95_ms": frames.get("p95_ms"), "frames": frames.get("frames"),
        "refresh_ms": frames.get("refresh_ms"), "moving_frames": moving,
        "background_cpu": background_cpu,
        "layout_max_ms": work.get("max_ms"), "layout_p95_ms": work.get("p95_ms"), "layout_p50_ms": work.get("p50_ms"),
        "commit_p50_ms": (commit or {}).get("p50_ms"), "commit_p95_ms": (commit or {}).get("p95_ms"),
        "commit_max_ms": (commit or {}).get("max_ms"), "commit_over_4": (commit or {}).get("over_4_ms"),
        "commits": (commit or {}).get("frames"),
        "grid_reports": trace.get("terminal_grid_reports"), "resizes_sent": trace.get("terminal_resizes_sent"),
        "hangs": len(hang_list) if isinstance(hang_list, list) else hangs.get("count"),
    }
    if name in WINDOW_ACTIONS:
        window_after = first_window(rpc("debug.layers")).get("frame")
        samples = [s for s in (window_trace or {}).get("samples") or [] if len(s.get("window") or []) == 2]
        # Analyze the axis that moved farthest, using the golden-interactions harness's active
        # interval (rest frames after the animation cannot hide a slow zoom in the p95).
        axis = max(range(2), key=lambda i: abs(samples[-1]["window"][i] - samples[0]["window"][i])) if samples else 0
        travel = frame_motion([s["window"][axis] for s in samples], [s["t"] for s in samples])
        intervals = travel["intervals"]
        trace_refresh = (window_trace or {}).get("refresh_ms")
        refresh = trace_refresh if finite_nonnegative(trace_refresh) else 0
        result.update(window_before=window_before, window_after=window_after, window_trace=window_trace,
                      window_intermediate=travel["intermediate"], window_max_step=travel["max_step"],
                      window_frame_p95_ms=round(percentile(intervals, 0.95), 2),
                      window_frame_max_ms=round(max(intervals, default=0), 2), window_refresh_ms=refresh,
                      window_frame_missed=sum(dt > refresh * 1.5 for dt in intervals) if refresh > 0 else None,
                      window_monitor_refresh_ms=frames.get("refresh_ms"),
                      window_monitor_missed=frames.get("missed"))
        if not window_before or not window_after or not any(abs(a - b) > 1 for a, b in zip(window_before, window_after)):
            error = error or "window zoom changed no frame"
        elif name == "window-unzoom" and (not WINDOW_RESTORE or any(abs(a - b) > 1 for a, b in zip(WINDOW_RESTORE, window_after))):
            error = error or f"window unzoom did not restore {WINDOW_RESTORE}: {window_after}"
        standard = window_geometry.get("screen_visible_frame")
        if name == "window-zoom" and (not standard or not window_after or any(abs(a - b) > 1 for a, b in zip(standard, window_after))):
            error = error or f"window zoom did not reach its screen's visible frame {standard}: {window_after}"
        if travel["intermediate"] == 0:
            error = error or "window zoom had no intermediate display frame (snapped or trace unavailable)"
        target_period = 1000.0 / WINDOW_TARGET_HZ
        min_period = target_period * (1 - WINDOW_REFRESH_TOLERANCE)
        max_period = target_period * (1 + WINDOW_REFRESH_TOLERANCE)
        monitor_refresh = frames.get("refresh_ms")
        if not finite_nonnegative(trace_refresh) or not frames.get("frames"):
            error = error or "window zoom has no display refresh evidence"
        if not (finite_nonnegative(trace_refresh) and min_period <= refresh <= max_period) or not (
                finite_nonnegative(monitor_refresh) and min_period <= monitor_refresh <= max_period):
            error = error or (f"window zoom display is not near {WINDOW_TARGET_HZ:.0f} Hz "
                              f"(trace {refresh}, monitor {monitor_refresh})")
        if travel["max_step"] > WINDOW_MAX_STEP:
            error = error or (f"window zoom geometry step {travel['max_step']:.3f} exceeds "
                              f"{WINDOW_MAX_STEP:.2f} of travel")
        if result["window_frame_missed"]:
            error = error or f"window zoom missed {result['window_frame_missed']} native display frame(s)"
        monitor_missed = result["window_monitor_missed"]
        if not finite_nonnegative(monitor_missed):
            error = error or f"window zoom display probe has invalid missed-frame count {monitor_missed!r}"
        elif monitor_missed:
            error = error or f"window zoom display probe missed {monitor_missed} frame(s)"
        if travel["intermediate"] < WINDOW_MIN_INTERMEDIATE:
            error = error or (f"window zoom had {travel['intermediate']} intermediate display frames; "
                              f"expected at least {WINDOW_MIN_INTERMEDIATE}")
        result["error"] = error
    extra = ""
    if name in WINDOW_ACTIONS:
        extra = (f"  window active p95 {result['window_frame_p95_ms']} max {result['window_frame_max_ms']} ms "
                 f"missed {result['window_frame_missed']} (refresh {result['window_refresh_ms']}) "
                 f"intermediate {result['window_intermediate']} max step {result['window_max_step']}")
    if opts.browser:
        cef_after = rpc("debug.cef")
        for key, group, field in CEF_DELTAS:
            result[key] = change(counter(cef_before, group, field), counter(cef_after, group, field))
        result["page_frames"] = change(page_before, page_eval("window.__frames"))
        # Which fork ran the page, and whether the page was layer-hosted: a fence joins only on fork API 34 and up,
        # with the page hosted (CEFLayerHosting.pageViewResized).
        result["cef_fork_api"] = counter(cef_after, "windows", "fork_api")
        result["cef_hosted_pages"] = counter(cef_after, "tracker", "hosted_pages")
        layers_after = first_window(rpc("debug.layers"))
        for key, field in LAYER_DELTAS:
            result[key] = change(layers_before.get(field), layers_after.get(field))
        # Geometry posts per display frame the springs moved (a still action: per frame of the action).
        span = moving if name not in STILL else (frames.get("frames") or 0)
        result["posts_per_frame"] = round(result["trk_posts"] / span, 2) if isinstance(result["trk_posts"], (int, float)) and span else None
        rz = None
        if gap_traced:
            raw = page_eval("JSON.stringify(window.__rz)")
            try:
                rz = json.loads(raw) if isinstance(raw, str) else None
            except ValueError:
                rz = None
        refresh_trace = (gap_trace or {}).get("refresh_ms") if isinstance(gap_trace, dict) else None
        result["gap_frames"], result["gap_delay_frames"], result["gap_layout_lag"] = (
            page_gap(gap_trace, rz, refresh_trace, started_ms) if gap_traced else (None, None, None))
        extra += (f"  pump {result['pump_runs']} runs {result['pump_ms']} ms long {result['pump_long']} "
                 f"req {result['pump_now_req']}/{result['pump_delayed_req']}  clip {result['trk_clip_reads']} reads "
                 f"{result['trk_clip_builds']} builds {result['trk_clip_hits']} hits {result['trk_clip_ms']} ms  occl {result['trk_occl_reads']}  "
                 f"posts {result['trk_posts']} ({result['posts_per_frame']}/frame) skips {result['trk_skips']}  "
                 f"catchers {result['catcher_updates']} reorders {result['reorders']}  page rAF {result['page_frames']}  "
                 f"gap {result['gap_frames']} frames (delay {result['gap_delay_frames']}, lag {result['gap_layout_lag']})  "
                 f"commit layout answered {result['trk_commit_answered']} at bound {result['trk_commit_bound']} left {result['trk_commit_left']}"
                 f" (answers late {result['trk_answer_late']} failed {result['trk_answer_failed']} {result['trk_answer_ms']} ms)")
    print(f"  {label:<22} moved {moving:>3}  frame p50 {result['frames_p50_ms']} p95 {result['frames_p95_ms']} "
          f"p99 {result['frames_p99_ms']} max {result['frames_max_ms']} ms  missed {result['missed']} "
          f"(refresh {result['refresh_ms']})  tick p95 {result['layout_p95_ms']} max {result['layout_max_ms']} ms  "
          f"commit p95 {result['commit_p95_ms']} max {result['commit_max_ms']} ms  "
          f"grids {result['grid_reports']}/{result['resizes_sent']}  hangs {result['hangs']}  "
          f"background {background_cpu['total_s']} s{' OVER LIMIT' if background_cpu['over_limit'] else ''}  err {error}{extra}", flush=True)
    return result


SEQUENCE = {"split": ["split", "close"], "split-down": ["split-down", "close-down"], "close": [],
            "column": ["column", "column-close"], "zoom": ["zoom", "unzoom"], "drag": ["drag"],
            "keys": ["keys"], "window": ["window-zoom", "window-unzoom"],
            "scroll": ["scroll"], "idle": ["idle"],
            "page": ["page", "page-close"]}


def steps():
    wanted = opts.actions.split(",")
    names = []
    for name in wanted:
        names += SEQUENCE.get(name, [])
    if "close" in wanted and "split" not in wanted:
        names += ["split", "close"]  # a close needs a pane to close: the split before it is timed too
    return names


def film(name, label):
    """One take of `name` as a movie of every frame the window server composited for the app's windows."""
    folder = os.path.join(opts.out, "films")
    os.makedirs(folder, exist_ok=True)
    path = os.path.join(folder, label.replace(" ", "-") + ".mov")
    started = rpc("debug.motion", {"action": "record_start", "path": path, "seconds": 6})
    if not isinstance(started, dict) or started.get("error"):
        print(f"  (no film of {label}: {started})", flush=True)
        return
    if not wait(lambda: (rpc("debug.motion", {"action": "record_read"}) or {}).get("capturing"), 5):
        print(f"  (no film of {label}: the capture never ran)", flush=True)
    time.sleep(0.4)  # sleep-ok: the take's lead-in, 0.4 s of the window at rest filmed before the act
    perform(name)
    # sleep-ok: the take's length after the act: the movie holds the act and its landing as composited (the
    # geometry reads land before the composited frames do, so they cannot end the take).
    time.sleep(1.6)
    rpc("debug.motion", {"action": "record_stop"})
    # The app writes the files at the stop, not after ScreenCaptureKit's own stop (which can take its 10 s limit):
    # 30 s is far past any write. Every take is a row, so a film that is missing or incomplete fails the run.
    counts = wait(lambda: (lambda c: c if c.get("written") else None)(rpc("debug.motion", {"action": "record_read"}) or {}), 30) or {}
    status = counts.get("movie_status") or "not written in 30 s"
    detail = "".join(f", {key} {counts[key]}" for key in ("stop_error", "write_error") if counts.get(key))
    row(f"film {label}: written", "completed", status + detail, status == "completed" and os.path.exists(path))


def record(name, label):
    folder = os.path.join(opts.out, "frames", label.replace(" ", "-"))
    reply = rpc("debug.window_record", {"dir": folder, "seconds": 2.0})
    if isinstance(reply, dict) and reply.get("error"):
        print(f"  (no recording of {label}: {reply['error']})", flush=True)
    time.sleep(0.2)  # sleep-ok: the recording keeps a few frames at rest before the act
    perform(name)
    # frames.json lands when the 2 s recording finishes by itself.
    if not (isinstance(reply, dict) and reply.get("error")) and not wait_until(lambda: os.path.exists(os.path.join(folder, "frames.json")), f"{label}'s recording to finish",
                      timeout=20, interval=0.1, raise_on_timeout=False):
        print(f"  (the recording of {label} wrote no frames.json in 20 s)", flush=True)


def profile(name, label):
    """Samples the app (`/usr/bin/sample`, 1 ms) while it repeats `name` (and its undo); prints the main
    thread's heaviest frames (the report's "Sort by top of stack" list) and keeps the whole report."""
    pair = {"split": ["split", "close"], "close": ["split", "close"], "split-down": ["split-down", "close-down"], "column": ["column", "column-close"],
            "column-close": ["column", "column-close"], "zoom": ["zoom", "unzoom"], "unzoom": ["zoom", "unzoom"],
            "window-zoom": ["window-zoom", "window-unzoom"], "window-unzoom": ["window-zoom", "window-unzoom"],
            "drag": ["drag"], "keys": ["keys"], "scroll": ["scroll"], "idle": ["idle"],
            "page": ["page", "page-close"], "page-close": ["page", "page-close"]}[name]
    path = os.path.join(opts.out, f"sample-{label}.txt")
    seconds = max(3, int(opts.sample_repeats * len(pair) * 1.0) + 1)
    sampler = subprocess.Popen(["/usr/bin/sample", str(app.pid), str(seconds), "1", "-mayDie", "-file", path],
                               stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    # Until the sampler attached: it prints "Sampling process ..." once it samples.
    import select
    deadline = time.monotonic() + 10
    attached = False
    while not attached and time.monotonic() < deadline and sampler.poll() is None:
        ready, _, _ = (_readable([sampler.stdout], max(0.0, deadline - time.monotonic())), [], [])
        line = sampler.stdout.readline() if ready else ""
        attached = line.startswith("Sampling process")
    if not attached:
        print(f"  (sample never reported attaching to {app.pid} in 10 s)", flush=True)
    for _ in range(opts.sample_repeats):
        for step in pair:
            perform(step)
            time.sleep(0.45)  # test harness: each spring lands before the next press
    sampler.wait(timeout=seconds + 60)
    try:
        text = open(path, errors="replace").read()
    except OSError:
        print(f"  (no sample for {label})", flush=True)
        return
    print(f"\n== sample {label}: main thread, inclusive share by subsystem", flush=True)
    for line in main_thread_buckets(text):
        print(line, flush=True)
    top = text.split("Sort by top of stack")
    if len(top) > 1:
        print(f"== sample {label}: heaviest frames (all threads, top of stack)", flush=True)
        print("\n".join(top[1].splitlines()[:30]), flush=True)


# Subsystems of a main-thread stack, first match wins per frame; a frame counts for a bucket only at the
# shallowest frame of that bucket on its path (inclusive time, never twice for one sample).
BUCKETS = [
    ("idle", ("mach_msg2_trap", "mach_msg_trap", "__CFRunLoopServiceMachPort")),
    ("ghostty", ("ghostty_", "renderer.", "Metal.", "IOSurfaceLayer", "terminal.", "font.")),
    ("chromium", ("CEF", "cef_", "Chromium", "chrome::", "content::", "blink::", "viz::", "CmuxNextBrowser")),
    ("ca-commit", ("CA::Transaction::commit", "CA::Context::commit", "CA::Layer::layout_and_display")),
    ("appkit-layout", ("_layoutSubtree", "layoutSubtreeIfNeeded", "NSView layout]", "_NSViewLayout", "updateConstraints")),
    ("appkit-display", ("_displayRectIgnoringOpacity", "displayIfNeeded", "drawRect", "NSViewDrawRect")),
    ("swiftui", ("SwiftUI", "AttributeGraph", "AG::")),
    ("layout(ours)", ("CmuxNextLayout", "ScreenContentView", "LayoutRootView", "PaneHostView", "SplitMotion")),
    ("store(ours)", ("DaemonStore", "CmuxNextDaemon", "WorkspaceContentController", "PaneController")),
]


def main_thread_buckets(text):
    graph = text.split("Call graph:", 1)
    if len(graph) < 2:
        return ["  (no call graph)"]
    lines = graph[1].splitlines()
    import re
    node = re.compile(r"^([ +!:|]*)(\d+) (.*)$")
    start = next((i for i, l in enumerate(lines) if "Thread_" in l and "com.apple.main-thread" in l), None)
    if start is None:  # the first thread of the call graph is the main thread
        start = next((i for i, l in enumerate(lines) if "Thread_" in l), None)
    if start is None:
        return ["  (no main thread)"]
    head = node.match(lines[start])
    total, base = int(head.group(2)), len(head.group(1))
    sums = {name: 0 for name, _ in BUCKETS}
    path = []  # (depth, bucket or None)
    for line in lines[start + 1:]:
        m = node.match(line)
        if not m:
            continue
        depth = len(m.group(1))
        if depth <= base:
            break  # the next thread
        while path and path[-1][0] >= depth:
            path.pop()
        symbol = m.group(3)
        bucket = next((name for name, keys in BUCKETS if any(k in symbol for k in keys)), None)
        if bucket and all(b != bucket for _, b in path):
            sums[bucket] += int(m.group(2))
        path.append((depth, bucket))
    # Self time per symbol (leaves of the main thread's tree), the heaviest first.
    leaves, rows = {}, []
    for line in lines[start + 1:]:
        m = node.match(line)
        if not m:
            continue
        if len(m.group(1)) <= base:
            break
        rows.append((len(m.group(1)), int(m.group(2)), m.group(3)))
    for i, (depth, count, symbol) in enumerate(rows):
        child = sum(c for d, c, _ in rows[i + 1:next((j for j in range(i + 1, len(rows)) if rows[j][0] <= depth), len(rows))] if d == min((r[0] for r in rows[i + 1:i + 2]), default=depth + 1))
        own = count - child if i + 1 < len(rows) and rows[i + 1][0] > depth else count
        name = symbol.split("  (in ")[0][:140]
        leaves[name] = leaves.get(name, 0) + max(own, 0)
    out = [f"  main thread samples {total} (1 ms each)"]
    for name, _ in BUCKETS:
        out.append(f"  {name:<15} {sums[name]:>6}  {100.0 * sums[name] / max(total, 1):5.1f}%")
    out.append("  main thread self time, heaviest (not idle):")
    idle = ("mach_msg2_trap", "mach_msg_trap", "__psynch_cvwait", "semaphore_wait_trap", "kevent")
    for name, count in sorted(leaves.items(), key=lambda kv: -kv[1])[:40]:
        if not name.startswith(idle) and count > 0:
            out.append(f"    {count:>6}  {name}")
    # The busiest non-idle branches of the main thread, to read who calls the heavy leaves.
    out.append("  main thread heavy branches (>= 1% of non-idle):")
    busy = max(total - sums.get("idle", 0), 1)
    shown = 0
    for depth, count, symbol in rows:
        if count * 100 >= busy and not any(k in symbol for k in idle) and depth - base <= 120:
            out.append("    " + " " * ((depth - base) // 2) + f"{count} {symbol.split('  (in ')[0][:150]}")
            shown += 1
            if shown >= 140:
                break
    return out


def cleanup():
    if os.environ.get("PANE_PERF_KEEP") or not LAUNCHED or BENCH is None:
        return
    rpc("action.run", {"action": "quitEndSessions"}, timeout=10)
    BENCH.stop()  # debug.quit, then only this tag's processes and daemons (tag_teardown.py)


def main():
    global app, SOCKET, BENCH, MEASURED
    os.makedirs(opts.out, exist_ok=True)
    # The shared launch (bench_launch.py): its bench environment, a session check that fails at once with
    # no-gui-session, the state-folder socket, and a BENCH-LAUNCH report (crash, sample, log tail) on failure.
    # The app activates and its window becomes key (no CMUX_NEXT_NO_ACTIVATE), as for a person; without
    # no-activate the app reads no test window placement, so the window is placed through the socket below.
    BENCH = BenchApp(APP, out=opts.out, config=CONFIG, env={"CMUX_NEXT_NO_ACTIVATE": None}, window=None, screen=None,
                     log_name=f"app-{TAG}.log")
    try:
        BENCH.launch(timeout=120, on_start=lambda process: LAUNCHED.append(process.pid))
    except LaunchError as error:
        print(str(error), flush=True)
        row("the tagged app came up", "its socket answers with a window", error.reason, False)
        return
    app, SOCKET = BENCH.process, BENCH.socket
    macos = subprocess.run(["sw_vers", "-productVersion"], capture_output=True, text=True).stdout.strip()
    host = subprocess.run(["hostname"], capture_output=True, text=True).stdout.strip()
    print(f"launched pid {app.pid} macOS {macos} host {host}", flush=True)
    layout_still("the launch's first layout", timeout=30)
    placed, window_problem = STRESS_MODULE.place_window(rpc)
    row("the window is placed on the main screen", f"{list(WINDOW)} pt on its screen", window_problem or str(placed.get("frame") if isinstance(placed, dict) else placed),
        window_problem is None)
    front = activate(APP)
    print(f"activated: window key {front['window_key']}, frontmost {front['frontmost']}", flush=True)
    # The bench conditions: the environment the app was really started with (mocked agent chats, the
    # isolated chief, no CMUX_NEXT_NO_ACTIVATE), the window's placement, and per layout whether the window
    # was key when it started (`layouts`).
    conditions = {"env": BENCH.launched_env, "window": STRESS_MODULE.window_on_screen(placed) if isinstance(placed, dict) else None,
                  "layouts": {}}
    print("CONDITIONS " + json.dumps(conditions), flush=True)
    report = {"tag": TAG, "macos": macos, "host": host, "stream": opts.stream, "scrollback": opts.scrollback,
              "conditions": conditions, "runs": []}
    sequence = steps()
    labels = []  # each measured layout's name in the report: `<layout>-inactive` when its window was not key
    for name in opts.layouts.split(","):
        if name == "stress":
            problem = stress_layout()
            panes = STRESS.get("measured_panes") or 0
        else:
            columns, rows = (int(v) for v in name.split("x"))
            problem = layout(columns, rows)
            panes = columns * rows
        if problem:
            print(f"  {name}: {problem}", flush=True)
            row(f"{name}: the layout was built" if name == "stress" else f"{name}: the Chromium page runs (--browser)", "the STRESS shape" if name == "stress" else "window.__frames counting", problem, False)
            UNMEASURED.append(name)
            continue
        if opts.browser and opts.browser_engine == "chromium" and "in_tree" not in report:
            report["in_tree"] = in_tree_mode.read(rpc)  # the page ran, so the engine has said whether pages are in tree
        state = window_state()
        if not state["window_key"]:
            state = activate(APP)  # another app took the front since the last layout
        if name == "stress":
            # A bottom Dock over the window's lower edge, and chats the session replaced (none in STRESS).
            state.update(dock_overlap_pt=STRESS.get("dock_overlap_pt"), chat_fallbacks=STRESS.get("chat_fallbacks"))
        label = name if state["window_key"] else f"{name}-inactive"
        conditions["layouts"][label] = state
        print(f"  {name}: window key {state['window_key']}, frontmost {state['frontmost']} (rows named {label})", flush=True)
        labels.append(label)
        rpc("debug.window_snapshot", {"path": os.path.join(opts.out, f"{name}-before.png")})
        def run_rounds(label):
            for index in range(opts.rounds):
                for step in sequence:
                    skip = not_applicable(step, columns if name != "stress" else None)
                    if skip:
                        if index == 0:
                            print(f"  {label} {step}: not applicable ({skip}), not measured", flush=True)
                        continue
                    if opts.browser and step not in ("close", "close-down", "column-close", "unzoom", "window-unzoom", "page-close"):
                        focus_page()  # each pair starts on the Chromium pane
                    run = measure(f"{panes:>2}p {step} #{index}", step)
                    run.update(layout=label, panes=panes, round=index)
                    report["runs"].append(run)
                    if step in WINDOW_ACTIONS and run["error"]:
                        UNMEASURED.append(f"{label} {step} #{index}: {run['error']}")
                    row(f"{label} {step} #{index}: ran", "no error", str(run["error"]), run["error"] is None)
                    if step not in STILL:
                        row(f"{label} {step} #{index}: animated (layout springs, the strip camera or a commit's render-server move)", "> 0 frames",
                            str(run["moving_frames"]), (run["moving_frames"] or 0) > 0)
                    missed = run["missed"]
                    row(f"{label} {step} #{index}: missed frames" + ("" if opts.gate else " (info)"),
                        f"<= {opts.missed_budget}", str(missed), missed is not None and missed <= opts.missed_budget or not opts.gate)
                    if opts.json:
                        json.dump(report, open(opts.json, "w"), indent=1)
                    time.sleep(0.4)  # test harness: idle between runs

        run_rounds(label)
        for wanted in filter(None, opts.sample.split(",")):
            where, _, what = wanted.partition(":")
            if where == name and not not_applicable(what, columns if name != "stress" else None):
                profile(what, f"{name}-{what}")
        filmed = set(filter(None, opts.film_actions.split(","))) or set(GAP_ACTIONS)
        for take in range(opts.film if opts.browser else 0):
            for step in sequence:
                if step in GAP_ACTIONS and not not_applicable(step, columns if name != "stress" else None):
                    if step not in ("close", "close-down", "column-close", "unzoom"):
                        focus_page()
                    if step in filmed:
                        film(step, f"{name}-{step}-{take}")
                    else:
                        perform(step)  # unfilmed: the next filmed action starts from its layout
                        time.sleep(1.0)  # test harness: the action and the page's layout land
        if opts.light_pass and opts.browser and opts.page_resize_work_ms > 0:
            if page_eval("window.__work = 0, true"):
                labels.append(f"{label}-light")
                conditions["layouts"][f"{label}-light"] = state
                run_rounds(f"{label}-light")
            else:
                row(f"{label}: light pass (page resize work off)", "the page answers", "no answer", False)
        if opts.record:
            for step in sequence:
                if not not_applicable(step, columns if name != "stress" else None):
                    record(step, f"{name}-{step}")
    print("\n== summary (median over rounds)")
    browser_keys = BROWSER_KEYS if opts.browser else []
    wide = max([13] + [len(step) for step in sequence])  # sidepanel-close
    print(f"  {'panes':<5} {'action':<{wide}} {'p50':>6} {'p95':>6} {'p99':>6} {'max':>6} {'missed':>6} {'moved':>5} "
          f"{'tick95':>6} {'tickmx':>6} {'grids':>7}" + "".join(f" {h:>6}" for h in BROWSER_HEADS[:len(browser_keys)]))
    for name in labels:
        for step in sequence:
            runs = [r for r in report["runs"] if r["layout"] == name and r["action"] == step]
            if not runs:
                continue  # not applicable to this layout (1x2 drag): no all-None row for perf-budgets.py

            def med(key):
                values = sorted(v for v in (r.get(key) for r in runs) if v is not None)
                return values[len(values) // 2] if values else None
            summary = {key: med(key) for key in ["frames_p50_ms", "frames_p95_ms", "frames_p99_ms", "frames_max_ms", "missed",
                                                 "moving_frames", "layout_p95_ms", "layout_max_ms", "grid_reports",
                                                 "resizes_sent", "commit_p95_ms", "commit_max_ms", "refresh_ms",
                                                 "window_intermediate", "window_max_step", "window_frame_p95_ms", "window_frame_max_ms",
                                                 "window_frame_missed", "window_refresh_ms"] + browser_keys}
            report.setdefault("summary", []).append({"layout": name, "action": step, **summary})

            def f(v):
                return "-" if v is None else (f"{v:.1f}" if isinstance(v, float) else str(v))
            grids = f"{f(summary['grid_reports'])}/{f(summary['resizes_sent'])}"
            print(f"  {name:<5} {step:<{wide}} {f(summary['frames_p50_ms']):>6} {f(summary['frames_p95_ms']):>6} "
                  f"{f(summary['frames_p99_ms']):>6} {f(summary['frames_max_ms']):>6} {f(summary['missed']):>6} "
                  f"{f(summary['moving_frames']):>5} {f(summary['layout_p95_ms']):>6} {f(summary['layout_max_ms']):>6} "
                  + (f"{grids:>7}" + "".join(f" {f(summary[k]):>6}" for k in browser_keys) if browser_keys else grids),
                  flush=True)
    if opts.json:
        json.dump(report, open(opts.json, "w"), indent=1)
    MEASURED = bool(report["runs"])  # at least one action was measured
    report["unmeasured"] = UNMEASURED
    if opts.json:
        json.dump(report, open(opts.json, "w"), indent=1)


def frontmost_app():
    """The frontmost app's bundle id now (`lsappinfo`)."""
    try:
        front = subprocess.run(["lsappinfo", "front"], capture_output=True, text=True, timeout=5).stdout.strip()
        info = subprocess.run(["lsappinfo", "info", "-only", "bundleid", front], capture_output=True, text=True, timeout=5)
    except (OSError, subprocess.SubprocessError) as error:
        return f"unknown ({error})"
    return info.stdout.strip().partition("=")[2].strip('" ') or info.stdout.strip() or None


try:
    main()
except Exception:  # the step log is stdout only
    import traceback
    traceback.print_exc(file=sys.stdout)
finally:
    cleanup()
    # One artifact with everything (report, samples, pictures, recordings): artifacts/.../out.tgz.
    subprocess.run(["tar", "-czf", os.path.join(opts.out, "out.tgz"), "-C", opts.out]
                   + [p for p in os.listdir(opts.out) if p.endswith((".json", ".txt", ".png")) or p == "frames"], capture_output=True)
    if opts.film and os.path.isdir(os.path.join(opts.out, "films")):
        subprocess.run(["tar", "-czf", os.path.join(opts.out, "films.tgz"), "-C", opts.out, "films"], capture_output=True)
    if opts.record and os.path.isdir(os.path.join(opts.out, "frames")):
        # One artifact: the recordings and snapshots beside the report.
        subprocess.run(["tar", "-czf", os.path.join(opts.out, "frames.tgz"), "-C", opts.out, "frames"]
                       + [p for p in os.listdir(opts.out) if p.endswith(".png")], capture_output=True)
    if opts.json and os.path.exists(opts.json):
        # The step log keeps the numbers even when a row failed (no artifact comes back then).
        print("REPORT-JSON " + json.dumps(json.load(open(opts.json)).get("summary") or []), flush=True)
    print("\nRESULT", "PASS" if MEASURED and not UNMEASURED and ROWS and all(r[3] for r in ROWS) else "FAIL",
          f"({sum(r[3] for r in ROWS)}/{len(ROWS)})" + (f"; not measured: {', '.join(UNMEASURED)}" if UNMEASURED else ""))
    # Without --gate a row is information: the run passes when it measured (its artifact comes back). A run
    # that measured nothing (the app never came up, an exception before the summary), or skipped a layout it
    # was asked for (a refused STRESS shape, a Chromium page that never ran), fails either way.
    sys.exit(0 if MEASURED and not UNMEASURED and ROWS and (all(r[3] for r in ROWS) or not opts.gate) else 1)
