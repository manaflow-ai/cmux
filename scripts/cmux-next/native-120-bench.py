#!/usr/bin/env python3
"""Native 120 Hz bench: scroll, live resize and divider drag in a DEV app, per phase (Leo, 2026-12-15: "i also just
really want us at 120hz!!!").

  native-120-bench.py --tag TAG --app "/path/cmux DEV TAG.app" --out DIR [--json DIR/report.json]
                      [--phases scroll-sidebar,...] [--rounds 2] [--no-sample] [--workspaces 40] [--tabs 40]
                      [--prompts 24] [--px-per-s 3000] [--seconds 2.0]

Launches the tagged app (activated: the palette and menus need a key window; automation socket, its own config with vertical tabs on, a fake ACP
harness) and builds a window with many rows: --workspaces sidebar workspaces, --tabs tabs in the first pane (the
vertical tab list), and one agent chat beside it filled with --prompts markdown prompts. Then, each phase:

  scroll-sidebar   trackpad scroll (in-process continuous wheel events, `perf.drive.scroll`) over SidebarListView,
                   down then up, --seconds each way at --px-per-s
  scroll-tabs      the same over VerticalTabListView
  scroll-chat      the same over the agent chat pane (its Chromium page)
  scroll-palette   the command palette open (`palette.open`), the same over PaletteListView
  scroll-popup     the profile menu open (`sidebar.profileMenu`), the same over GlassMenuListView
  window-resize    the window's bottom-right corner dragged out by 300 x 150 pt and back, one `debug.mouse` event
                   per 120 Hz frame (AppKit's own live resize: `inLiveResize` holds)
  divider-drag     the first pane divider dragged 150 pt sideways and back, the same cadence

and reports, per phase and round:
  - tracking-area churn per view class (`debug.layout_counters` `tracking_areas`, TrackingAreaCounts, DEV and bench
    builds only): updateTrackingAreas calls, addTrackingArea and removeTrackingArea calls;
  - display frames (`debug.frames`: the app's display-link intervals): count, p50/p95/max, frames over 8.33 ms
    (a missed 120 Hz vsync), dropped 120 Hz frames (sum of round(interval / refresh) - 1 on a 120 Hz display);
    main-thread busy ms per frame; NSView.layout() calls;
  - main-thread hot frames: one extra run of the phase under `sample` (1 ms), its main thread's top self and
    inclusive symbols (resize-sample-diff.py's parser). Frames of the sampled run are not counted.

The fleet entry (a 120 Hz virtual display; scripts/bench/benches/native_120.py runs it):
  cmux-ci run --class exclusive --measurement --label measure --display --script scripts/measure/split-spring.sh \
    --ref SHA --arg=--suite=native-120 --arg=--vdisplay=120 --artifact artifacts/split-spring/report.json
A phase that could not set up (no such view, an action refused) records its error and the run goes on; it is never
a fast number. Kills only the app it started.
"""
import argparse, glob, importlib.util, json, os, plistlib, signal, socket, subprocess, sys, time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from bench_launch import socket_candidates, wait_for_socket  # noqa: E402
from state_wait import wait_stable, wait_until  # noqa: E402

NEXT_DIR = "cmux-next" if sys.platform == "darwin" else "cmux"
PHASES = ["scroll-sidebar", "scroll-tabs", "scroll-chat", "scroll-palette", "scroll-popup", "window-resize", "window-resize-toast", "divider-drag"]
FRAME_120 = 1000 / 120

parser = argparse.ArgumentParser()
parser.add_argument("--tag")
parser.add_argument("--app", required=True)
parser.add_argument("--out", required=True)
parser.add_argument("--json")
parser.add_argument("--phases", default=",".join(PHASES))
parser.add_argument("--rounds", type=int, default=2)
parser.add_argument("--no-sample", action="store_true")
parser.add_argument("--workspaces", type=int, default=40)
parser.add_argument("--tabs", type=int, default=40)
parser.add_argument("--prompts", type=int, default=24)
parser.add_argument("--px-per-s", type=float, default=3000)
parser.add_argument("--seconds", type=float, default=2.0)
parser.add_argument("--steps", type=int, default=120, help="drag events per resize or divider drag (one per 120 Hz frame)")
parser.add_argument("--start", default="20,30,1400,900", help="window x,y,w,h in points")
parser.add_argument("--fake-agent", default=os.path.join(HERE, "../../cmux-tui/crates/acpmux/tests/fake_agent.py"))
opts, _unknown = parser.parse_known_args()
opts.out = os.path.abspath(opts.out)
os.makedirs(opts.out, exist_ok=True)
APP = os.path.realpath(opts.app.rstrip("/"))
with open(os.path.join(APP, "Contents/Info.plist"), "rb") as f:
    PLIST = plistlib.load(f)
TAG = opts.tag or os.path.basename(APP)[len("cmux DEV "):-len(".app")]
BINARY = os.path.join(APP, "Contents/MacOS", PLIST["CFBundleExecutable"])
SOCKETS = socket_candidates(TAG, APP)  # the app's control socket names (ControlSocketPath), most likely first
SOCKET = None
START = [int(v) for v in opts.start.split(",")]
WANTED = [p for p in opts.phases.split(",") if p]
JSON_PATH = opts.json or os.path.join(opts.out, "report.json")

_spec = importlib.util.spec_from_file_location("resize_sample_diff", os.path.join(HERE, "resize-sample-diff.py"))
sample_diff = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(sample_diff)


def rpc(method, params=None, timeout=30):
    try:
        conn = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        conn.settimeout(timeout)
        conn.connect(SOCKET)
        conn.sendall((json.dumps({"id": 1, "method": method, "params": params or {}}) + "\n").encode())
        buf = b""
        while not buf.endswith(b"\n"):
            chunk = conn.recv(1 << 22)
            if not chunk:
                break
            buf += chunk
        conn.close()
        reply = json.loads(buf)
        return reply.get("result") if reply.get("ok") else {"error": reply.get("error")}
    except (OSError, ValueError) as error:
        return {"error": str(error)}


def error_of(reply):
    return str(reply.get("error")) if isinstance(reply, dict) and reply.get("error") else None


def action(name, args=None, **extra):
    return rpc("action.run", {"action": name, "args": args or {}, "focus": True, "origin": "script", **extra}, timeout=60)


def wait(predicate, seconds, step=0.25):
    deadline = time.time() + seconds
    while time.time() < deadline:
        try:
            value = predicate()
        except Exception:  # the app may not answer yet
            value = None
        if value:
            return value
        time.sleep(step)  # test harness polling a live app
    return None


def pct(values, p):
    ordered = sorted(values)
    return round(ordered[min(len(ordered) - 1, int(round((len(ordered) - 1) * p)))], 2) if ordered else None


def focused_pane():
    windows = (rpc("debug.focus") or {}).get("windows") or [{}]
    return windows[0].get("layout_focused_pane")


def settle():
    wait_stable(lambda: json.dumps(rpc("debug.layers"), sort_keys=True), "the window's layers", timeout=15, interval=0.3,
                raise_on_timeout=False)


PROMPT = ("Line @N@: the quick brown fox jumps over the lazy dog.\n\n- an item with `inline code` and **bold**\n"
          "- another with a [link](https://example.com)\n\n```swift\nfunc f(_ w: Double) -> Double { w * 0.5 + @N@ }\n```\n\n"
          "A paragraph long enough to wrap at several widths, so the transcript has real text to lay out. " * 2)


def chat_pane(term):
    """One agent chat (the transcript page) beside `term` on the fake harness, filled with prompts."""
    def opened():
        st = rpc("debug.agent_pane", {"action": "chat_state"}, timeout=40)
        return st.get("pane") if isinstance(st, dict) and "error" not in st else None
    pane = None
    for _ in range(3):
        action("palette.newAgentChat", target=f"pane:{term}")
        pane = wait(opened, 45, 1)
        if pane:
            break
    if not pane:
        return {"error": "no agent chat pane opened"}
    wait(lambda: "error" not in (rpc("debug.agent_pane", {"action": "chat_state", "pane": pane}, timeout=40) or {"error": 1}), 90, 1)
    chat = wait(lambda: (lambda r: isinstance(r, dict) and "error" not in r and r)(
        rpc("debug.agent_pane", {"action": "new_chat", "pane": pane, "harness": "fake"}, timeout=60)), 90, 2)
    sent = 0
    if chat:
        rpc("debug.mouse", {"pane": pane, "action": "click"})
        for n in range(opts.prompts):
            reply = rpc("debug.agent_pane", {"action": "send_prompt", "pane": pane, "text": PROMPT.replace("@N@", str(n))}, timeout=60)
            sent += 0 if error_of(reply) else 1
            time.sleep(0.8)  # the fake agent echoes each prompt back (harness wait)

    def settled():
        st = rpc("debug.agent_pane", {"action": "chat_state", "pane": pane}, timeout=40)
        return isinstance(st, dict) and not st.get("isWorking") and not any(p.get("pending") for p in st.get("prompts") or [])
    wait(settled, 90, 2)
    return {"pane": pane, "chat": bool(chat), "prompts_sent": sent}


def frames_summary(frames):
    intervals = frames.get("intervals_ms") or []
    busy = frames.get("main_ms") or []
    refresh = frames.get("refresh_ms") or 0
    views = frames.get("view_layouts_per_frame") or []
    on120 = bool(refresh) and refresh <= FRAME_120 * 1.05
    return {
        "frames": len(intervals), "refresh_ms": refresh,
        "p50_ms": pct(intervals, 0.5), "p95_ms": pct(intervals, 0.95), "max_ms": round(max(intervals), 2) if intervals else None,
        "over_8_33ms": sum(1 for i in intervals if i > FRAME_120 * 1.2),
        "dropped_120": sum(max(0, round(i / refresh) - 1) for i in intervals) if on120 else None,
        "main_p50_ms": pct(busy, 0.5), "main_p95_ms": pct(busy, 0.95), "main_total_ms": round(sum(busy), 1),
        "main_over_8_33ms": sum(1 for b in busy if b > FRAME_120),
        "view_layouts": sum(views),
        "intervals_ms": intervals, "main_ms": busy,
    }


def tracking(reply):
    t = (reply or {}).get("tracking_areas") if isinstance(reply, dict) else None
    return t if isinstance(t, dict) else {"error": "no tracking_areas in debug.layout_counters (not a DEV or bench build?)"}


def scroll_drive(target):
    """Down then up over `target` ({"view_class": ...} or {"x", "y"}); returns the driver's replies."""
    replies = []
    for direction in (-1, 1):
        start = rpc("perf.drive.scroll", {"action": "start", "px_per_s": direction * opts.px_per_s, "seconds": opts.seconds, **target})
        if error_of(start):
            replies.append(start)
            return replies
        wait(lambda: not (rpc("perf.drive.scroll", {}) or {}).get("running"), opts.seconds + 5, 0.1)
        replies.append(rpc("perf.drive.scroll", {}))
    return replies


def drag(kind):
    """Out and back: the window corner (window-resize) or the first divider (divider-drag), one event per 120 Hz frame."""
    layer = ((rpc("debug.layers") or {}).get("windows") or [{}])[0]
    frame = layer.get("frame") or [0, 0, START[2], START[3]]
    if kind.startswith("window-resize"):
        x0, y0, dx, dy = frame[2] - 1, frame[3] - 1, 300, 150
    else:
        hover = rpc("debug.mouse", {"divider": "first", "action": "hover"}) or {}
        if hover.get("x") is None:
            return [{"error": f"no pane divider: {hover}"}]
        x0, y0, dx, dy = hover["x"], hover["y"], 150, 0
    replies = []
    for sign in (1, -1):
        rpc("debug.mouse", {"action": "down", "x": x0, "y": y0})
        started = time.monotonic()
        for step in range(1, opts.steps + 1):
            t = step / opts.steps
            x, y = x0 + sign * dx * t, y0 + sign * dy * t
            rpc("debug.mouse", {"action": "drag", "x": x, "y": y, "to_x": x, "to_y": y, "steps": 1, "press": False, "release": False})
            next_at = started + step / 120
            if next_at > time.monotonic():
                time.sleep(max(0.0, next_at - time.monotonic()))  # paced at 120 Hz (the measured gesture's cadence)
        x0, y0 = x0 + sign * dx, y0 + sign * dy
        rpc("debug.mouse", {"action": "up", "x": x0, "y": y0})
        replies.append({"wall_s": round(time.monotonic() - started, 2)})
        time.sleep(0.3)  # sleep-ok: the window settles between the two drags (frames keep recording)
    return replies


def prepare(phase):
    """Opens what a phase scrolls; returns (target, error, close)."""
    if phase == "scroll-sidebar":
        return {"view_class": "SidebarListView"}, None, None
    if phase == "scroll-tabs":
        return {"view_class": "VerticalTabListView"}, None, None
    if phase == "scroll-chat":
        pane = (CONTEXT.get("chat") or {}).get("pane")
        if not pane:
            return None, "no agent chat", None
        at = rpc("debug.mouse", {"pane": pane, "action": "move", "hover": False}) or {}
        if at.get("x") is None:
            return None, f"no point for the chat pane: {at}", None
        return {"x": at["x"], "y": at["y"]}, None, None
    if phase == "scroll-palette":
        reply = action("palette.open")
        ok = wait(lambda: _has_view("PaletteListView"), 10, 0.2)
        return ({"view_class": "PaletteListView"}, None if ok else f"palette did not open: {str(reply)[:200]}",
                lambda: rpc("debug.key", {"key": "escape"}))
    if phase == "scroll-popup":
        reply = action("sidebar.profileMenu")
        ok = wait(lambda: _has_view("GlassMenuListView"), 10, 0.2)
        return ({"view_class": "GlassMenuListView"}, None if ok else f"profile menu did not open: {str(reply)[:200]}",
                lambda: rpc("debug.key", {"key": "escape"}))
    return None, None, None


def _has_view(name):
    """A zero-length scroll aimed at the class answers whether one is shown (the driver's own lookup)."""
    reply = rpc("perf.drive.scroll", {"action": "start", "px_per_s": 0, "seconds": 0.01, "view_class": name}) or {}
    return "error" not in reply and reply.get("aimed_at")


def run_phase(phase, sampled=False):
    target, error, close = (None, None, None)
    if phase.startswith("scroll-"):
        target, error, close = prepare(phase)
        if error:
            if close:
                close()
            return {"phase": phase, "error": error}
        settle()
    if phase == "window-resize-toast":  # the same resize with a toast shown: its stack follows the window every frame
        rpc("debug.toast", {"show": {"id": "native-120", "message": "Measuring a resize with a toast shown", "seconds": 120}})
        close = lambda: rpc("debug.toast", {"close": "native-120"})
        settle()
    rpc("debug.hangs", {"clear": True})
    rpc("debug.layout_counters", {"tracking_areas": "start", "reset": True})
    sampler = None
    if sampled:
        seconds = max(3, int(2 * opts.seconds + 3) if phase.startswith("scroll-") else int(2 * opts.steps / 120 + 3))
        path = os.path.join(opts.out, f"sample-{phase}.txt")
        sampler = subprocess.Popen(["/usr/bin/sample", str(APP_PROC.pid), str(seconds), "1", "-file", path],
                                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        time.sleep(0.8)  # sleep-ok: sample attaches before the gesture starts
    else:
        rpc("debug.frames", {"action": "start"})
    time.sleep(0.1)  # sleep-ok: a few frames at rest before the gesture
    drive = scroll_drive(target) if target else drag(phase)
    time.sleep(0.3)  # sleep-ok: the tail of the gesture is part of the measured window
    counters = rpc("debug.layout_counters", {"tracking_areas": "stop"})
    row = {"phase": phase, "drive": drive, "tracking_areas": tracking(counters), "error": next(filter(None, map(error_of, drive)), None)}
    if sampled:
        sampler.wait(120)
        row["sample"] = hot_frames(os.path.join(opts.out, f"sample-{phase}.txt"))
    else:
        frames = rpc("debug.frames", {"action": "stop", "raw": True}) or {}
        row["frames"] = frames_summary(frames) if not error_of(frames) else {"error": error_of(frames)}
        hangs = rpc("debug.hangs") or {}
        row["hangs"] = {k: hangs.get(k) for k in ("count", "frames_over_8_3ms", "max_gap_ms")} if isinstance(hangs, dict) else None
    if close:
        close()
        settle()
    return row


def hot_frames(path, n=20):
    if not os.path.exists(path):
        return {"error": f"no sample file {path}"}
    self_, incl, total, busy = sample_diff.stats(sample_diff.main_thread(path))
    idle = set(sample_diff.IDLE)
    return {"main_samples": total, "main_busy_samples": busy,
            "self": [[s, c] for s, c in sample_diff.top(self_, n * 2) if s.split(" ")[0] not in idle][:n],
            "inclusive": [[s, c] for s, c in sample_diff.top(incl, n * 3)][:n * 3]}


def summary_lines(report):
    lines = ["| phase | frames | p95 ms | over 8.33 ms | dropped@120 | main p95 ms | updateTrackingAreas | add | remove | top class (upd/add/rm) |",
             "|---|---|---|---|---|---|---|---|---|---|"]
    for row in report["runs"]:
        if row.get("sampled"):
            continue
        fr, ta = row.get("frames") or {}, row.get("tracking_areas") or {}
        top = (ta.get("classes") or [{}])[0]
        lines.append(f"| {row['phase']} #{row['round']} | {fr.get('frames')} | {fr.get('p95_ms')} | {fr.get('over_8_33ms')} | "
                     f"{fr.get('dropped_120')} | {fr.get('main_p95_ms')} | {ta.get('updates')} | {ta.get('adds')} | {ta.get('removes')} | "
                     f"{top.get('class', '')} ({top.get('updates')}/{top.get('adds')}/{top.get('removes')}) |"
                     + (f" ERROR {row['error']}" if row.get("error") else ""))
    return lines


def save(report):
    with open(JSON_PATH, "w") as f:
        json.dump(report, f, indent=1)


for tag_state in (os.path.expanduser(f"~/Library/Application Support/cmux-next/tags/{TAG}"),
                  os.path.expanduser(f"~/Library/Application Support/cmux/tags/{TAG}")):
    if os.path.isdir(tag_state) and not os.path.islink(tag_state):
        import aside_state  # noqa: E402
        aside_state.move_aside(tag_state)
config = os.path.join(opts.out, "cmux.json")
with open(config, "w") as f:
    json.dump({"tabs": {"verticalTabs": True}}, f)
xdg = os.path.join(opts.out, "xdg")
os.makedirs(os.path.join(xdg, NEXT_DIR, "harnesses"), exist_ok=True)
profile = os.path.join(xdg, NEXT_DIR, "harnesses", "fake.toml")
with open(profile, "w") as f:
    f.write(f'id = "fake"\nname = "Fake"\ncommand = "/usr/bin/python3"\nargs = [{json.dumps(os.path.abspath(opts.fake_agent))}]\n')
os.chmod(profile, 0o600)
env = {"HOME": os.environ["HOME"], "USER": os.environ.get("USER", ""), "TMPDIR": os.environ.get("TMPDIR", "/tmp"),
       "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "CMUX_NEXT_SOCKET_MODE": "automation",
       "CMUX_NEXT_CONFIG_FILE": config, "CMUX_NEXT_TEST_WINDOW_FRAME": ",".join(map(str, START)),
       "XDG_CONFIG_HOME": xdg}  # acpmux keeps the tag's own home and socket (an overridden one refused to start: EACCES)
log = open(os.path.join(opts.out, "app.log"), "a")
APP_PROC = subprocess.Popen([BINARY], env=env, stdout=log, stderr=log, stdin=subprocess.DEVNULL)
REPORT = {"suite": "native-120", "tag": TAG, "app": APP, "pid": APP_PROC.pid, "commit": PLIST.get("CMUXCommit") or PLIST.get("CmuxCommit"),
          "loadavg_start": os.getloadavg(), "opts": {k: v for k, v in vars(opts).items() if k not in ("app",)}, "runs": [], "failures": []}
CONTEXT = {}
status = 0
try:
    SOCKET = wait_for_socket(SOCKETS, timeout=180)
    if not SOCKET or not wait(lambda: "error" not in (rpc("debug.focus") or {"error": 1}), 120):
        sys.exit(f"native-120: the app did not come up (control socket {SOCKET or 'not found'}; looked in {SOCKETS[:3]})")
    wait_until(focused_pane, "a focused pane in the app's first window", timeout=30)
    REPORT["screens"] = rpc("debug.screens")
    REPORT["probes"] = rpc("perf.probes.enable", {"on": True, "ttl_s": 3600})
    term = focused_pane()
    for _ in range(max(0, opts.tabs - 1)):
        action("newTab")
    for _ in range(max(0, opts.workspaces - 1)):
        action("workspace.newAtBottom", focus=False)
    action("workspace.selectFirst")
    wait_until(focused_pane, "a focused pane after the setup", timeout=30)
    term = focused_pane()
    if "scroll-chat" in WANTED or "divider-drag" in WANTED:
        CONTEXT["chat"] = chat_pane(term)
        REPORT["chat"] = CONTEXT["chat"]
    settle()
    for rnd in range(1, opts.rounds + 1):
        for phase in WANTED:
            row = run_phase(phase)
            row["round"] = rnd
            REPORT["runs"].append(row)
            fr, ta = row.get("frames") or {}, row.get("tracking_areas") or {}
            print(f"native-120 {phase:15s} #{rnd} frames {fr.get('frames')} p95 {fr.get('p95_ms')} over8.33 {fr.get('over_8_33ms')} "
                  f"dropped {fr.get('dropped_120')} | tracking upd {ta.get('updates')} add {ta.get('adds')} rm {ta.get('removes')}"
                  + (f" ERROR {row['error']}" if row.get("error") else ""), flush=True)
            save(REPORT)
    if not opts.no_sample:
        for phase in WANTED:
            row = run_phase(phase, sampled=True)
            row.update(round=0, sampled=True)
            REPORT["runs"].append(row)
            save(REPORT)
    REPORT["failures"] = sorted({f"{r['phase']}: {r['error']}" for r in REPORT["runs"] if r.get("error")})
    REPORT["markdown"] = "\n".join(summary_lines(REPORT))
    print("\n" + REPORT["markdown"], flush=True)
except SystemExit as stop:
    REPORT["failures"].append(str(stop))
    status = 1
finally:
    REPORT["loadavg_end"] = os.getloadavg()
    APP_PROC.send_signal(signal.SIGTERM)
    try:
        APP_PROC.wait(15)
    except subprocess.TimeoutExpired:
        APP_PROC.kill()
    save(REPORT)
    left = subprocess.run(["/usr/bin/pgrep", "-f", APP], capture_output=True, text=True).stdout.split()
    for pid in left:
        if int(pid) not in (os.getpid(), os.getppid()):
            try:
                os.kill(int(pid), signal.SIGKILL)
            except OSError:
                pass
sys.exit(status)
