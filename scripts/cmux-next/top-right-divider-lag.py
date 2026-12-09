#!/usr/bin/env python3
"""The top right buttons while the split divider is dragged (Leo 2026-12-08: "swift on the top right buttons in new
tab/agent chat ... this is mostly in relation to me wanting to get them to resize and move faster and be more responsive
when i move the dividers").

  top-right-divider-lag.py --app APP --tag TAG --arm NAME --out DIR --analyzer BIN [--steps 70] [--step-pt 6]

Launches the tagged app (no activation, automation socket, scratch config) at 1280x760, splits a terminal right, and
opens a New Tab page (an agent pane, `palette.newAgentChat`) in the left pane, so the left pane's top right buttons sit
against the divider. The right terminal is painted magenta (its own Ghostty config) so each recorded frame shows where
the divider is.

Pass A, timing: `debug.frames`, `debug.hangs` and `debug.main_cpu` around one drag of the divider, one `debug.mouse`
event per 60 Hz frame, `--steps` steps of `--step-pt` to the left, twice as many back and the rest home (the left pane
from 640 pt down to about 220 pt, through every fold of its buttons, and back). Nothing else is read during it.

Pass B, lag: the same drag while `debug.window_record` writes every display frame. The analyzer reads, per frame, the
divider (first magenta column) and the left pane's trailing button ink (the rightmost ink in its tab row left of the
divider). Their gap at rest is the button's place; in a frame, `lag` is how far that gap strays from it (points). A
button that moves with the divider keeps lag 0 every frame; one that follows a frame late strays by a frame's travel.
`frames_behind` is |lag| over the divider's median travel per frame while it moves.

Prints TRDL-RESULT {json} (and writes DIR/result.json, DIR/frames/ and DIR/app.log). Judges nothing: compare arms.
Stops only the app it started (its PID) and the tag's daemons (tag_teardown).
"""
import argparse, json, os, plistlib, signal, socket, statistics, subprocess, sys, tempfile, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from tag_teardown import TagTeardown  # noqa: E402
from state_wait import wait_stable  # noqa: E402
from build_names import of_app, socket_paths  # noqa: E402

p = argparse.ArgumentParser()
p.add_argument("--app", required=True)
p.add_argument("--tag", required=True)
p.add_argument("--arm", required=True)
p.add_argument("--out", required=True)
p.add_argument("--analyzer", required=True, help="the built top-right-divider-lag-frames binary")
p.add_argument("--steps", type=int, default=70)
p.add_argument("--step-pt", type=float, default=6.0)
o = p.parse_args()
os.makedirs(o.out, exist_ok=True)
APP = o.app.rstrip("/")
with open(os.path.join(APP, "Contents/Info.plist"), "rb") as f:
    BINARY = os.path.join(APP, "Contents/MacOS", plistlib.load(f)["CFBundleExecutable"])
# The app's own control socket, as the build names it (build_names.py): the moved one first, then its /tmp link.
SOCKETS = socket_paths(of_app(APP)["socket"], os.environ["HOME"])


def socket_path():
    return next((path for path in SOCKETS if os.path.exists(path)), SOCKETS[-1])
WINDOW = (40, 40, 1280, 760)


def rpc(method, params=None, timeout=30):
    try:
        conn = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        conn.settimeout(timeout)
        conn.connect(socket_path())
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


def wait(predicate, seconds, step=0.25):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:  # bounded wait for the app's own state
        value = predicate()
        if value:
            return value
        time.sleep(step)
    return None


def window_layers():
    result = rpc("debug.layers")
    return ((result or {}).get("windows") or [{}])[0] if isinstance(result, dict) else {}


def vertical_dividers(window):
    """Vertical divider areas as (x_mid, y_mid from the top), left to right."""
    height = (window.get("frame") or [0, 0, 0, WINDOW[3]])[3]
    return sorted((x + w / 2, height - (y + h / 2)) for x, y, w, h in window.get("divider_areas_in_window") or [] if h > w)


def pane_rects(window):
    """Pane rings as (x, y from the top, w, h), left to right."""
    height = (window.get("frame") or [0, 0, 0, WINDOW[3]])[3]
    rects = []
    for plane in window.get("planes") or []:
        for ring in plane.get("rings") or []:
            x, y, w, h = ring.get("frame_in_window") or (0, 0, 0, 0)
            rects.append((x, height - (y + h), w, h))
    return sorted(rects)


def action(name, **extra):
    r = rpc("action.run", {"action": name, "origin": "script", **extra}, timeout=60)
    time.sleep(1.0)  # sleep-ok: the action's layout and first page paint before the next step
    return r


scratch = tempfile.mkdtemp(prefix=f"trdl-{o.tag}-")
config = os.path.join(scratch, "cmux.json")
with open(config, "w") as f:
    f.write("{}\n")
ghostty = os.path.join(scratch, "ghostty")
with open(ghostty, "w") as f:
    f.write("background = #ff00ff\nforeground = #ff00ff\ncursor-color = #ff00ff\n")
env = {"HOME": os.environ["HOME"], "USER": os.environ.get("USER", ""), "TMPDIR": os.environ.get("TMPDIR", "/tmp"),
       "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "CMUX_NEXT_NO_ACTIVATE": "1", "CMUX_NEXT_SOCKET_MODE": "automation",
       "CMUX_NEXT_TEST_WINDOW_SCREEN": "last", "CMUX_NEXT_CONFIG_FILE": config, "CMUX_NEXT_GHOSTTY_CONFIG": ghostty,
       "CMUX_NEXT_SKIP_ONBOARDING": "1", "CMUX_NEXT_TEST_WINDOW_FRAME": ",".join(map(str, WINDOW))}
teardown = TagTeardown(APP)
teardown.install()
log = open(os.path.join(o.out, "app.log"), "a")
app = subprocess.Popen([BINARY, "--skip-onboarding"], env=env, stdout=log, stderr=log, stdin=subprocess.DEVNULL)
result = {"arm": o.arm, "notes": []}
try:
    if not wait(lambda: any(os.path.exists(path) for path in SOCKETS) and "error" not in (rpc("debug.focus") or {"error": 1}), 180):
        sys.exit(f"TRDL-FAIL {o.arm} app did not come up")
    rpc("debug.onboarding", {"action": "close"})
    action("newTab", focus=True)
    action("splitRight", focus=False)
    if not wait(lambda: vertical_dividers(window_layers()), 30):
        sys.exit(f"TRDL-FAIL {o.arm} no vertical divider after splitRight")
    result["new_tab_page"] = action("palette.newAgentChat", focus=True)
    # The New Tab page draws its page and reports its tools; the layout holds still before the drag.
    wait_stable(lambda: (pane_rects(window_layers()), vertical_dividers(window_layers())), "the split", timeout=15,
                interval=0.2, raise_on_timeout=False)
    time.sleep(2.0)  # sleep-ok: the page's first paint and its header tools' first report
    layers = window_layers()
    x0, y0 = vertical_dividers(layers)[0]
    panes = pane_rects(layers)
    left = panes[0] if panes else (0, 0, x0, WINDOW[3])
    result["start"] = {"divider_x": x0, "left_pane": left}
    path = [-o.step_pt] * o.steps + [o.step_pt] * (2 * o.steps) + [-o.step_pt] * o.steps

    def drag():
        rpc("debug.mouse", {"action": "down", "x": x0, "y": y0})
        x = x0
        for delta in path:
            rpc("debug.mouse", {"action": "drag", "x": x, "y": y0, "to_x": x + delta, "to_y": y0, "steps": 1,
                                "press": False, "release": False})
            x += delta
            time.sleep(1 / 60)
        rpc("debug.mouse", {"action": "up", "x": x, "y": y0})

    # Pass A: timing alone.
    rpc("debug.hangs", {"clear": True})
    rpc("debug.frames", {"action": "start"})
    rpc("debug.main_cpu", {"action": "start"})
    time.sleep(0.3)  # sleep-ok: frames at rest before the drag
    started = time.monotonic()
    drag()
    result["drag_s"] = round(time.monotonic() - started, 2)
    time.sleep(0.5)  # sleep-ok: the release's last frames
    cpu = rpc("debug.main_cpu", {"action": "stop"}) or {}
    frames = rpc("debug.frames", {"action": "stop"}) or {}
    hangs = rpc("debug.hangs") or {}
    moves = len(path)
    result["timing"] = {
        "frames": frames.get("frames"), "frame_p50_ms": frames.get("p50_ms"), "frame_p95_ms": frames.get("p95_ms"),
        "frame_max_ms": frames.get("max_ms"), "missed": frames.get("missed"), "over_8_33": frames.get("over_8_33_ms"),
        "hang_count": hangs.get("count"), "hang_max_ms": hangs.get("max_ms"), "hang_total_ms": hangs.get("total_ms"),
        "main_ms_per_move": round((cpu.get("main_ms_total") or 0) / moves, 3) if moves else None,
        "main_ms_p95": cpu.get("main_ms_p95"), "main_ms_max": cpu.get("main_ms_max"),
        "errors": [e for e in (frames.get("error"), hangs.get("error"), cpu.get("error")) if e]}
    wait_stable(lambda: vertical_dividers(window_layers()), "the divider after pass A", timeout=10, interval=0.2,
                raise_on_timeout=False)

    # Pass B: every frame recorded, then read.
    frames_dir = os.path.join(o.out, "frames")
    result["record"] = rpc("debug.window_record", {"dir": frames_dir, "seconds": 12})
    time.sleep(0.5)  # sleep-ok: rest frames before the drag set the button's place
    drag()
    time.sleep(1.0)  # sleep-ok: the release settles inside the recording
    wait(lambda: os.path.exists(os.path.join(frames_dir, "frames.json")), 20)
    probe_y = left[1] + left[3] * 0.6
    band = (left[1] + 2, left[1] + 40)
    read = subprocess.run([o.analyzer, frames_dir, str(WINDOW[2]), str(band[0]), str(band[1]), str(probe_y)],
                          capture_output=True, text=True, timeout=600)
    rows = [json.loads(line) for line in read.stdout.splitlines() if line.startswith("{")]
    try:
        meta = json.load(open(os.path.join(frames_dir, "frames.json")))
        result["page_age_ms_max"] = max((f.get("pageAgeMs") or 0) for f in (meta.get("frames") or meta if isinstance(meta, list) else []))
    except (OSError, ValueError, TypeError, AttributeError):
        pass
    good = [r for r in rows if r.get("divider") is not None and r.get("button") is not None]
    if len(good) < 20:
        result["notes"].append(f"analyzer found the divider and button in {len(good)} of {len(rows)} frames: {read.stderr[-300:]}")
    else:
        # Image pixels per point: the analyzer works in the frame's pixels.
        scale = good[0]["w"] / WINDOW[2]
        gaps = [(r["divider"] - r["button"]) / scale for r in good]
        dividers = [r["divider"] / scale for r in good]
        rest = statistics.median(gaps[:8])
        moving, lags, travel = [], [], []
        for i in range(1, len(good)):
            step = abs(dividers[i] - dividers[i - 1])
            if step >= 0.5:
                moving.append(i)
                travel.append(step)
                lags.append(abs(gaps[i] - rest))
        per_frame = statistics.median(travel) if travel else 0
        lags_sorted = sorted(lags)

        def pct(q):
            return round(lags_sorted[min(len(lags_sorted) - 1, int(q * len(lags_sorted)))], 2) if lags_sorted else None
        result["lag"] = {"frames_read": len(rows), "frames_moving": len(moving), "rest_gap_pt": round(rest, 2),
                         "divider_pt_per_frame": round(per_frame, 2), "lag_p50_pt": pct(0.5), "lag_p95_pt": pct(0.95),
                         "lag_max_pt": round(max(lags), 2) if lags else None,
                         "frames_off_over_1pt": sum(1 for v in lags if v > 1),
                         "frames_behind_p95": round(pct(0.95) / per_frame, 2) if per_frame and lags_sorted else None}
        # Frames whose gap strays most, for the PR's stills.
        worst = sorted(range(len(moving)), key=lambda k: -lags[k])[:5]
        result["lag"]["worst_frames"] = [good[moving[k]]["i"] for k in worst]
finally:
    if app.poll() is None:
        rpc("action.run", {"action": "quit", "origin": "script"}, timeout=5)
        try:
            app.wait(15)
        except subprocess.TimeoutExpired:
            app.send_signal(signal.SIGTERM)  # the PID this script started
            try:
                app.wait(15)
            except subprocess.TimeoutExpired:
                app.kill()
    teardown.end()
    with open(os.path.join(o.out, "result.json"), "w") as f:
        json.dump(result, f, indent=1)
print("TRDL-RESULT " + json.dumps(result), flush=True)
