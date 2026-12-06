#!/usr/bin/env python3
"""GUI proof: the sidebar's Priority page follows a two-finger swipe and never stops part way.

Lawrence, 2026-12-05, of the first attempt: "It kind of freezes in the middle and it's not fully interactive.
like it gets stuck". This launches the tagged app (no activation) and sends trackpad gestures one event a
display frame (`debug.mouse` scroll with a phase, the path a real gesture takes), then checks:

- the list and the page move 1:1 with the fingers (their layer shift equals the distance sent);
- a slow short swipe settles back, a flick and a long swipe settle on the page;
- past the page's end the pages rubber-band and come back;
- fingers that catch a settle turn it around, and nothing is left part way;
- the footer's tray button does the same, and a second press mid-slide turns it around;
- frame intervals over the swipes and their settles (`debug.frames`: refresh, p99, max, missed, the longest
  main-thread turn), beside the same host's frames at idle. A shared GUI host misses a refresh now and then at
  rest, so the check is a bound (under 1 in 100 missed, no main-thread turn of two refreshes), and the numbers
  are the result to read.

It writes before/after window shots ($NX_CAPTURE), a per-frame recording of the app's own window
(`debug.window_record`) and summary.json.

Usage (nx-remote --needs gui --app-from-fleet cmux --tag T --ref SHA):
  sidebar-priority-page-proof.py --app "$NX_APP" --tag "$NX_APP_TAG" --out "$NX_ARTIFACTS"
Stop the app afterwards with "$NX_APP_STOP".
"""
import argparse, json, os, re, socket, subprocess, sys, tempfile, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from state_wait import wait_until  # noqa: E402

parser = argparse.ArgumentParser()
parser.add_argument("--app", required=True)
parser.add_argument("--tag", required=True)
parser.add_argument("--out", required=True)
parser.add_argument("--rounds", type=int, default=10)
opts = parser.parse_args()
os.makedirs(opts.out, exist_ok=True)
SOCKET = os.environ.get("NX_APP_SOCKET") or f"/tmp/cmux-debug-{opts.tag}.sock"
SCRATCH = tempfile.mkdtemp(prefix=f"sbpage-{opts.tag}-")
POINT = {"x": 110, "y": 320}
FINGERS_MS = 40 / 120 * 1000 + 20  # a measured swipe: 40 events, one a frame at 120 Hz, and the rpc's own delay
failures, summary = [], {"checks": [], "frames": []}


def check(ok, what):
    print(("ok   " if ok else "FAIL ") + what, flush=True)
    summary["checks"].append({"ok": bool(ok), "what": what})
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


def paging():
    """The pager's state: `shown`, each page's layer shift, the sidebar's width and the tray button's point."""
    windows = (rpc("debug.sidebar_rows") or {}).get("windows") or []
    info = (windows[0] if windows else {}).get("paging") or {}

    def shift(key):
        found = re.search(r"tx=(-?[0-9.]+)", info.get(key, ""))
        return float(found.group(1)) if found else None

    width = re.search(r"frame=\([^,]+, [^,]+, ([0-9.]+),", info.get("page", ""))
    button = [float(v) for v in info["priority_button"].split(",")] if info.get("priority_button") else None
    return {"shown": info.get("priority_page") == "shown", "list": shift("page"), "page": shift("priority_view"),
            "moving": "neighbor" in info, "width": float(width.group(1)) if width else None, "button": button, "raw": info}


def scroll(dx, phase):
    return rpc("debug.mouse", dict(POINT, action="scroll", dx=dx, dy=0, phase=phase, hover=False))


def swipe(distance, events, hz=120, release=True, begin=True):
    """One gesture of `distance` points in `events` events, one a frame at `hz`, as fingers send them."""
    step, due = distance / events, time.perf_counter()
    for index in range(events):
        scroll(step, "began" if index == 0 and begin else "changed")
        due += 1 / hz
        time.sleep(max(0, due - time.perf_counter()))  # sleep-ok: paces the gesture's events to the display's frames
    if release:
        scroll(0, "ended")


def flick(direction):
    """A flick: 48 points in 6 events 8 ms apart, in one call. `debug.sidebar_wheel` stamps each event's time, which
    the release reads the fingers' speed from (a `debug.mouse` scroll carries none)."""
    return rpc("debug.sidebar_wheel", dict(POINT, dx=8 * direction, dy=0, count=6, trackpad=True, interval_ms=8))


def rest(shown, what):
    """Waits for the pages to come to rest and checks which one shows, with no page left part way."""
    try:
        state = wait_until(lambda: (lambda s: s if not s["moving"] and s["shown"] == shown and s["list"] == 0 and s["page"] in (0, None) else None)(paging()), what, timeout=5, interval=0.05)
    except Exception:  # the check below says what was left
        state = paging()
    still = not state["moving"] and state["list"] == 0 and (state["page"] in (0, None))
    check(state["shown"] == shown and still, f"{what}: at rest on the {'Priority page' if shown else 'list'} "
          f"(shown={state['shown']} moving={state['moving']} list={state['list']} page={state['page']})")
    return state


def shot(label):
    path = os.path.join(opts.out, f"{label}.png")
    capture = os.environ.get("NX_CAPTURE")
    done = subprocess.run(["bash", capture, "shot", "--pid", str(app.pid), "--out", path], capture_output=True, text=True, timeout=120) if capture else None
    if not done or done.returncode != 0:
        print("shot", label, "screen capture failed:", ((done.stdout + done.stderr).strip()[-200:] if done else "no $NX_CAPTURE"), flush=True)
        # The app's own render of its window (no blur, no terminal text) when the host cannot shoot it.
        reply = rpc("debug.window_snapshot", {"path": path})
        print("shot", label, "window_snapshot", json.dumps(reply)[:160], flush=True)
    check(os.path.exists(path), f"{label}: the window is captured ({'screen' if done and done.returncode == 0 else 'app render'})")


def measured(label, gesture):
    """Frame intervals over `gesture` and its settle."""
    rpc("debug.frames", {"action": "start"})
    gesture()
    time.sleep(0.7)  # sleep-ok: the settle spring's length, inside the frame probe's window
    stats = rpc("debug.frames", {"action": "stop"}) or {}
    row = {k: stats.get(k) for k in ("frames", "refresh_ms", "p50_ms", "p99_ms", "max_ms", "missed", "missed_split", "missed_frames", "main_p99_ms", "main_max_ms")}
    row["label"] = label
    summary["frames"].append(row)
    print("frames", json.dumps(row), flush=True)
    return row


app = None
try:
    config = os.path.join(SCRATCH, "cmux.json")
    with open(config, "w") as f:
        json.dump({"appearance": {"theme": "Catppuccin Mocha"}}, f)
    open(os.path.join(SCRATCH, "ghostty"), "w").write("")
    if os.path.exists(SOCKET):
        os.unlink(SOCKET)
    env = {"HOME": os.environ["HOME"], "USER": os.environ.get("USER", ""), "TMPDIR": os.environ.get("TMPDIR", "/tmp"),
           "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "CMUX_NEXT_NO_ACTIVATE": "1", "CMUX_NEXT_SOCKET_MODE": "automation",
           "CMUX_NEXT_CONFIG_FILE": config, "CMUX_NEXT_GHOSTTY_CONFIG": os.path.join(SCRATCH, "ghostty"),
           "CMUX_NEXT_CHIEF_ISOLATED": "1", "CMUX_NEXT_CHIEF_HOME": os.path.join(SCRATCH, "chief"),
           "CMUX_NEXT_TEST_WINDOW_FRAME": "60,60,1100,760", "ACPMUX_AGENT_LAUNCH": "deny", "NX_REMOTE": "1"}
    log = open(os.path.join(opts.out, "app.log"), "a")
    app = subprocess.Popen([os.path.join(opts.app, "Contents/MacOS/cmux DEV")], env=env, stdout=log, stderr=log, stdin=subprocess.DEVNULL)
    print("launched pid", app.pid, flush=True)
    wait_until(lambda: os.path.exists(SOCKET) and paging()["width"], "the tagged app's sidebar", timeout=180, interval=0.5)
    for name in ("api", "web", "docs"):
        rpc("action.run", {"action": "workspace.newAtBottom", "args": {}, "focus": False, "origin": "script"})
    # Plain names on every row (a new terminal's title is its user and host; a tag's app restores earlier workspaces).
    snap = rpc("snapshot.get") or {}
    names = ["api", "web", "docs", "notes", "infra", "design", "mobile", "billing", "search", "release", "review", "tests"]
    for index, ws in enumerate((snap.get("topology") or snap).get("workspaces") or []):
        rpc("workspace.rename", {"workspace_id": ws.get("id"), "title": names[index % len(names)]})
    time.sleep(1.0)  # sleep-ok: the new rows' entrance, before the first shot
    start = rest(False, "launch")
    width = start["width"]
    summary["sidebar_width"] = width
    check(start["button"] is not None, "the footer shows the tray button")
    shot("before-list")

    # 1:1 under the fingers: after 60 points the list is 60 points right and the page one width left of it.
    swipe(30, 5, release=False)
    first = paging()
    swipe(60, 10, release=False, begin=False)
    held = paging()
    check(None not in (first["list"], held["list"], held["page"]) and abs(held["list"] - first["list"] - 60) < 0.5
          and abs(held["page"] - (held["list"] - width)) < 0.5,
          f"60 more points of swipe move the list 60 more, the page one width left of it (list {first['list']} -> {held['list']}, page={held['page']})")
    swipe(width * 0.45 - 90, 20, release=False, begin=False)
    shot("mid-swipe")
    scroll(0, "ended")
    rest(False, "a swipe released before half way, at rest speed")

    swipe(width * 0.3, 60)
    rest(False, "a slow short swipe")
    flick(1)
    rest(True, "a flick to the right (48 points: a fifth of the way, by its speed)")
    shot("after-priority-page")

    # Past the page's end: the pages follow with resistance, never more than the band, and come back.
    swipe(width, 40, release=False)
    band = paging()
    check(band["page"] is not None and 0 < band["page"] <= width * 0.16, f"past its end the page rubber-bands (shift {band['page']} of width {width})")
    shot("rubber-band")
    scroll(0, "ended")
    rest(True, "a release past the page's end")

    swipe(-width * 0.7, 30)
    rest(False, "a long swipe to the left")

    # Fingers catch the settle and turn it around.
    swipe(width * 0.7, 20)
    caught = paging()
    swipe(-width * 0.5, 20)
    rest(False, f"a settle to the page caught on its way (moving={caught['moving']}, list at {caught['list']}) and swiped back")
    flick(1)
    flick(-1)
    rest(False, "a flick in and a flick back before the settle ends")
    flick(1)
    rest(True, "a flick in")
    flick(-1)
    rest(False, "a flick out")

    # The tray button, with no trackpad.
    button = dict(x=start["button"][0], y=start["button"][1])
    rpc("debug.mouse", dict(button, action="click"))
    rest(True, "a press on the tray button")
    rpc("debug.mouse", dict(button, action="click"))
    rest(False, "a second press")
    rpc("debug.mouse", dict(button, action="click"))
    rpc("debug.mouse", dict(button, action="click"))
    rest(False, "two presses, the second while the pages slide")

    # Frame intervals: the swipe in and the swipe out with their settles, `rounds` times.
    idle = [measured(f"idle-{index}", lambda: time.sleep(0.35)) for index in range(opts.rounds)]  # sleep-ok: the host's own missed refreshes, for reference
    summary["frames"] = []
    summary["frames_idle"] = {"frames": sum(r.get("frames") or 0 for r in idle), "missed": sum(r.get("missed") or 0 for r in idle),
                              "max_ms": max(r.get("max_ms") or 0 for r in idle)}
    print("frames idle", json.dumps(summary["frames_idle"]), flush=True)
    for index in range(opts.rounds):
        measured(f"swipe-in-{index}", lambda: swipe(width * 0.7, 40))
        rest(True, f"measured swipe in {index}")
        measured(f"swipe-out-{index}", lambda: swipe(-width * 0.7, 40))
        rest(False, f"measured swipe out {index}")
    rows = [r for r in summary["frames"] if r.get("frames")]
    check(len(rows) == 2 * opts.rounds, f"the frame probe counted frames in every pass ({len(rows)} of {2 * opts.rounds}; a window that draws none is unlit or covered)")
    if rows:
        refresh = rows[0].get("refresh_ms") or 0
        worst = {"refresh_ms": refresh, "hz": round(1000 / refresh) if refresh else None, "frames": sum(r["frames"] for r in rows),
                 "missed": sum(r.get("missed") or 0 for r in rows), "p99_ms": max(r.get("p99_ms") or 0 for r in rows),
                 "max_ms": max(r.get("max_ms") or 0 for r in rows),
                 "main_max_ms": max(r.get("main_max_ms") or 0 for r in rows),
                 # The probe's own first frame (at 0 ms) is its start, not the swipe.
                 "under_fingers": sum(1 for r in rows for m in r.get("missed_frames") or [] if 0 < m.get("at_ms", 0) <= FINGERS_MS)}
        summary["frames_total"] = worst
        print("frames total", json.dumps(worst), flush=True)
        check(worst["missed"] * 100 < worst["frames"] and worst["main_max_ms"] < 2 * refresh,
              f"frames at {worst['hz']} Hz over the swipes and settles: {worst['missed']} of {worst['frames']} missed ({worst['under_fingers']} "
              f"while the fingers move the pages); longest main-thread turn {worst['main_max_ms']:.2f} ms of {refresh:.2f}; idle reference {summary['frames_idle']['missed']} of {summary['frames_idle']['frames']} missed; "
              f"p99 {worst['p99_ms']:.2f} ms, max {worst['max_ms']:.2f} ms)")

    # The recording: the app's own window, a frame a refresh, over one of each move.
    frames = os.path.join(opts.out, "recording")
    os.makedirs(frames, exist_ok=True)
    print("record", json.dumps(rpc("debug.window_record", {"dir": frames, "seconds": 8}))[:200], flush=True)
    time.sleep(0.4)  # sleep-ok: the recording's lead-in on the list at rest
    swipe(width * 0.75, 45)
    time.sleep(0.9)  # sleep-ok: the settle and a beat on the page, for the recording
    swipe(width, 30, release=False)
    scroll(0, "ended")
    time.sleep(0.7)  # sleep-ok: the rubber band's return, for the recording
    swipe(-width * 0.75, 45)
    time.sleep(0.8)  # sleep-ok: the settle, for the recording
    swipe(width * 0.6, 20)
    swipe(-width * 0.7, 20)
    time.sleep(0.7)  # sleep-ok: the caught settle's end, for the recording
    rpc("debug.mouse", dict(button, action="click"))
    time.sleep(0.8)  # sleep-ok: the button's slide, for the recording
    rpc("debug.mouse", dict(button, action="click"))
    try:
        wait_until(lambda: os.path.exists(os.path.join(frames, "frames.json")), "the recording's frames.json", timeout=30, interval=0.25)
    except Exception:
        pass
    check(os.path.exists(os.path.join(frames, "frames.json")), "the recording ended with its frame list")
    rest(False, "the end of the recording")
finally:
    with open(os.path.join(opts.out, "summary.json"), "w") as f:
        json.dump(summary, f, indent=1)
    print(f"{len(failures)} failure(s)", flush=True)
sys.exit(1 if failures else 0)
