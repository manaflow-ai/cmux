#!/usr/bin/env python3
"""Live check: a hidden background Chromium tab freezes after `browser.freezeHiddenTabs`, in-tree pages on or off,
and every tab that must keep running does (2026-12-02: with in-tree pages on, a hidden tab ran about 50 animation
frames a second, its document "hidden", and never froze).

  hidden-tab-freeze-live.py (--app "/path/cmux DEV <tag>.app" | --socket SOCK --pid PID) --out DIR
      [--in-tree on|off] [--freeze-wait 75] [--window 12] [--no-rehide] [--shots] [--label NAME]

In a new workspace it opens eight Chromium tabs in one pane, each page counting its own animation frames and
logging its `visibilitychange`, `freeze` and `resume` events with wall time and frame count:

  probe     a plain animated page                  hidden, no neighbor: must freeze, run no frames, cost no CPU
  video     a muted looping file video             hidden: Chromium pauses the video at the hide, then it freezes
  audio     a running Web Audio context            hidden: the freeze policy keeps it awake (`PageProbe.webAudio`)
  near1     a plain page beside the shown tab      the neighbor wake keeps it awake (`browser.keepNeighborTabsAwake`)
  shown     a plain page, the pane's shown tab     must keep drawing
  near2     a plain page beside the shown tab      as near1
  stream    a muted canvas `captureStream()` video  the policy keeps it awake: its video plays on (`PageProbe.mediaPlays`)
  agent     a plain page an agent keeps calling    must answer each call and never freeze

Each page is served from a site of its own (`<role>.localhost`), so each of the eight, the seven hidden ones included,
has a renderer process of its own, whose CPU is read with `ps` over the window.

Each tab is opened in turn, which hides the one before it as a person's new tab does. Then the shown tab shows and the
script waits until `probe` and `video` froze (`debug.surfaces` hibernation.frozen) or `--freeze-wait` passes. Over
the next `--window` seconds it reads the renderers' CPU and calls `agent` every 3 s (`browser.page.eval`, an agent's
call); it never reads another hidden page then (an agent call thaws a page). After the window `probe` shows: it must be
visible and draw within 1 s. Then every page's own log gives what it did in the window: frames per second, whether it
got a `freeze`, its video's state and its audio context's. Unless `--no-rehide`, `probe` is then hidden a second time
and the same is read after the next freeze.

`--in-tree on|off` checks the build runs in that mode (`debug.cef` in_tree); `--shots` writes window pictures through
CuaDriver (never focus). Writes DIR/results.json. Exit 0: every check passed; 1: a check failed; 2: inconclusive
(setup failed or the mode differs). It never activates the app or posts system-wide input.
"""
import argparse, http.server, json, os, socket, subprocess, sys, threading, time
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind, a macOS Local Network ask: tests/test_python_http_server_no_lookup.py
sys.path.append(os.path.join(os.path.dirname(os.path.abspath(__file__)), '.'))
try:
    from safe_log import safe_print  # noqa: E402  (a line in a cleanup path never skips the kill)
except ImportError:  # a copy of this script outside scripts/: the same helper (scripts/cmux-next/safe_log.py)
    def safe_print(*args, **kwargs):
        try:
            print(*args, **kwargs)
        except (BrokenPipeError, OSError, ValueError):
            pass

HERE = os.path.dirname(os.path.abspath(__file__))
CUA = "/Applications/CuaDriver.app/Contents/MacOS/cua-driver"

parser = argparse.ArgumentParser()
parser.add_argument("--app")
parser.add_argument("--socket")
parser.add_argument("--pid", type=int)
parser.add_argument("--out", required=True)
parser.add_argument("--in-tree", choices=["on", "off"], help="the mode the build must run in (debug.cef in_tree)")
parser.add_argument("--freeze-wait", type=float, default=75.0, help="seconds to wait for probe and video to freeze")
parser.add_argument("--window", type=float, default=12.0, help="seconds of the measurement window after the freeze")
parser.add_argument("--no-rehide", action="store_true", help="skip hiding probe again by a plain switch")
parser.add_argument("--shots", action="store_true", help="window pictures through CuaDriver (needs --pid or --app)")
parser.add_argument("--label", default="")
opts = parser.parse_args()
if not opts.app and not opts.socket:
    parser.error("--app or --socket is required")
OUT = os.path.abspath(opts.out)
os.makedirs(OUT, exist_ok=True)
RESULTS = {"label": opts.label, "app": opts.app, "socket": opts.socket, "checks": [], "tabs": {}, "phases": {}}

# The page's own record: every frame counted (`__frames`), its events with wall time and frame count, and a sample
# every 250 ms (a frozen page runs none; a hidden one is throttled to about one a second). The page sends it to this
# script's server (`/report`) at each event and about once a second, so nothing reads a page from outside: an agent's
# first call into a tab rebuilds its page, and one into a hidden tab lends it a window of its own and keeps it drawing.
COMMON = """<script>
window.__frames = 0; window.__log = []; window.__samples = [];
const role = location.search.slice(1), extra = () => (window.__extra ? window.__extra() : null);
let sent = 0;
const report = () => { const samples = window.__samples.slice(sent); sent = window.__samples.length;
  fetch('/report', {method: 'POST', keepalive: true, body: JSON.stringify({role, frames: window.__frames,
    vs: document.visibilityState, log: window.__log, samples, extra: extra()})}).catch(() => {}); };
const note = (kind, state, more) => { window.__log.push([Date.now(), kind, state, window.__frames, more === undefined ? extra() : more]); report(); };
setInterval(report, 1000);
window.__note = note;
note('start', document.visibilityState);
// On each show, the first animation frame after it ('frame'): when the shown page drew again.
document.addEventListener('visibilitychange', () => {
  note('change', document.visibilityState);
  if (!document.hidden) { summary(); requestAnimationFrame(() => note('frame', document.visibilityState)); }
});
document.addEventListener('freeze', () => note('freeze', 'frozen'));
document.addEventListener('resume', () => note('resume', document.visibilityState));
setInterval(() => window.__samples.push([Date.now(), window.__frames, document.visibilityState, extra()]), 250);
const label = document.getElementById('t');
const tick = (now) => { window.__frames++; label.textContent = document.title + '  ' + (now / 1000).toFixed(1) + ' s  frames ' + window.__frames; requestAnimationFrame(tick); };
requestAnimationFrame(tick);
// On each show: what the page did in its last hide that lasted, from its own log (frames counted at the hide and at
// the show). A show can come as visible, hidden, visible within a few ms: such a blink is not the hide.
function summary() {
  const log = window.__log;
  for (let i = log.length - 2; i >= 0; i--) {
    if (log[i][1] !== 'change' || log[i][2] !== 'hidden') continue;
    const j = log.findIndex((e, k) => k > i && e[1] === 'change' && e[2] === 'visible');
    if (j < 0 || log[j][0] - log[i][0] < 250) continue;
    const secs = (log[j][0] - log[i][0]) / 1000, frames = log[j][3] - log[i][3];
    const freezes = log.slice(i, j).filter(e => e[1] === 'freeze').length;
    document.getElementById('s').textContent = 'last hide ' + secs.toFixed(1) + ' s: frames while hidden ' + frames +
      ' (' + (frames / secs).toFixed(1) + '/s), freeze events ' + freezes;
    return;
  }
}
</script>"""


def page(title, body="", script=""):
    return ("<!doctype html><title>%s</title><body style=\"margin:0;background:#16324a;color:#fff;font:24px -apple-system\">"
            "<div id=t style=\"padding:20px\">%s</div><div id=s style=\"padding:0 20px;font-size:18px;color:#9cf\"></div>%s"
            % (title, title, body)) + script + COMMON


PAGES = {
    "probe.html": page("probe"),
    "plain.html": page("plain"),
    "video.html": page("video", "<video id=v muted autoplay loop playsinline src=\"clip.webm\" style=\"width:60%\"></video>",
                       "<script>const v = document.getElementById('v');"
                       "window.__extra = () => ({paused: v.paused, t: +v.currentTime.toFixed(2)});"
                       "v.addEventListener('pause', () => window.__note && window.__note('vpause', document.visibilityState, null));"
                       "v.addEventListener('play', () => window.__note && window.__note('vplay', document.visibilityState, null));</script>"),
    "stream.html": page("stream", "<video id=v muted playsinline style=\"width:60%\"></video>",
                        "<script>const c = document.createElement('canvas'); c.width = 320; c.height = 180; const g = c.getContext('2d');"
                        "setInterval(() => { g.fillStyle = '#12324a'; g.fillRect(0, 0, 320, 180); g.fillStyle = '#4cf';"
                        " g.fillRect((Date.now() / 4) % 320, 70, 40, 60); }, 33);"
                        "const v = document.getElementById('v'); v.srcObject = c.captureStream(30); v.play();"
                        "window.__extra = () => ({paused: v.paused, t: +v.currentTime.toFixed(2)});</script>"),
    # The context starts on an agent's call (it carries the person's activation); a context nobody started stays suspended.
    "audio.html": page("audio", "", "<script>window.__ctx = null;"
                       "window.startAudio = () => { const ctx = window.__ctx || new AudioContext(); window.__ctx = ctx;"
                       " if (!ctx.__osc) { const o = ctx.createOscillator(), gain = ctx.createGain(); gain.gain.value = 0.0005;"
                       " o.connect(gain).connect(ctx.destination); o.start(); ctx.__osc = o; } return ctx.resume().then(() => ctx.state); };"
                       "window.__extra = () => (window.__ctx ? {state: window.__ctx.state, t: +window.__ctx.currentTime.toFixed(2)} : null);</script>"),
}
CLIPS = {"clip.webm": "hidden-video-thaw-live.webm"}
# role: (host, page), opened in this order. Each role is its own site (`<role>.localhost`: Chromium resolves every
# `*.localhost` name to loopback, and each is a site of its own), so each page has a renderer process of its own.
ROLES = [("probe", "probe.localhost", "probe.html"), ("video", "video.localhost", "video.html"),
         ("audio", "audio.localhost", "audio.html"), ("near1", "near1.localhost", "plain.html"),
         ("shown", "shown.localhost", "plain.html"), ("near2", "near2.localhost", "plain.html"),
         ("stream", "stream.localhost", "stream.html"), ("agent", "agent.localhost", "plain.html")]
# What each page reported (`/report`): its latest log, frame count and visibility, and every sample it sent.
REPORTS = {}
REPORTS_LOCK = threading.Lock()


def record(role):
    """`role`'s page as it last reported: {"vs", "frames", "log", "samples", "extra", "at"}; {} before its first report."""
    with REPORTS_LOCK:
        got = REPORTS.get(role) or {}
        return dict(got, samples=list(got.get("samples") or []))


class Pages(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        if self.path != "/report":
            self.send_error(404)
            return
        try:
            body = json.loads(self.rfile.read(int(self.headers.get("Content-Length") or 0)) or b"{}")
        except ValueError:
            body = {}
        role = body.get("role")
        if role:
            with REPORTS_LOCK:
                got = REPORTS.setdefault(role, {"samples": []})
                if body.get("log") and got.get("log") and body["log"][0][0] != got["log"][0][0]:
                    got["reloads"] = got.get("reloads", 0) + 1  # a new document: its page loaded again
                got.update({k: body.get(k) for k in ("vs", "frames", "log", "extra")}, at=time.time() * 1000)
                got["samples"].extend(body.get("samples") or [])
        self.send_response(204)
        self.end_headers()

    def do_GET(self):
        path = self.path.split("?", 1)[0].lstrip("/")
        if path in CLIPS:
            with open(os.path.join(HERE, CLIPS[path]), "rb") as f:
                body, kind = f.read(), "video/webm"
        elif path in PAGES:
            body, kind = PAGES[path].encode(), "text/html; charset=utf-8"
        else:
            self.send_error(404)
            return
        self.send_response(200)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)


class Server6(http.server.ThreadingHTTPServer):
    address_family = socket.AF_INET6


# `*.localhost` resolves to ::1 or 127.0.0.1: one port on both. A port free on one may be taken on the other: tried again.
for _attempt in range(20):
    server4 = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Pages)
    PORT = server4.server_address[1]
    try:
        servers = [server4, Server6(("::1", PORT), Pages)]
        break
    except OSError:
        server4.server_close()
else:
    sys.exit("no port free on both 127.0.0.1 and ::1")
for s in servers:
    threading.Thread(target=s.serve_forever, daemon=True).start()


def url(host, path):
    return "http://%s:%d/%s" % (host, PORT, path)


bench = None
if opts.app:
    sys.path.insert(0, HERE)
    from bench_launch import BenchApp  # noqa: E402
    bench = BenchApp(opts.app, out=OUT, window=(40, 40, 1300, 860), screen="0")


def rpc(method, params=None, timeout=60):
    if bench is not None:
        reply = bench.rpc(method, params, timeout=timeout)
        return reply if isinstance(reply, dict) else {"value": reply}
    try:
        conn = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        conn.settimeout(timeout)
        conn.connect(opts.socket)
        conn.sendall((json.dumps({"id": 1, "method": method, "params": params or {}}) + "\n").encode())
        buf = b""
        while not buf.endswith(b"\n"):
            chunk = conn.recv(1 << 22)
            if not chunk:
                break
            buf += chunk
        conn.close()
        reply = json.loads(buf)
    except (OSError, ValueError) as error:
        return {"error": str(error), "unreachable": True}
    result = reply.get("result") if reply.get("ok") else {"error": reply.get("error")}
    return result if isinstance(result, dict) else {"value": result}


def action(name, args=None, target=None):
    query = {"action": name, "focus": True, "origin": "script"}
    if args:
        query["args"] = args
    if target:
        query["target"] = target
    return rpc("action.run", query)


def wait(check, seconds, step=0.25):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:  # bounded wait for the app's own state
        value = check()
        if value:
            return value
        time.sleep(step)  # sleep-ok: the poll tick of a bounded wait on the app's state
    return None


def check(ok, what):
    print(("ok   " if ok else "FAIL ") + what, flush=True)
    RESULTS["checks"].append({"ok": bool(ok), "what": what})


def save():
    with open(os.path.join(OUT, "results.json"), "w") as f:
        json.dump(RESULTS, f, indent=1, default=str)


def page_eval(tab, script, timeout=20):
    """An agent's call into `tab` (`browser.page.eval`): it thaws a frozen page and lends a hidden one a render window."""
    reply = rpc("browser.page.eval", {"script": script, "tab": tab}, timeout=timeout)
    value = reply.get("value")
    try:
        return json.loads(value) if isinstance(value, str) else {"error": value if value is not None else reply}
    except ValueError:
        return {"error": value}


def current_workspace():
    window = ((rpc("debug.focus").get("windows") or [{}])[0]).get("workspace")
    return window.get("workspace") if isinstance(window, dict) else window


def hibernation():
    return rpc("debug.surfaces").get("hibernation") or {}


def frozen():
    return set(hibernation().get("frozen") or [])


def panes():
    found = []

    def walk(node):
        if isinstance(node, dict):
            if isinstance(node.get("tabs"), list) and str(node.get("id", "")).startswith("pane_"):
                found.append(node)
                return
            for value in node.values():
                walk(value)
        elif isinstance(node, list):
            for value in node:
                walk(value)
    walk(rpc("snapshot.get").get("topology") or {})
    return found


def pane_of(tab):
    return next((pane for pane in panes() if any(t.get("id") == tab for t in pane["tabs"])), None)


def shell_windows():
    windows = [w for w in (rpc("debug.window_list").get("windows") or []) if w.get("class") == "ShellWindow"]
    return sorted(windows, key=lambda w: w.get("id") or 0)


def shot(name):
    """The app's first window through CuaDriver (no focus taken); the file, or None."""
    pid = opts.pid or (bench.process.pid if bench is not None and bench.process else None)
    if not opts.shots or not pid or not os.path.exists(CUA):
        return None
    windows = shell_windows()
    if not windows:
        return None
    path = os.path.join(OUT, name + ".png")
    subprocess.run([CUA, "call", "get_window_state", json.dumps({"pid": int(pid), "window_id": int(windows[0]["id"]),
                    "include_accessibility_tree": False, "screenshot_out_file": path})], capture_output=True, timeout=60)
    return path if os.path.exists(path) else None


def show_burst(prefix, shown_at, limit_ms=1200, most=12):
    """Window pictures, as fast as they come, from a show until `limit_ms` after it: [{asked_ms, came_ms, file}]."""
    burst = []
    while opts.shots and time.time() * 1000 - shown_at < limit_ms and len(burst) < most:
        asked = time.time() * 1000
        path = shot("%s-%02d" % (prefix, len(burst)))
        burst.append({"asked_ms": round(asked - shown_at), "came_ms": round(time.time() * 1000 - shown_at),
                      "file": os.path.basename(path) if path else None})
    return burst


def show_timing(record_, shown_at):
    """When a page shown at `shown_at` (wall ms) read visible and drew its first animation frame after that, in ms."""
    log = record_.get("log") or []
    vis = next((e for e in log if e[1] == "change" and e[2] == "visible" and e[0] >= shown_at - 50), None)
    drew = next((e for e in log if e[1] == "frame" and vis is not None and e[0] >= vis[0]), None)
    return {"visible_after_ms": round(vis[0] - shown_at) if vis else None,
            "first_frame_after_ms": round(drew[0] - shown_at) if drew else None}


def app_pid():
    return opts.pid or (bench.process.pid if bench is not None and bench.process else None)


SEEN_RENDERERS = {}  # role: {client: pid}, every renderer a role's page was seen in (a hidden page may report none)


def renderers_by_role():
    """{role: {client: pid}}: each role's renderer processes (`renderers.list`, matched by the page URL's host), with
    every one seen before: Chromium names no renderer for some hidden pages, and each role's site keeps its process."""
    report = rpc("renderers.list", {"interval_ms": 0}, timeout=20)
    RESULTS.setdefault("renderers", []).append(report)
    pids = {h.get("client"): h.get("pid") for h in (report.get("helpers") or []) if h.get("client") is not None}
    hosts = {host: role for role, host, _p in ROLES}
    for page_ in report.get("pages") or []:
        host = (page_.get("url") or "").split("://", 1)[-1].split("/", 1)[0].rsplit(":", 1)[0]
        if host in hosts:
            SEEN_RENDERERS.setdefault(hosts[host], {}).update({c: pids.get(c) for c in (page_.get("renderer_clients") or [])})
    return {role: {c: pids.get(c) or pid for c, pid in (SEEN_RENDERERS.get(role) or {}).items()} for role, _h, _p in ROLES}


def page_loaded(tab):
    """The tab's page has loaded (`renderers.list` names its browser for the tab, `debug.cef_pages` has it not loading)."""
    report = rpc("renderers.list", {"interval_ms": 0}, timeout=20)
    browsers = {p.get("browser") for p in report.get("pages") or [] if (p.get("owner") or {}).get("tab") == tab}
    pages = [p for p in (rpc("debug.cef_pages").get("pages") or []) if p.get("browser") in browsers]
    return bool(pages) and all(not p.get("loading") for p in pages)


def cpu_seconds(pids):
    """{pid: CPU seconds} of `pids` (`ps`)."""
    pids = sorted({int(p) for p in pids if p})
    if not pids:
        return {}
    out = subprocess.run(["ps", "-o", "pid=,time=", "-p", ",".join(map(str, pids))], capture_output=True, text=True).stdout
    found = {}
    for line in out.splitlines():
        parts = line.split()
        if len(parts) != 2:
            continue
        seconds = 0.0
        for field in parts[1].replace("-", ":").split(":"):
            seconds = seconds * 60 + float(field)
        found[int(parts[0])] = seconds
    return found


def app_renderers():
    """{pid: client} of this app's renderer processes (`renderers.list` helpers whose command line is a renderer's):
    Chromium names no renderer for some pages, so the window also measures them all."""
    report = rpc("renderers.list", {"interval_ms": 0}, timeout=20)
    helpers = {int(h["pid"]): h.get("client") for h in (report.get("helpers") or []) if h.get("pid")}
    if not helpers:
        return {}
    out = subprocess.run(["ps", "-o", "pid=,command=", "-p", ",".join(map(str, helpers))], capture_output=True, text=True).stdout
    return {int(line.split(None, 1)[0]): helpers.get(int(line.split(None, 1)[0])) for line in out.splitlines()
            if "--type=renderer" in line}


def app_processes():
    """{pid: kind} of the app and every process under it (its helpers: renderers, GPU, network, utilities), by `ps`:
    what the app as a whole spends, whichever renderer a page is in."""
    root = app_pid()
    if not root:
        return {}
    out = subprocess.run(["ps", "-A", "-o", "pid=,ppid=,command="], capture_output=True, text=True).stdout
    parent, kind = {}, {}
    for line in out.splitlines():
        parts = line.split(None, 2)
        if len(parts) < 3:
            continue
        pid, ppid = int(parts[0]), int(parts[1])
        parent[pid] = ppid
        kind[pid] = next((t.split("=", 1)[1] for t in parts[2].split() if t.startswith("--type=")), "app")
    found = {root: "app"}
    grew = True
    while grew:
        grew = False
        for pid, ppid in parent.items():
            if ppid in found and pid not in found:
                found[pid] = kind.get(pid, "?")
                grew = True
    return found


def cpu_over(roles, before, after, seconds):
    """{role: {"clients", "pids", "cpu_percent"}}: percent of one core each role's renderers spent over `seconds`."""
    out = {}
    for role, clients in roles.items():
        pids = sorted({p for p in clients.values() if p})
        spent = sum(after[p] - before[p] for p in pids if p in before and p in after)
        out[role] = {"clients": sorted(clients), "pids": pids, "cpu_percent": round(100 * spent / seconds, 2)}
    return out


def frames_at(record, t):
    """The page's frame count at wall time `t` (ms): its last log entry or sample at or before `t`."""
    points = [(e[0], e[3]) for e in (record.get("log") or [])] + [(s[0], s[1]) for s in (record.get("samples") or [])]
    before = [f for w, f in points if w <= t]
    return max(before) if before else None


def in_window(record, t0, t1):
    """What the page did in [t0, t1] (wall ms): frames per second, its events, the samples' visibility and extras."""
    f0, f1 = frames_at(record, t0), frames_at(record, t1)
    events = [e for e in (record.get("log") or []) if t0 <= e[0] <= t1]
    samples = [s for s in (record.get("samples") or []) if t0 <= s[0] <= t1]
    return {"fps": round((f1 - f0) * 1000.0 / (t1 - t0), 1) if f0 is not None and f1 is not None else None,
            "events": [e[1] + ":" + str(e[2]) for e in events], "samples": len(samples),
            "states": sorted({s[2] for s in samples}), "extras": [s[3] for s in samples[:1] + samples[-1:]]}


def freezes_since(record, t):
    return [e for e in (record.get("log") or []) if e[1] == "freeze" and e[0] >= t]


AGENT = {"last": 0.0, "calls": []}


def agent_tick(tab):
    """An agent's call into the agent tab, at most every 3 s, from its hide to the end of the window."""
    if time.monotonic() - AGENT["last"] < 3.0:
        return
    AGENT["last"] = asked = time.monotonic()
    answer = page_eval(tab, "JSON.stringify({vs: document.visibilityState, frames: window.__frames})", 10)
    AGENT["calls"].append({"t": time.time() * 1000, "ms": round((time.monotonic() - asked) * 1000), "answer": answer,
                           "selected": (pane_of(tab) or {}).get("selected_tab")})


def measure(tabs, label):
    """The measurement window: each role's renderer CPU over `--window` s; only the agent tab is called."""
    roles = renderers_by_role()
    every = app_renderers()
    whole = app_processes()
    pids = [p for clients in roles.values() for p in clients.values()] + list(every) + list(whole)
    before = cpu_seconds(pids)
    t0 = time.time() * 1000
    start = time.monotonic()
    while time.monotonic() - start < opts.window:
        agent_tick(tabs["agent"])
        time.sleep(max(0.0, min(0.5, opts.window - (time.monotonic() - start))))  # sleep-ok: the window's tick between the agent's calls
    seconds = time.monotonic() - start
    after = cpu_seconds(pids)
    t1 = time.time() * 1000
    calls = [c for c in AGENT["calls"] if t0 <= c["t"] <= t1]
    role_of = {p: role for role, clients in roles.items() for p in clients.values() if p}
    renderers = sorted(({"pid": p, "client": c, "role": role_of.get(p), "cpu_percent": round(100 * (after[p] - before[p]) / seconds, 2)}
                        for p, c in every.items() if p in before and p in after), key=lambda r: -r["cpu_percent"])
    return {"label": label, "t0": t0, "t1": t1, "seconds": round(seconds, 1), "cpu_by_role": cpu_over(roles, before, after, seconds),
            "renderers": renderers, "renderer_cpu_total": round(sum(r["cpu_percent"] for r in renderers), 2),
            "app_cpu_by_kind": {k: round(sum(100 * (after[p] - before[p]) / seconds for p, kk in whole.items()
                                             if kk == k and p in before and p in after), 2) for k in sorted(set(whole.values()))},
            "app_cpu_total": round(sum(100 * (after[p] - before[p]) / seconds for p in whole if p in before and p in after), 2),
            "renderers_busy": sum(1 for r in renderers if r["cpu_percent"] >= 1.0),
            "agent_calls": calls, "frozen": sorted(frozen())}


status = 0
try:
    if bench is not None:
        bench.launch(timeout=180)
    ready = wait(lambda: (lambda t: t if t.get("loaded") and not t.get("settling") else None)(rpc("snapshot.get", {}, 10).get("topology") or {}), 90, 0.5)
    # The engine check runs at CEF ready: until then the mode reads `pending`.
    in_tree = wait(lambda: (lambda v: v if v and v != "pending" else None)(rpc("debug.cef").get("in_tree")), 60, 0.5) or "pending"
    RESULTS["in_tree"] = in_tree
    hib = hibernation()
    RESULTS["hibernation_at_start"] = {k: hib.get(k) for k in ("mode", "pressure", "neighbor_radius")}
    safe_print("in_tree=%s neighbor_radius=%s pressure=%s" % (in_tree, hib.get("neighbor_radius"), hib.get("pressure")), flush=True)
    setup_ok = bool(ready)
    if opts.in_tree and (in_tree == "on") != (opts.in_tree == "on"):
        safe_print("INCONCLUSIVE: the build runs with in_tree=%s, not %s" % (in_tree, opts.in_tree), flush=True)
        setup_ok = False
    first = current_workspace()
    action("workspace.newAtBottom")
    home = wait(lambda: (lambda w: w if w and w != first else None)(current_workspace()), 10)
    setup_ok = setup_ok and bool(home)
    tabs = {}
    if setup_ok:
        for role, host, path in ROLES:
            made = action("openBrowser.chromium", {"url": url(host, path) + "?" + role})
            tab = (made.get("created") or [None])[0]
            tabs[role] = tab
            if not tab:
                break
            # A person's new tab: selected, loaded and drawing before the next one opens.
            if not wait(lambda: (pane_of(tab) or {}).get("selected_tab") == tab, 3, 0.1):
                action("tab.focus", target=tab)  # a late echo of an earlier tab's activation selected that tab again
            ready = wait(lambda: (pane_of(tab) or {}).get("selected_tab") == tab and (record(role).get("frames") or 0) > 30, 30, 0.25)
            if role in ("audio", "agent"):
                # An agent's first call into a tab rebuilds its page (no saved password stays filled), then the next one
                # runs: the audio context starts on it (the call carries a user activation), while the tab shows.
                for _ in range(3):
                    reply = rpc("browser.page.eval", {"script": "window.startAudio ? window.startAudio() : 1", "tab": tab}, timeout=10)
                    if "value" in reply:
                        break
                    wait(lambda: (record(role).get("frames") or 0) > 30 and record(role).get("reloads"), 15, 0.25)
                RESULTS.setdefault("primed", {})[role] = reply
                AGENT["last"] = time.monotonic()
                # The rebuilt page can come back as another selection: the tab shows again, as a person's last open.
                if (pane_of(tab) or {}).get("selected_tab") != tab:
                    action("tab.focus", target=tab)
                    wait(lambda: (pane_of(tab) or {}).get("selected_tab") == tab, 5, 0.1)
            renderers_by_role()  # the page's renderer, named while it shows
            RESULTS.setdefault("opened", []).append({"role": role, "ready": bool(ready),
                                                     "selected": (pane_of(tab) or {}).get("selected_tab") == tab})
        order = [t["id"] for t in (pane_of(tabs.get("probe")) or {}).get("tabs") or []]
        RESULTS["tabs"], RESULTS["order"] = tabs, order
        expected = [tabs[role] for role, _h, _p in ROLES]
        # A new workspace starts with its own first tab: the opened tabs follow it, in the opened order.
        setup_ok = all(tabs.values()) and order[-len(expected):] == expected and all(o["ready"] and o["selected"] for o in RESULTS.get("opened", []))
        if not setup_ok:
            safe_print("INCONCLUSIVE: order %s (opened %s); each opened: %s" % (order, expected, RESULTS.get("opened")), flush=True)
    check(setup_ok, "setup: the app answers, runs in the asked mode and opened %d tabs in order (in_tree=%s)" % (len(ROLES), in_tree))
    save()
    if not setup_ok:
        status = 2
    else:
        # The shown tab shows: every other tab is hidden; near1 and near2 are its neighbors.
        action("tab.focus", target=tabs["shown"])
        shown_ok = wait(lambda: (pane_of(tabs["shown"]) or {}).get("selected_tab") == tabs["shown"], 5, 0.1)
        hidden_at = time.time() * 1000
        RESULTS["shot_shown"] = shot("shown-tab")
        # Reported, not judged: how long a DevTools picture of the shown page takes (the engine call a leave picture
        # makes), so a run tells a picture that never comes even for a shown page from one that a hide strands.
        asked = time.monotonic()
        pictured = rpc("debug.cef.devtools", {"method": "Page.captureScreenshot",
                                              "params": {"format": "jpeg", "quality": 70, "optimizeForSpeed": True}}, timeout=15)
        RESULTS["shown_picture"] = {"ms": round((time.monotonic() - asked) * 1000), "answered": "result" in pictured,
                                    "error": pictured.get("error")}
        safe_print("picture of the shown page: %s" % RESULTS["shown_picture"], flush=True)
        started = time.monotonic()
        need = {tabs["probe"], tabs["video"]}
        froze = {}

        def froze_now():
            agent_tick(tabs["agent"])
            now = frozen()
            for role, tab in tabs.items():
                if tab in now and role not in froze:
                    froze[role] = round(time.monotonic() - started, 1)
            return need <= now
        wait(froze_now, opts.freeze_wait, 1.0)
        hib = hibernation()
        RESULTS["phases"]["freeze"] = {"froze_at_s": froze, "awake_neighbors": hib.get("awake_neighbors"),
                                      "exemptions": hib.get("exemptions"), "frozen": hib.get("frozen")}
        safe_print("froze at: %s; neighbors %s; exemptions %s" % (froze, hib.get("awake_neighbors"), hib.get("exemptions")), flush=True)
        time.sleep(2.0)  # sleep-ok: a freeze takes effect in the page a moment after the app sends it
        window = measure(tabs, "first-hide")
        RESULTS["phases"]["window"] = window
        save()
        # probe shows again: it must be visible and draw at once. What every page did in the window is what it reported.
        shown_at = time.time() * 1000
        action("tab.focus", target=tabs["probe"])
        # The switch back as the window shows it: window pictures, as fast as they come, through the first 1.2 s
        # (each names when it was asked and when it came, from the show), for the page area's content.
        RESULTS["probe_show_burst"] = show_burst("probe-show", shown_at)
        wait(lambda: (pane_of(tabs["probe"]) or {}).get("selected_tab") == tabs["probe"], 5, 0.05)
        time.sleep(max(0.0, 1.5 - (time.time() * 1000 - shown_at) / 1000))  # sleep-ok: the shown page's first second of frames, and its report of them
        RESULTS["shot_probe_shown"] = shot("probe-shown")
        records = {role: record(role) for role in tabs}
        RESULTS["records"] = records
        save()
        t0, t1 = window["t0"], window["t1"]
        report = {role: in_window(records[role], t0, t1) for role in tabs}
        RESULTS["phases"]["window"]["pages"] = report
        cpu = window["cpu_by_role"]
        for role in tabs:
            safe_print("  %-7s fps %-6s cpu %-6s events %s states %s extras %s" % (
                role, report[role]["fps"], cpu[role]["cpu_percent"], report[role]["events"], report[role]["states"],
                report[role]["extras"]), flush=True)
        safe_print("  app: %s%% CPU in all, by process kind %s" % (window["app_cpu_total"], window["app_cpu_by_kind"]), flush=True)
        safe_print("  renderers: %d busy (1%% CPU or more), %s%% CPU in all: %s" % (
            window["renderers_busy"], window["renderer_cpu_total"],
            ", ".join("%s%s %s%%" % (r["pid"], "/" + r["role"] if r["role"] else "", r["cpu_percent"]) for r in window["renderers"][:12])), flush=True)
        probe = records["probe"]
        log = probe.get("log") or []
        visible = next((e for e in log if e[1] == "change" and e[2] == "visible" and e[0] >= shown_at - 50), None)
        frames_after = (probe.get("frames") or 0) - (visible[3] if visible else 0)
        hidden_freezes = freezes_since(probe, hidden_at)
        drew = next((e for e in log if e[1] == "frame" and visible is not None and e[0] >= visible[0]), None)
        RESULTS["phases"]["probe_show"] = {"visible_after_ms": round(visible[0] - shown_at) if visible else None, "frames_after_show": frames_after,
                                           "first_frame_after_ms": round(drew[0] - shown_at) if drew else None,
                                           "shots": [(b["asked_ms"], b["came_ms"]) for b in RESULTS.get("probe_show_burst") or []]}
        safe_print("probe show: visible after %s ms, first frame after %s ms, window pictures at %s ms" % (
            RESULTS["phases"]["probe_show"]["visible_after_ms"], RESULTS["phases"]["probe_show"]["first_frame_after_ms"],
            [b["came_ms"] for b in RESULTS.get("probe_show_burst") or []]), flush=True)
        # The checks.
        check(shown_ok and report["shown"]["fps"] is not None and report["shown"]["fps"] >= 30,
              "shown tab: draws while the others are hidden (%s frames/s)" % report["shown"]["fps"])
        check("probe" in froze and hidden_freezes and (report["probe"]["fps"] or 0) <= 1.0 and cpu["probe"]["cpu_percent"] <= 3.0,
              "probe: frozen as a hidden background tab (app froze it at %ss; page freeze events %d; %s frames/s and %s%% CPU "
              "of its renderer %s in the %.0f s window)" % (froze.get("probe"), len(hidden_freezes), report["probe"]["fps"],
                                                            cpu["probe"]["cpu_percent"], cpu["probe"]["clients"], window["seconds"]))
        # A hidden document draws no animation frames, frozen or not (Chromium throttles a hidden page's frames to none);
        # an exempt or neighbor tab keeps its timers, media and network, not frames. Only the shown tab and the agent's
        # (it borrows a render window for each call) draw.
        drawing = {role: report[role]["fps"] for role in ("probe", "video", "audio", "near1", "near2", "stream")
                   if (report[role]["fps"] or 0) > 1.0}
        check(not drawing, "hidden tabs draw no frames (over 1 frame/s: %s)" % (drawing or "none"))
        video = records["video"]
        paused = [s[3].get("paused") for s in (video.get("samples") or []) if isinstance(s[3], dict) and hidden_at + 1000 < s[0] < t1]
        # Its last hide before the window (the tab hid when the next tab opened) and the pause Chromium made after it.
        vlog = video.get("log") or []
        vhid = max((e[0] for e in vlog if e[1] == "change" and e[2] == "hidden" and e[0] <= hidden_at + 500), default=None)
        vpause = [e for e in vlog if e[1] == "vpause" and vhid is not None and e[0] >= vhid]
        check("video" in froze and freezes_since(video, hidden_at) and (report["video"]["fps"] or 0) <= 1.0
              and cpu["video"]["cpu_percent"] <= 3.0 and bool(vpause) and all(paused),
              "video: its muted file video paused at the hide and the page froze (froze at %ss; pause events %d; samples "
              "paused %s; %s frames/s, %s%% CPU)" % (froze.get("video"), len(vpause), sorted(set(paused)),
                                                   report["video"]["fps"], cpu["video"]["cpu_percent"]))
        stream = records["stream"]
        st = [s[3] for s in (stream.get("samples") or []) if isinstance(s[3], dict) and t0 <= s[0] <= t1]
        check("stream" not in froze and not freezes_since(stream, hidden_at) and len(st) >= 2 and st[-1]["t"] > st[0]["t"]
              and not st[-1]["paused"],
              "stream: the policy keeps a page whose video plays awake, and its video plays on (video time %s -> %s)" % (
                  st[0]["t"] if st else None, st[-1]["t"] if st else None))
        audio = records["audio"]
        at = [s[3] for s in (audio.get("samples") or []) if isinstance(s[3], dict) and t0 <= s[0] <= t1]
        if at and at[-1].get("state") == "running":
            check("audio" not in froze and not freezes_since(audio, hidden_at) and at[-1]["t"] > at[0]["t"],
                  "audio: the policy keeps a running Web Audio page awake (context %s, time %s -> %s)" % (
                      at[-1].get("state"), at[0].get("t"), at[-1].get("t")))
        else:
            safe_print("note audio: its context did not run (%s; start %s): not judged" % (at[-1] if at else None, (RESULTS.get("primed") or {}).get("audio")), flush=True)
        radius = (RESULTS.get("hibernation_at_start") or {}).get("neighbor_radius")
        for role in ("near1", "near2"):
            if not radius:
                safe_print("note %s: no neighbor wake on this host now (radius %s, pressure %s): not judged" % (
                    role, radius, (RESULTS.get("hibernation_at_start") or {}).get("pressure")), flush=True)
                continue
            # Not frozen, by the app or in the page. Its timers may still wake only every half minute or so: Chromium
            # throttles a loaded page hidden for a while (intensive wake-up throttling), frozen or not.
            check(role not in froze and not freezes_since(records[role], hidden_at),
                  "%s: the neighbor wake keeps it awake (no freeze; %d samples, states %s, %s frames/s)" % (
                      role, report[role]["samples"], report[role]["states"], report[role]["fps"]))
        calls = [c for c in AGENT["calls"] if c["t"] >= hidden_at]
        RESULTS["agent_calls"] = calls
        moved = sorted({c["selected"] for c in calls if c.get("selected") != tabs["shown"]}, key=str)
        check(not moved, "the pane kept the shown tab selected through the hidden period (other selections seen: %s)" % moved)
        answered = [c for c in calls if isinstance(c["answer"], dict) and c["answer"].get("vs")]
        check("agent" not in froze and not freezes_since(records["agent"], hidden_at) and calls and len(answered) == len(calls)
              and max(c["ms"] for c in calls) < 3000,
              "agent: an agent-driven hidden tab answers every call and never freezes (%d of %d answered, slowest %s ms)" % (
                  len(answered), len(calls), max((c["ms"] for c in calls), default=None)))
        check(visible is not None and visible[0] - shown_at < 500 and frames_after >= 20,
              "probe: shown again it is visible %s ms after the show and draws (%d frames in the first second)" % (
                  round(visible[0] - shown_at) if visible else None, frames_after))
        save()

        if not opts.no_rehide:
            # probe hides a second time by a plain switch: the app takes a leave picture only when it has no current one.
            action("tab.focus", target=tabs["probe"])
            wait(lambda: (pane_of(tabs["probe"]) or {}).get("selected_tab") == tabs["probe"], 5, 0.05)
            time.sleep(1.0)  # sleep-ok: probe shows for a second, as a person's glance at the tab
            action("tab.focus", target=tabs["shown"])
            wait(lambda: (pane_of(tabs["shown"]) or {}).get("selected_tab") == tabs["shown"], 5, 0.1)
            rehidden_at = time.time() * 1000
            started = time.monotonic()
            again = wait(lambda: tabs["probe"] in frozen(), opts.freeze_wait, 1.0)
            froze_again = round(time.monotonic() - started, 1) if again else None
            time.sleep(2.0)  # sleep-ok: a freeze takes effect in the page a moment after the app sends it
            roles = {"probe": renderers_by_role().get("probe") or {}}
            before = cpu_seconds(roles["probe"].values())
            w0, m0 = time.time() * 1000, time.monotonic()
            time.sleep(opts.window)  # sleep-ok: the second measurement window: nothing calls any page
            after = cpu_seconds(roles["probe"].values())
            w1, seconds = time.time() * 1000, time.monotonic() - m0
            cpu2 = cpu_over(roles, before, after, seconds)["probe"]["cpu_percent"]
            shown2_at = time.time() * 1000
            action("tab.focus", target=tabs["probe"])
            RESULTS["probe_show2_burst"] = show_burst("probe-show2", shown2_at)
            wait(lambda: (pane_of(tabs["probe"]) or {}).get("selected_tab") == tabs["probe"], 5, 0.05)
            time.sleep(max(0.0, 1.5 - (time.time() * 1000 - shown2_at) / 1000))  # sleep-ok: the shown page's first second of frames, and its report of them
            again_record = record("probe")
            RESULTS["phases"]["probe_show2"] = dict(show_timing(again_record, shown2_at),
                                                    shots=[(b["asked_ms"], b["came_ms"]) for b in RESULTS["probe_show2_burst"]])
            safe_print("probe show 2: %s" % RESULTS["phases"]["probe_show2"], flush=True)
            r2 = in_window(again_record, w0, w1)
            RESULTS["phases"]["rehide"] = {"froze_at_s": froze_again, "window": r2, "cpu_percent": cpu2, "seconds": round(seconds, 1)}
            RESULTS["shot_probe_rehidden_shown"] = shot("probe-rehidden-shown")
            safe_print("rehide: froze at %ss, %s frames/s, %s%% CPU, events %s" % (froze_again, r2["fps"], cpu2, r2["events"]), flush=True)
            check(froze_again is not None and freezes_since(again_record, rehidden_at) and (r2["fps"] or 0) <= 1.0,
                  "probe, hidden a second time: frozen (at %ss; %s frames/s, %s%% CPU)" % (
                      froze_again, r2["fps"], cpu2))
        # The looping video: when it paused after its last hide (in its own clock, against its hide), and when it plays
        # again after it shows; then the shown tab shows again.
        video_shown_at = time.time() * 1000
        action("tab.focus", target=tabs["video"])
        RESULTS["video_show_burst"] = show_burst("video-show", video_shown_at, limit_ms=600, most=4)
        wait(lambda: (pane_of(tabs["video"]) or {}).get("selected_tab") == tabs["video"], 5, 0.05)
        time.sleep(max(0.0, 1.5 - (time.time() * 1000 - video_shown_at) / 1000))  # sleep-ok: the shown video's first second, and its report of it
        vrec = record("video")
        vlog_all = vrec.get("log") or []
        hides = [e[0] for e in vlog_all if e[1] == "change" and e[2] == "hidden" and e[0] < video_shown_at]
        last_hide = max(hides) if hides else None
        paused_at = next((e[0] for e in vlog_all if e[1] == "vpause" and last_hide is not None and e[0] >= last_hide - 5), None)
        first_hide = min(hides) if hides else None
        first_pause = next((e[0] for e in vlog_all if e[1] == "vpause" and first_hide is not None and e[0] >= first_hide - 5), None)
        played_at = next((e[0] for e in vlog_all if e[1] == "vplay" and e[0] >= video_shown_at - 50), None)
        vt = [s_[3].get("t") for s_ in (vrec.get("samples") or []) if isinstance(s_[3], dict) and s_[0] >= video_shown_at]
        RESULTS["phases"]["video_show"] = dict(show_timing(vrec, video_shown_at),
                                               paused_after_hide_ms=round(first_pause - first_hide) if first_pause and first_hide else None,
                                               played_after_show_ms=round(played_at - video_shown_at) if played_at else None,
                                               video_time=(vt[0], vt[-1]) if vt else None)
        safe_print("video: paused %s ms after its hide; shown again: %s" % (
            RESULTS["phases"]["video_show"]["paused_after_hide_ms"], RESULTS["phases"]["video_show"]), flush=True)
        check(played_at is not None and played_at - video_shown_at < 500 and len(vt) >= 2 and vt[-1] > vt[0],
              "video: shown again it plays (%s ms after the show; video time %s)" % (
                  RESULTS["phases"]["video_show"]["played_after_show_ms"], RESULTS["phases"]["video_show"]["video_time"]))
        action("tab.focus", target=tabs["shown"])
        wait(lambda: (pane_of(tabs["shown"]) or {}).get("selected_tab") == tabs["shown"], 5, 0.1)
        # Last, as it moves the pointer over the strip (in the app, no real input) and a hover may wake a tab: what the
        # hover card shows for each hidden tab, and the leave pictures the app holds.
        strip = [t.get("id") for t in ((pane_of(tabs["shown"]) or {}).get("tabs") or [])]
        sweep = [strip.index(tabs[r]) for r in ("shown", "probe", "video", "audio", "near1", "near2", "stream") if tabs[r] in strip]
        hover = rpc("debug.hover_sweep", {"tabs": sweep, "rest_ms": 400}, timeout=60)
        names = {strip.index(tabs[r]): r for r in tabs if tabs[r] in strip}
        cards = {names.get(int(x.get("tab", -1)), str(x.get("tab"))): {"card": x.get("card_thumbnail"), "leave": x.get("page_thumbnail")}
                 for x in hover.get("retargets") or []}
        RESULTS["hover_cards"] = {"cards": cards, "page_thumbnails": hover.get("page_thumbnails"), "error": hover.get("error")}
        safe_print("hover cards: page thumbnails held %s; per tab (card picture, leave picture): %s" % (
            (hover.get("page_thumbnails") or {}).get("count"),
            ", ".join("%s %s/%s" % (r, (c["card"] or {}).get("present"), (c["leave"] or {}).get("present")) for r, c in cards.items())), flush=True)
        RESULTS["journal"] = [e for e in (rpc("debug.journal", {"last": 1500}).get("entries") or [])
                              if any(t and t in json.dumps(e) for t in tabs.values())]
        for e in RESULTS["journal"]:
            c = (e.get("kind") or {}).get("content") or {}
            ev = c.get("event", "")
            if c.get("tab") in (tabs["probe"], tabs["video"]) and any(w in ev for w in ("preview", "picture", "frozen", "freeze", "thawed", "conceal")):
                safe_print("  journal %s %s" % ("probe" if c.get("tab") == tabs["probe"] else "video", ev[:160]), flush=True)
        if any(not c["ok"] for c in RESULTS["checks"]):
            status = 1
finally:
    try:
        if bench is not None:
            bench.stop()
    finally:
        for s in servers:
            s.shutdown()
        RESULTS["status"] = status
        save()
print("PASS" if status == 0 else ("FAILED" if status == 1 else "INCONCLUSIVE"), flush=True)
sys.exit(status)
