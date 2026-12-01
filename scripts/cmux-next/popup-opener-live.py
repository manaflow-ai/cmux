#!/usr/bin/env python3
"""Live check: a window.open popup never blanks, hides or pauses the in-tree page that opened it.

  scripts/cmux-next/popup-opener-live.py --app PATH [--out DIR] [--cycles 4] [--require-page]
  scripts/cmux-next/popup-opener-live.py --judge DIR [--require-page] [--mask x,y,w,h ...]

Run mode (a leased fleet capture Mac: it activates the app; CuaDriver with its Screen Recording grant): launches the
tagged app with in-tree pages on, opens a blue opener page in a Chromium pane (a muted, playing canvas video in it),
and while CuaDriver records the main display clicks the page's "popup" button CYCLES times (window.open with window
features: cmux's popup panel; the opener closes each after 1.2 s) and its "sign-in popup" button CYCLES times (the
popup posts a token to its opener and closes itself after 1.2 s, as an OAuth window does). The popup page is magenta.
Every click is a page click through the automation socket (`debug.mouse` target page): the page sees a user gesture.
Writes DIR/result.json (the opener's own logs, the clicks, the host's memory pressure and any other app's window over
the test area at launch, before and after the recording) and DIR/rec/recording.mp4, then judges.

Judge mode: each frame of the recording inside the opener's page area (its blue, found in the first frame; --mask
rects left out) is the opener's blue, white, magenta or other. Checks, each over the second after every click:

  pane   no frame where the opener's pane shows something other than the opener (blue more than 0.25 below the
         run's median, or white or magenta over 0.25). Before the fix, Chromium made the popup the opener window's
         active tab, the in-tree pane took the popup's unpainted view, and cmux showed the opener again only after a
         Core Animation commit: one to three white frames on 7 of 8 popups (try4 on cmux21, 2026-11-30).
  page   the opener's page never goes hidden (visibilitychange), its video never pauses or stops presenting frames
         for over 120 ms, and its focus is kept or handed to the popup (the popup reports document.hasFocus()). These
         need an engine whose window guard opens a popup as a background tab (cef popup-background-tab change); with
         an older engine they are reported but fail the run only with --require-page.

Needs ffmpeg/ffprobe (PATH or /opt/homebrew/bin) to judge; without them run mode keeps the run for --judge elsewhere.
Exit 1 when a required check fails, 2 when the run could not measure.
"""
import argparse
import functools
import glob
import http.server
import json
import os
import plistlib
import re
import shutil
import socket
import statistics
import subprocess
import sys
import tempfile
import threading
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

OPENER = """<!doctype html><html><head><meta charset="utf-8"><title>popup opener</title>
<style>html,body{margin:0;height:100%;background:#1f4fbf;color:#fff;font:16px -apple-system,sans-serif}
button{position:fixed;font-size:18px;padding:10px 16px}#pop{left:24px;top:24px}#oauth{left:24px;top:84px}
#v{position:fixed;left:24px;top:150px;width:160px;height:90px;background:#000}</style></head><body>
<button id="pop">popup</button><button id="oauth">sign-in popup</button><video id="v" muted autoplay playsinline></video>
<script>
window.__vis = [[Date.now(), document.visibilityState]];
document.addEventListener('visibilitychange', () => window.__vis.push([Date.now(), document.visibilityState]));
window.__focus = [[Date.now(), document.hasFocus() ? 'has-focus' : 'no-focus']];
addEventListener('focus', () => window.__focus.push([Date.now(), 'focus']));
addEventListener('blur', () => window.__focus.push([Date.now(), 'blur']));
window.__raf = []; let last = 0;
(function tick() { const now = Date.now(); if (last && now - last > 50) window.__raf.push([last, now - last]); last = now; requestAnimationFrame(tick); })();
// A playing video: a canvas drawn from a timer (not animation frames), streamed into a muted <video>.
const c = document.createElement('canvas'); c.width = 160; c.height = 90; const g = c.getContext('2d'); let n = 0;
setInterval(() => { g.fillStyle = `hsl(${(n++ * 12) % 360},80%,50%)`; g.fillRect(0, 0, 160, 90); }, 33);
const v = document.getElementById('v'); v.srcObject = c.captureStream(30);
window.__media = [];
for (const k of ['play', 'playing', 'pause', 'waiting', 'stalled', 'suspend', 'emptied', 'ended'])
  v.addEventListener(k, () => window.__media.push([Date.now(), k, v.paused]));
window.__vgaps = []; window.__vframes = 0; let lastV = 0;
const onFrame = () => { const now = Date.now(); if (lastV && now - lastV > 120) window.__vgaps.push([lastV, now - lastV]); lastV = now; window.__vframes++; v.requestVideoFrameCallback(onFrame); };
v.requestVideoFrameCallback(onFrame);
window.__opened = []; window.__msgs = [];
addEventListener('message', e => window.__msgs.push([Date.now(), e.data && e.data.kind, e.data && e.data.focus]));
const feat = 'width=420,height=320';
document.getElementById('pop').onclick = () => { window.__w = window.open('popup.html?mode=plain', 'checkpop', feat); window.__opened.push([Date.now(), 'plain', !!window.__w]); };
document.getElementById('oauth').onclick = () => { window.__w = window.open('popup.html?mode=oauth', 'checkoauth', feat); window.__opened.push([Date.now(), 'oauth', !!window.__w]); };
</script></body></html>"""

POPUP = """<!doctype html><html><head><meta charset="utf-8"><title>popup page</title>
<style>html,body{margin:0;height:100%;background:#ff00ff;color:#000;font:16px -apple-system,sans-serif}</style></head>
<body><p id="m">popup</p><input id="f" autofocus><script>
const mode = new URLSearchParams(location.search).get('mode') || 'plain';
const tell = kind => { try { window.opener && window.opener.postMessage({kind, mode, focus: document.hasFocus()}, '*'); } catch (e) {} };
tell('loaded'); addEventListener('focus', () => tell('popup-focus')); addEventListener('blur', () => tell('popup-blur'));
if (mode === 'oauth') setTimeout(() => { tell('token'); window.close(); }, 1200);
</script></body></html>"""

HOST_AREA = (0, 0, 1400, 1000)
SYSTEM_CHROME = {"Dock", "Window Server", "Wallpaper", "Control Center", "SystemUIServer", "Spotlight",
                 "Notification Center", "TextInputMenuAgent", "Menu Bar", "WindowManager", "CursorUIViewService"}


def tool(name):
    return shutil.which(name) or next((p for p in (f"/opt/homebrew/bin/{name}", f"/usr/local/bin/{name}") if os.access(p, os.X_OK)), None)


def not_measured(why):
    """The run could not measure (exit 2): no app window, no page, or a host that is not clean."""
    print(f"popup-opener: not measured: {why}", flush=True)
    raise SystemExit(2)


def page_log(result, name):
    v = result.get("page" + name)
    try:
        return json.loads(v) if isinstance(v, str) else (v or [])
    except ValueError:
        return []


def is_blue(r, g, b):
    return b > 150 and r < 90 and g < 130 and b - r > 90


# --- judge -----------------------------------------------------------------------------------------------------

def find_region(ffmpeg, ffprobe, video):
    """The opener's blue page in the first frame: the bounding box of its blue pixels (display pixels)."""
    probe = json.loads(subprocess.run([ffprobe, "-v", "error", "-select_streams", "v:0", "-show_entries",
                                       "stream=width,height", "-of", "json", video], capture_output=True, text=True).stdout)
    w, h = probe["streams"][0]["width"], probe["streams"][0]["height"]
    raw = subprocess.run([ffmpeg, "-v", "error", "-i", video, "-frames:v", "1", "-f", "rawvideo", "-pix_fmt", "rgb24", "-"],
                         capture_output=True).stdout
    xs, ys = [], []
    for y in range(0, h, 4):
        for x in range(0, w, 4):
            o = (y * w + x) * 3
            if o + 2 < len(raw) and is_blue(raw[o], raw[o + 1], raw[o + 2]):
                xs.append(x)
                ys.append(y)
    if len(xs) < 100:
        return None
    xs.sort()
    ys.sort()
    x0, x1, y0, y1 = xs[len(xs) // 100], xs[-1 - len(xs) // 100], ys[len(ys) // 100], ys[-1 - len(ys) // 100]
    return [x0 + 4, y0 + 4, x1 - x0 - 8, y1 - y0 - 8]


def judge(run, masks, require_page):
    ffmpeg, ffprobe = tool("ffmpeg"), tool("ffprobe")
    if not ffmpeg or not ffprobe:
        print(f"popup-opener: no ffmpeg/ffprobe here: judge {run} with --judge where they are", flush=True)
        return 2
    video = os.path.join(run, "rec", "recording.mp4")
    result = json.load(open(os.path.join(run, "result.json")))
    session = {}
    try:
        session = json.load(open(os.path.join(run, "rec", "session.json")))
    except (OSError, ValueError):
        pass
    start_ms = session.get("started_at_monotonic_ms") or result["rec_started_at"] * 1000
    region = find_region(ffmpeg, ffprobe, video)
    if not region:
        print("popup-opener: no blue opener page in the recording's first frame: not measured", flush=True)
        return 2
    probe = json.loads(subprocess.run([ffprobe, "-v", "error", "-select_streams", "v:0", "-show_entries", "frame=pts_time",
                                       "-of", "json", video], capture_output=True, text=True).stdout)
    times = [float(f["pts_time"]) for f in probe.get("frames", [])]
    x, y, w, h = region
    sw, sh = w // 2, h // 2  # a blank pane covers the whole page: a 2x2 average keeps its colour
    raw = subprocess.run([ffmpeg, "-v", "error", "-i", video, "-fps_mode", "passthrough", "-vf",
                          f"crop={sw * 2}:{sh * 2}:{x}:{y},scale={sw}:{sh}:flags=area", "-f", "rawvideo", "-pix_fmt",
                          "rgb24", "-"], capture_output=True).stdout
    size = sw * sh * 3
    keep = [(py * sw + px) * 3 for py in range(sh) for px in range(sw)
            if not any(mx - 4 <= x + px * 2 + 1 < mx + mw + 4 and my - 4 <= y + py * 2 + 1 < my + mh + 4
                       for mx, my, mw, mh in masks)]
    frames = []
    for k in range(len(raw) // size):
        buf = raw[k * size:(k + 1) * size]
        blue = white = magenta = 0
        for o in keep:
            r, g, b = buf[o], buf[o + 1], buf[o + 2]
            if is_blue(r, g, b):
                blue += 1
            elif r > 215 and g > 215 and b > 215:
                white += 1
            elif r > 190 and b > 190 and g < 110:
                magenta += 1
        t = times[k] if k < len(times) else None
        frames.append({"i": k, "t": t, "page_ms": None if t is None else start_ms + t * 1000,
                       "blue": round(blue / len(keep), 4), "white": round(white / len(keep), 4),
                       "magenta": round(magenta / len(keep), 4)})
    baseline = statistics.median(f["blue"] for f in frames) if frames else 0
    for f in frames:
        f["blank"] = f["blue"] < baseline - 0.25 or f["white"] > 0.25 or f["magenta"] > 0.25
    vis, focus, msgs = page_log(result, "__vis"), page_log(result, "__focus"), page_log(result, "__msgs")
    media, vgaps = page_log(result, "__media"), page_log(result, "__vgaps")
    clicks = result.get("clicks") or []
    totals = {"blank": 0, "flips": 0, "pauses": 0, "video_gaps": 0, "focus_lost": 0}
    rows = []
    for c in clicks:
        at, end = c["at"] * 1000, c["at"] * 1000 + 1000

        def within(t, at=at, end=end):
            return at - 20 <= t <= end
        near = [f for f in frames if f["page_ms"] is not None and within(f["page_ms"])]
        bad = [f for f in near if f["blank"]]
        flips = [e for e in vis[1:] if within(e[0])]
        pauses = [e for e in media if within(e[0]) and e[1] == "pause"]
        gaps = [g for g in vgaps if g[0] <= end and g[0] + g[1] >= at]
        blurs = [e for e in focus if within(e[0]) and e[1] == "blur"]
        handed = [m for m in msgs if at - 20 <= m[0] <= at + 1500 and len(m) > 2 and m[2] is True]
        focus_state = "kept" if not blurs else ("handed to the popup" if handed else "lost")
        totals["blank"] += len(bad)
        totals["flips"] += len(flips)
        totals["pauses"] += len(pauses)
        totals["video_gaps"] += len(gaps)
        totals["focus_lost"] += focus_state == "lost"
        rows.append({"kind": c["kind"], "at_ms": at, "frames": len(near), "blank_frames": [f["t"] for f in bad],
                     "visibility": flips, "pauses": pauses, "video_gaps": gaps, "focus": focus_state})
        print(f"{c['kind']:5s} +{(at - start_ms) / 1000:6.3f}s: {len(near):3d} frames, {len(bad)} blank; visibility "
              f"{[e[1] for e in flips]}; video pauses {len(pauses)}, gaps {[g[1] for g in gaps]}; focus {focus_state}",
              flush=True)
    activates = result.get("activates")
    checks = {
        "pane: no frame shows something other than the opener": (totals["blank"] == 0, True),
        "page: the opener never goes hidden": (totals["flips"] == 0, require_page),
        "page: the opener's video never pauses": (totals["pauses"] == 0, require_page),
        "page: the opener's video never stops for over 120 ms": (totals["video_gaps"] == 0, require_page),
        "page: focus is kept or handed to the popup": (totals["focus_lost"] == 0 if activates else None,
                                                       require_page and bool(activates)),
    }
    failed = [name for name, (ok, required) in checks.items() if required and ok is False]
    print(f"frames {len(frames)} (baseline blue {baseline}) of {len(keep)} pixels in {region}; clicks {len(clicks)}",
          flush=True)
    for name, (ok, required) in checks.items():
        word = "n/a " if ok is None else ("PASS" if ok else ("FAIL" if required else "fail"))
        print(f"  {word} {name}{'' if required else ' (not required)'}", flush=True)
    for k in ("host_before_launch", "host_before_rec", "host_after_rec"):
        hs = result.get(k) or {}
        print(f"  host {k}: clean={hs.get('clean')} pressure={hs.get('pressure_level')} free={hs.get('free_percent')}% "
              f"in front of the app: {[(o.get('app'), o.get('title')) for o in hs.get('in_front_of_app') or []]}", flush=True)
    verdict = {"region": region, "masks": masks, "pixels": len(keep), "frames": frames, "baseline_blue": baseline,
               "per_click": rows, "totals": totals,
               "checks": {name: {"ok": ok, "required": required} for name, (ok, required) in checks.items()},
               "failed": failed}
    json.dump(verdict, open(os.path.join(run, "verdict.json"), "w"), indent=1)
    if len(clicks) == 0 or not frames:
        return 2
    return 1 if failed else 0


# --- run -------------------------------------------------------------------------------------------------------

def host_state(driver, app_pid=-1):
    """The host's memory pressure, every other app's on-screen window over the test area, and (once the app's window is
    up) those in front of that window: a system dialog there (an out-of-memory Force Quit panel, a privacy prompt)
    covers the page the recording measures. clean: pressure normal and nothing in front of the app's window (before
    the app is up: no other window over the area at all). Stacking is CuaDriver's z_index (larger is nearer the
    front); a window with no z_index counts as in front."""
    def out(*cmd):
        try:
            return subprocess.run(cmd, capture_output=True, text=True, timeout=20).stdout
        except (OSError, subprocess.SubprocessError):
            return ""
    level = out("sysctl", "-n", "kern.memorystatus_vm_pressure_level").strip()
    free = re.search(r"free percentage:\s*(\d+)%", out("memory_pressure", "-Q"))
    try:
        windows = json.loads(out(driver, "call", "list_windows", "{}") or "{}").get("windows", [])
    except ValueError:
        windows = []
    over = []
    own = [w for w in windows if w.get("pid") == app_pid and w.get("layer", 0) == 0 and w.get("is_on_screen", True)]
    main = max(own, key=lambda w: (w.get("bounds") or {}).get("width", 0) * (w.get("bounds") or {}).get("height", 0),
               default=None)
    for w in windows:
        b = w.get("bounds") or {}
        bx, by, bw, bh = b.get("x", 0), b.get("y", 0), b.get("width", 0), b.get("height", 0)
        if (w.get("pid") == app_pid or w.get("app_name") in SYSTEM_CHROME or not w.get("is_on_screen", True)
                or not 0 <= w.get("layer", 0) < 20 or bw < 40 or bh < 40):
            continue
        if w.get("app_name") == "Cua Driver" and not w.get("title"):
            continue  # the recorder's own clear full-display overlay (one per driver process)
        if bx < HOST_AREA[2] and bx + bw > HOST_AREA[0] and by < HOST_AREA[3] and by + bh > HOST_AREA[1]:
            over.append({"app": w.get("app_name"), "title": w.get("title"), "pid": w.get("pid"), "bounds": [bx, by, bw, bh],
                         "z_index": w.get("z_index")})
    state = {"pressure_level": int(level) if level.isdigit() else level,
             "free_percent": int(free.group(1)) if free else None, "windows_over_area": over}
    if main is not None:
        mb = main.get("bounds") or {}
        mz = main.get("z_index")
        state["app_window"] = {"bounds": [mb.get("x"), mb.get("y"), mb.get("width"), mb.get("height")], "z_index": mz}
        state["in_front_of_app"] = [
            o for o in over
            if o["bounds"][0] < mb.get("x", 0) + mb.get("width", 0) and o["bounds"][0] + o["bounds"][2] > mb.get("x", 0)
            and o["bounds"][1] < mb.get("y", 0) + mb.get("height", 0) and o["bounds"][1] + o["bounds"][3] > mb.get("y", 0)
            and (o["z_index"] is None or mz is None or o["z_index"] > mz)]
        state["clean"] = state["pressure_level"] == 1 and not state["in_front_of_app"]
    else:
        state["clean"] = state["pressure_level"] == 1 and not over
    return state


def run_app(opts):
    from tab_switch_capture import CUA_DRIVER, CaptureError, CuaSession
    import bench_launch

    app = os.path.realpath(opts.app)
    name = os.path.basename(app)
    tag = name[len("cmux DEV "):-len(".app")] if name.startswith("cmux DEV ") else None
    if not tag:
        sys.exit(f"popup-opener: {app} is not a tagged cmux DEV app")
    sock = f"/tmp/cmux-debug-{tag}.sock"
    out_dir = os.path.abspath(opts.out)
    os.makedirs(out_dir, exist_ok=True)
    result = {"app": app, "tag": tag, "cycles": opts.cycles}

    def rpc(method, params=None, timeout=60):
        try:
            c = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            c.settimeout(timeout)
            c.connect(sock)
            c.sendall((json.dumps({"id": 1, "method": method, "params": params or {}}) + "\n").encode())
            b = b""
            while not b.endswith(b"\n"):
                ch = c.recv(1 << 22)
                if not ch:
                    break
                b += ch
            c.close()
            r = json.loads(b)
            return r.get("result") if r.get("ok") else {"error": r.get("error")}
        except (OSError, ValueError) as e:
            return {"error": str(e)}

    def page_eval(script, tab=None):
        r = rpc("browser.page.eval", {"script": script, **({"tab": tab} if tab else {})}, timeout=20)
        return r if isinstance(r, dict) else {"error": r}

    def wait(pred, seconds, step=0.25):
        end = time.time() + seconds
        while time.time() < end:
            v = pred()
            if v:
                return v
            time.sleep(step)  # test harness: polling a live app
        return None

    pages = {"/opener.html": OPENER, "/popup.html": POPUP}

    class Pages(http.server.BaseHTTPRequestHandler):
        def do_GET(self):  # noqa: N802
            body = pages.get(self.path.split("?")[0])
            self.send_response(200 if body else 404)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.end_headers()
            self.wfile.write((body or "").encode())

        def log_message(self, *_):
            pass

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Pages)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    base = f"http://127.0.0.1:{server.server_address[1]}/"
    if os.path.exists(sock):
        os.unlink(sock)
    bench_launch.start_fresh_state(tag)
    cfg = os.path.join(out_dir, "cmux.json")
    with open(cfg, "w") as f:
        f.write("{}\n")
    with open(os.path.join(app, "Contents/Info.plist"), "rb") as f:
        binary = os.path.join(app, "Contents/MacOS", plistlib.load(f)["CFBundleExecutable"])
    env = {"HOME": os.environ["HOME"], "USER": os.environ.get("USER", ""), "TMPDIR": os.environ.get("TMPDIR", "/tmp"),
           "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "SHELL": "/bin/zsh", "CMUX_DEV_BACKEND_MODE": "local",
           "CMUX_NEXT_AGENT_PANE_MOCK": "1", "CMUX_NEXT_SOCKET_MODE": "automation", "CMUX_NEXT_CHIEF_ISOLATED": "1",
           "ACPMUX_AGENT_LAUNCH": "deny", "CMUX_NEXT_CONFIG_FILE": cfg, "CMUX_NEXT_TEST_WINDOW_FRAME": "40,40,1300,860",
           "CMUX_IN_TREE_PAGES": "1"}
    # On a leased capture Mac the app activates as for a person, so focus is measured; --no-activate keeps it back.
    if opts.no_activate:
        env["CMUX_NEXT_NO_ACTIVATE"] = "1"
    result["activates"] = not opts.no_activate
    result["host_before_launch"] = host_state(CUA_DRIVER)
    log = open(os.path.join(out_dir, "app.log"), "a")
    proc = subprocess.Popen([binary], env=env, stdout=log, stderr=log, stdin=subprocess.DEVNULL, start_new_session=True)
    result["pid"] = proc.pid
    session = None
    code = 2
    try:
        if not wait(lambda: (lambda r: isinstance(r, dict) and r.get("windows"))(rpc("debug.windows", timeout=5)), 150, 0.5):
            not_measured("the app's socket never listed a window")
        cef = rpc("debug.cef") or {}
        result["in_tree"], result["fork_api"] = cef.get("in_tree"), (cef.get("windows") or {}).get("fork_api")
        result["open"] = rpc("action.run", {"action": "openBrowser.chromium", "args": {"url": base + "opener.html"},
                                            "focus": True, "origin": "script"})
        ready = wait(lambda: (lambda r: r if r.get("value") is True else None)(
            page_eval("document.title === 'popup opener' && document.readyState === 'complete'")), 60, 0.5)
        tab = ready.get("tab") if ready else None
        if not tab:
            not_measured("the opener page never loaded")
        result["tab"] = tab
        rpc("action.run", {"action": "tab.focus", "target": f"tab:{tab}", "focus": True, "origin": "script"})
        if opts.no_activate:
            # The window becomes key without activating the app, as a person's click makes it.
            result["make_key"] = rpc("debug.key", {"sequence": [{"key_code": 56, "down": True, "after_ms": 0},
                                                                {"key_code": 56, "down": False, "after_ms": 20}],
                                                   "key_window": "shell"})
        wait(lambda: page_eval("window.__vframes > 30", tab).get("value") is True, 10, 0.25)

        def centre(el):
            v = page_eval(f"JSON.stringify((r => [r.x + r.width / 2, r.y + r.height / 2])"
                          f"(document.getElementById('{el}').getBoundingClientRect()))", tab).get("value")
            return json.loads(v) if isinstance(v, str) else None
        pop, oauth = centre("pop"), centre("oauth")
        result["focus_before"] = page_eval("document.hasFocus()", tab).get("value")
        result["host_before_rec"] = host_state(CUA_DRIVER, proc.pid)
        if not result["host_before_rec"].get("clean"):
            not_measured("the host is not clean (memory pressure, or another window in front of the app's): "
                         f"{json.dumps(result['host_before_rec'])[:600]}")
        session = CuaSession()
        session.open()
        rec = os.path.join(out_dir, "rec")
        session.start(rec)
        result["rec_started_at"] = time.time()
        time.sleep(1.0)  # test harness: steady frames before the first popup
        clicks = []
        for i in range(opts.cycles):
            t = time.time()
            r = rpc("debug.mouse", {"target": "page", "x": pop[0], "y": pop[1]})
            clicks.append({"kind": "plain", "at": t, "reply": str(r)[:200]})
            time.sleep(1.2)  # test harness: the popup is up
            if i == 0:
                result["popups_open"] = rpc("debug.popups")
            page_eval("window.__w && window.__w.close(); true", tab)
            time.sleep(1.3)  # test harness: the popup closes and the opener settles
        for _ in range(opts.cycles):
            t = time.time()
            r = rpc("debug.mouse", {"target": "page", "x": oauth[0], "y": oauth[1]})
            clicks.append({"kind": "oauth", "at": t, "reply": str(r)[:200]})
            time.sleep(2.8)  # test harness: the sign-in popup closes itself after 1.2 s
        result["clicks"] = clicks
        result["video"] = session.stop(rec)
        result["host_after_rec"] = host_state(CUA_DRIVER, proc.pid)
        for key in ("__vis", "__focus", "__raf", "__opened", "__msgs", "__media", "__vgaps", "__vframes"):
            result["page" + key] = page_eval(f"JSON.stringify(window.{key})", tab).get("value")
        code = 0
    except CaptureError as error:
        result["capture_error"] = str(error)
        print(f"popup-opener: not measured: {error}", flush=True)
    finally:
        if session is not None:
            session.close()
        rpc("debug.quit", timeout=10)
        try:
            proc.wait(timeout=15)
        except subprocess.TimeoutExpired:
            proc.kill()  # our own child, by its pid
        server.shutdown()
        with open(os.path.join(out_dir, "result.json"), "w") as f:
            json.dump(result, f, indent=1, default=str)
    if code:
        return code
    print(f"popup-opener: run kept in {out_dir}", flush=True)
    return judge(out_dir, [], opts.require_page)


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--app", help="tagged cmux DEV .app (run mode)")
    parser.add_argument("--judge", help="judge a kept run folder (judge mode)")
    parser.add_argument("--out", default=os.environ.get("NX_ARTIFACTS") or tempfile.mkdtemp(prefix="popup-opener-"))
    parser.add_argument("--cycles", type=int, default=4, help="popups of each kind (default 4: 8 popups)")
    parser.add_argument("--no-activate", action="store_true", help="keep the app in the background (focus not measured)")
    parser.add_argument("--require-page", action="store_true",
                        help="also fail on the page checks (an engine that opens popups as background tabs)")
    parser.add_argument("--mask", action="append", default=[], help="judge: x,y,w,h display pixels to leave out")
    opts = parser.parse_args()
    if opts.judge:
        return judge(opts.judge, [[int(v) for v in m.split(",")] for m in opts.mask], opts.require_page)
    if not opts.app:
        apps = sorted(glob.glob(os.path.expanduser("~/Library/Developer/Xcode/DerivedData/*/Build/Products/Debug/cmux DEV *.app")))
        parser.error("--app is required" + (f" (built here: {apps[-1]})" if apps else ""))
    return run_app(opts)


if __name__ == "__main__":
    sys.exit(main())
