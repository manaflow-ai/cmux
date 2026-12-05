#!/usr/bin/env python3
"""The agent chat in WebKit against Chromium (the `agent.chromium` Debug toggle spike).

Launches a tagged DEBUG app once per mode, with the mock agent host, and measures the chat:
  own       the pane's own WebKit host (what ships)
  page      the shared page host in WebKit (`agent.pageHost`), to separate the host from the engine
  chromium  the shared page host in Chromium (`agent.chromium`, `browser.defaultEngine: chromium`)

Per mode: the engine that showed the chat (`debug.agent_pane engine`); time from the open action to
the first text and to a visible composer, for the first chat and for each of `--chats` more; memory
(physical footprint of the app, its Chromium helpers and the WebKit processes it is responsible
for, bench_memory.py) at launch, with one chat and with `--chats`; flings over `--rows` seeded rows; and
typing latency in the composer (keydown to the next frame and to its paint, the page's own
typingStats) for `--keys` keys sent with `debug.key`; and scroll ticks (Leo, 2026-11-07: "I do one
tick up, one tick down ... it doesn't jolt as, like, the jumpy sort of spry, springy feel"): native
scroll events at the chat (`debug.mouse` scroll, at the page view in Chromium), `--ticks` single ticks
up and down of 120 px in 20 eased events 8 ms apart and one 3,000 px flick each way, over a
`--tick-small-rows` chat and the `--rows` chat, once as a trackpad gesture (scroll phases) and once as
plain pixel wheel events (a smoothing tool such as Mos), read with the page's `tick_watch`: frame
intervals and work, the wheel events wheelGlide.ts took as notches, and the page's own offset writes
during the input. With `--activate` the app runs active and the
report adds which window holds the keys once the chat is focused (a Chromium page is its own child
window). Every mode launches with in-tree pages off (CMUX_IN_TREE_PAGES=0, in_tree_mode.py): in Chromium the keys
and scroll ticks go to the chat's page window, which exists only with them off (on by default); a mode whose app
reports another mode is not measured. Runs on a fleet mini, never a laptop:
  agent-engine-bench.py --tag TAG --app BUNDLE [--modes own,page,chromium] [--chats 10] [--json FILE]
"""
import argparse, glob, hashlib, json, math, os, signal, socket, statistics, subprocess, sys, tempfile, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import bench_memory  # noqa: E402
from bench_launch import LaunchError, launch_app, bundle_id, require_no_person_mac  # noqa: E402
from state_wait import wait_until, wait_stable, StateWaitTimeout  # noqa: E402
import in_tree_mode  # noqa: E402

parser = argparse.ArgumentParser()
parser.add_argument("--tag", required=True)
parser.add_argument("--app", required=True)
parser.add_argument("--modes", default="own,page,chromium")
parser.add_argument("--chats", type=int, default=10)
parser.add_argument("--keys", type=int, default=40)
parser.add_argument("--flings", type=int, default=3)
parser.add_argument("--rows", type=int, default=5000, help="seeded transcript rows")
parser.add_argument("--fling-seconds", type=float, default=3, help="duration of each measured bottom-to-top fling")
parser.add_argument("--target-hz", type=float, help="count lost refresh slots against this target instead of idle cadence")
parser.add_argument("--ticks", type=int, default=6, help="single scroll ticks each way per variant (0: none)")
parser.add_argument("--tick-small-rows", type=int, default=60, help="seeded rows of the small chat the ticks also run on")
parser.add_argument("--settle", type=float, default=10)
parser.add_argument("--activate", action="store_true", help="run the app active, to see which window takes the keys")
parser.add_argument("--open", action="store_true",
                    help="launch through LaunchServices (`open -n`), for a shell outside the console's GUI session (ssh)")
parser.add_argument("--out", default="/tmp")
parser.add_argument("--json")
parser.add_argument("--rate-arms", action="store_true",
                    help="also type, and read the page's frame cadence, at the WebKit page's capped and full render rates")
parser.add_argument("--nolimit-switches", default="disable-frame-rate-limit:disable-gpu-vsync",
                    help="Chromium switches (colon-separated) the chromium-nolimit mode launches with")
parser.add_argument("--shots", help="a folder: light and dark screen captures of the open session in each mode, with the window glass on")
opts = parser.parse_args()
if opts.activate:
    require_no_person_mac("agent-engine-bench")  # --open --activate takes focus without BenchApp's check
if (opts.rows < 1 or opts.flings < 1 or not math.isfinite(opts.fling_seconds) or opts.fling_seconds <= 0
        or opts.target_hz is not None and (not math.isfinite(opts.target_hz) or opts.target_hz <= 0)):
    parser.error("--rows, --flings, --fling-seconds and --target-hz must be positive and finite")
# LaunchServices reports the real path (/private/tmp for /tmp), so match processes by it.
TAG, APP = opts.tag, os.path.realpath(opts.app.rstrip("/"))
BUNDLE_ID = bundle_id(APP) or f"com.cmuxterm.app.debug.{TAG}"
SOCKET = f"/tmp/cmux-debug-{TAG}.sock"
CLI = os.path.join(APP, "Contents/Resources/bin/cmux")
BINARY = next((p for p in sorted(glob.glob(os.path.join(APP, "Contents/MacOS/*"))) if not p.endswith(".dylib")), None)
TUNABLES = {"own": {"agent.chromium": False}, "page": {"agent.pageHost": True, "agent.chromium": False}, "chromium": {"agent.chromium": True},
            "chromium-nolimit": {"agent.chromium": True}}
CADENCE_SECONDS = 1.5
app = None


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
        return reply.get("result") if reply.get("ok") else {"error": reply.get("error")}
    except (OSError, ValueError) as error:
        return {"error": str(error)}


def pane(action, timeout=30, **params):
    return rpc("debug.agent_pane", dict(params, action=action), timeout=timeout) or {}


def wait(check, seconds, step=0.25):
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


def page_settled(what, timeout=30):
    """The chat page's readiness (rows, text lengths, composer) read the same several times in a row."""
    def read():
        ready = pane("readiness", timeout=5)
        if ready.get("error"):
            raise RuntimeError(ready["error"])
        return ready
    try:
        wait_stable(read, what, timeout=timeout, interval=0.1, reads=5)
    except StateWaitTimeout:
        print(f"warning: {what} never settled in {timeout} s", flush=True)


def median(values):
    values = [v for v in values if v is not None]
    return round(statistics.median(values), 1) if values else None


def finite_number(value):
    return type(value) in (int, float) and math.isfinite(value)


def fling_metrics(fling, perf, seed, requested_rows, seconds, target_hz):
    """Validate an observed fling independently of whether its performance meets a budget."""
    samples = perf.get("samples") if isinstance(perf, dict) else None
    intervals = [s.get("interval_ms") for s in samples] if isinstance(samples, list) and all(isinstance(s, dict) for s in samples) else None
    valid = bool(intervals) and all(finite_number(ms) and ms >= 0 for ms in intervals)
    finished = (not fling.get("error") and fling.get("running") is False and isinstance(perf, dict)
                and not perf.get("error") and perf.get("running") is False)
    # syntheticRows emits complete three-row turns (5000 requested becomes 4998).
    expected_rows = max(1, requested_rows // 3) * 3
    seed_valid = (isinstance(seed, dict) and not seed.get("error") and seed.get("rows") == expected_rows
                  and finite_number(seed.get("commit_ms")) and seed["commit_ms"] >= 0)
    duration = sum(intervals) if valid else None
    nominal = 1000 / target_hz if target_hz else fling.get("nominal_ms")
    has_nominal = finite_number(nominal) and nominal > 0
    distance = fling.get("distance_px")
    count = fling.get("frames")
    full_ring = valid and type(count) is int and len(intervals) == count - 1
    full_duration = valid and duration > 0 and duration >= max(0.1, seconds) * 1000 - 0.005 * len(intervals)
    # perf_stats is a bounded ring; a long fling may retain only its tail. Never divide a
    # whole-fling dropped count by that tail's duration or report its blank count as complete.
    complete = bool(finished and seed_valid and fling.get("rows") == seed.get("rows") and full_ring
                    and full_duration and finite_number(distance) and distance > 0 and has_nominal)
    dropped = sum(max(0, math.floor(ms / nominal + 0.5) - 1) for ms in intervals) if valid and has_nominal else None
    return {
        "source": "debug.agent_pane fling + perf_stats(raw=true); requestAnimationFrame timestamps",
        "duration_precision": "sum of intervals rounded by the API to 0.01 ms",
        "complete": complete,
        "expected_seed_rows": expected_rows,
        "seed_valid": seed_valid,
        "full_ring": bool(full_ring),
        "full_duration": bool(full_duration),
        "target_hz": target_hz,
        "nominal_ms": nominal,
        "measured_interval_p50_ms": statistics.median(intervals) if valid else None,
        "intervals_ms": intervals,
        "sampled_duration_ms": duration,
        "observed_duration_ms": duration if complete else None,
        "dropped_slots": dropped if complete else None,
        "dropped_slots_per_s": dropped * 1000 / duration if complete and duration > 0
                               and isinstance(dropped, (int, float)) else None,
        "blank_model_frames": perf.get("blank_frames") if finished and valid else None,
        "blank_model_source": "mounted spans at last React commit versus scroll geometry, sampled before paint",
        "blank_model_scope": "whole fling intervals" if complete else "retained samples only",
        "blank_ms": None,  # The existing flag does not establish painted blank duration.
    }


def measured_fling(seed):
    """Keep the existing fling stats plus its recorder, before another fling resets it."""
    options = {"nominal_ms": 1000 / opts.target_hz} if opts.target_hz else {}
    fling = pane("fling", seconds=opts.fling_seconds, wait=True, timeout=max(60, opts.fling_seconds + 30), **options)
    if not isinstance(fling, dict):
        fling = {"error": "invalid fling reply", "raw_reply": fling}
    perf = pane("perf_stats", raw=True)
    fling["perf_stats"] = perf
    fling["frame_metrics"] = fling_metrics(fling, perf, seed, opts.rows, opts.fling_seconds, opts.target_hz)
    return fling


def gesture(target, total, events, phased, errors):
    """One scroll of `total` px (positive scrolls up) in `events` eased native events 8 ms apart; a
    refused event's error goes into `errors`."""
    weights = [(1 - index / events) ** 2 for index in range(events)]
    whole = sum(weights)
    start = time.monotonic()
    for index, weight in enumerate(weights):
        # Paced from the gesture's start, so a slow call does not stretch the spacing.
        time.sleep(max(0.0, start + index * 0.008 - time.monotonic()))  # test harness: input pacing
        params = dict(target, action="scroll", dy=total * weight / whole, hover=index == 0)
        if phased:
            params["phase"] = "began" if index == 0 else "ended" if index == events - 1 else "changed"
        sent = rpc("debug.mouse", params)
        if isinstance(sent, dict) and sent.get("error"):
            errors.append(str(sent["error"])[:200])
    # sleep-ok: input pacing in the measured sequence, the gap that keeps gestures separate (no scroll offset is exposed)
    time.sleep(0.4)


def scroll_ticks(rows):
    """The page's frames while native scroll ticks and flicks move a `rows`-row chat, per input kind."""
    seeded = pane("seed_rows", count=rows, timeout=60)
    seed_error = seeded.get("error") if isinstance(seeded, dict) else "no seed reply"
    page_settled(f"the seeded {rows}-row transcript")
    engine = pane("engine")
    target = {"target": "page", "pane": engine.get("pane")} if engine.get("engine") == "cef" else {"pane": engine.get("pane")}
    out = {"rows": rows, "seed": seeded}
    for kind, phased in (("trackpad", True), ("wheel", False)):
        errors = [f"seed_rows {rows}: {seed_error}"[:200]] if seed_error else []
        started = pane("tick_watch")
        if not started.get("started"):
            errors.append(f"tick_watch start: {started.get('error') or started}"[:200])
        for _ in range(opts.ticks):
            gesture(target, 120, 20, phased, errors)
            gesture(target, -120, 20, phased, errors)
        gesture(target, 3000, 60, phased, errors)
        gesture(target, -3000, 60, phased, errors)
        watch = {"stop": True, **({"nominal_ms": 1000 / opts.target_hz} if opts.target_hz else {})}
        out[kind] = pane("tick_watch", **watch)
        if out[kind].get("error"):
            errors.append(f"tick_watch stop: {out[kind]['error']}"[:200])
        # A tick run is only a measurement when every event went in and the page saw them move it.
        out[kind]["errors"] = errors[:5]
        out[kind]["complete"] = not errors and bool(out[kind].get("moved_frames"))
        print(f"ticks rows={rows} {kind}", json.dumps(out[kind]), flush=True)
    return out


def flings_complete(flings, requested):
    return (isinstance(flings, list) and len(flings) == requested
            and all(isinstance(f, dict) and (f.get("frame_metrics") or {}).get("complete") is True for f in flings))


def open_chat():
    """Opens a chat; ms from the action to the first text and to a visible composer, and its engine."""
    start = time.monotonic()
    reply = rpc("action.run", {"action": "palette.newAgentChat"})
    error = reply.get("error") if isinstance(reply, dict) else None
    # The socket answers after about 2 s; an action still running then goes on, so wait for the page.
    if error and not (isinstance(error, dict) and (error.get("data") or {}).get("state") == "in_progress"):
        return {"error": error}
    content = interactive = None
    deadline = start + 30
    while time.monotonic() < deadline and interactive is None:
        ready = pane("readiness", timeout=5)
        now = round((time.monotonic() - start) * 1000, 1)
        if content is None and (ready.get("body_text_length") or 0) > 0:
            content = now
        if ready.get("composer_visible") and ready.get("document_ready"):
            interactive = now
        time.sleep(0.02)  # test harness: poll the page about once a frame
    return {"content_ms": content, "interactive_ms": interactive, "engine": pane("engine").get("engine")}


def memory(label, chats):
    got = bench_memory.sample(app.pid, APP, label, chats)
    return {"total_footprint_mb": got["total_footprint_mb"], "kinds": got["kinds"]}


def open_session():
    """A fresh chat shows the start screen, not the composer: ms from opening a mock session to its composer."""
    start = time.monotonic()
    pane("select_session", session="mock-session")
    ready = wait(lambda: (lambda r: r if r.get("composer_visible") else None)(pane("readiness", timeout=5)), 30, step=0.02)
    return {"composer_ms": round((time.monotonic() - start) * 1000, 1) if ready else None,
            "transcript_rows": (ready or {}).get("transcript_rows")}


def typing():
    pane("reset_typing")
    focused = pane("focus_composer").get("focused")
    # The chat's pane, not the focused one: keys for a Chromium page go to that pane's page window.
    target = {"target": "page", "pane": pane("engine").get("pane")} if pane("engine").get("engine") == "cef" else {}
    letters = "abcdefghijklmnopqrstuvwxyz"
    replies = []
    for index in range(opts.keys):
        replies.append(rpc("debug.key", dict(target, key=letters[index % len(letters)])))
        time.sleep(0.08)  # test harness: about a fast typist's pace
    errors = [r.get("error") for r in replies if isinstance(r, dict) and r.get("error")]
    # Wait for the keys that went in to reach the composer, then for the typing stats to stop changing (the last frame).
    sent = len(replies) - len(errors)
    if focused and not wait_until(lambda: (pane("readiness", timeout=5).get("composer_text_length") or 0) >= sent,
                                  f"{sent} typed keys in the composer", timeout=10, raise_on_timeout=False):
        print(f"warning: the composer never showed {sent} typed keys", flush=True)
    wait_stable(lambda: pane("typing_stats"), "the typing stats", timeout=10, interval=0.1, reads=4, raise_on_timeout=False)
    return {"composer_focused": focused, "first_key_reply": replies[0] if replies else None, "key_errors": len(errors),
            "composer_text_length": pane("readiness").get("composer_text_length"), **pane("typing_stats")}


def cadence():
    """The page's own frame cadence at rest: tick_watch's requestAnimationFrame loop for CADENCE_SECONDS with no input,
    its intervals' p50/p95 (frames.p50_ms is the interval the page draws at: 8.3 ms at 120 Hz, 16.7 ms at 60 Hz)."""
    started = pane("tick_watch")
    if not started.get("started"):
        return {"error": started.get("error") or "tick_watch did not start"}
    time.sleep(CADENCE_SECONDS)  # test harness: the watch counts the page's frames
    stopped = pane("tick_watch", stop=True)
    frames = stopped.get("frames") if isinstance(stopped.get("frames"), dict) else None
    return {"frames": frames} if frames else {"error": stopped.get("error") or "no frames"}


def rate_arms(mode):
    """Typing and cadence at the WebKit page's capped render rate (PreferPageRenderingUpdatesNear60FPSEnabled on) and at
    its full rate (off), through `debug.agent_pane full_rate`; the page's starting rate is put back after. A Chromium
    page has no WebKit rate: none."""
    if pane("engine").get("engine") == "cef":
        return {}
    start = pane("full_rate").get("full_rate")
    arms = {}
    for arm, enabled in (("capped", False), ("full", True)):
        set_to = pane("full_rate", enabled=enabled).get("full_rate")
        time.sleep(1.5)  # test harness: WebKit applies the rate when the page is shown again (reshow under a snapshot)
        arms[arm] = {"full_rate": set_to, "cadence": cadence(), "typing": typing()}
        print(mode, arm, json.dumps({"full_rate": set_to, "cadence": arms[arm]["cadence"],
                                      **{k: arms[arm]["typing"].get(k) for k in ("to_work", "to_frame")}}), flush=True)
    if isinstance(start, bool):
        pane("full_rate", enabled=start)
        time.sleep(1.5)  # test harness: the starting rate is shown again before the flings
    return arms


def screen_shots(mode):
    """The screen with the chat's session open, light then dark: the screen, not the app's own snapshot,
    since only the window server composites a Chromium page window over the glass under it."""
    if not opts.shots:
        return None
    os.makedirs(opts.shots, exist_ok=True)
    taken = {}
    for look in ("light", "dark"):
        rpc("debug.appearance", {"mode": look})
        # screencapture takes one file per display; a single-display mini writes only d1.
        names = [os.path.join(opts.shots, f"{mode}-{look}-d{n}.png") for n in (1, 2)]
        last = {}

        def capture():
            done = subprocess.run(["/usr/sbin/screencapture", "-x", "-o", *names], capture_output=True, text=True, timeout=30)
            last["error"] = done.stderr.strip() or None
            return tuple(hashlib.sha1(open(n, "rb").read()).hexdigest() for n in names if os.path.exists(n))
        # Capture until two captures in a row match: the theme reload and the page's repaint have landed.
        wait_stable(capture, f"the {look} screen", timeout=20, interval=0.1, reads=2, raise_on_timeout=False)
        taken[look] = {"files": [n for n in names if os.path.exists(n)], "error": last.get("error")}
    rpc("debug.appearance", {"mode": "system"})
    taken["windows"] = rpc("debug.window_list")
    return taken


def focus_probe():
    if not opts.activate:
        return None
    subprocess.run(["osascript", "-e", f'tell application id "{BUNDLE_ID}" to activate'], capture_output=True, timeout=30)
    if not wait_until(lambda: (rpc("debug.focus") or {}).get("app_active"), "the app to become active", timeout=10,
                      raise_on_timeout=False):
        print("warning: the app never reported itself active", flush=True)
    focused = pane("focus_composer").get("focused")
    # The focus report (key window, first responders) read the same several times: focus has settled.
    report = wait_stable(lambda: rpc("debug.focus") or {}, "the focus report", timeout=10, interval=0.1, reads=4,
                         raise_on_timeout=False) or {}
    windows = [w for w in report.get("windows", []) if isinstance(w, dict)]
    return {"composer_focused": focused, "app_active": report.get("app_active"), "key_window": report.get("key_window"),
            "shell_window_is_key": any(w.get("is_key") for w in windows),
            "first_responders": [(w.get("appkit") or {}).get("first_responder") for w in windows]}


class Launched:
    """An app LaunchServices started (`--open`): its pid, and a wait for it to exit."""

    def __init__(self, pid):
        self.pid = pid

    def wait(self, timeout):
        if not bench_memory.wait_gone(self.pid, timeout):
            raise subprocess.TimeoutExpired("open", timeout)


def launch(mode, scratch):
    global app, SOCKET
    config = os.path.join(scratch, "cmux.json")
    json.dump({"browser": {"defaultEngine": "chromium"}}, open(config, "w"))
    tunables = os.path.join(scratch, "debug-tunables.json")
    json.dump({"version": 1, "values": TUNABLES[mode]}, open(tunables, "w"))
    with open(os.path.join(scratch, "ghostty"), "w") as ghostty:
        if opts.shots:
            # The window glass (Liquid Glass under a 0.7 theme tint), so the captures show what a page does over it;
            # an empty config is an opaque window.
            ghostty.write("background-opacity = 0.7\nbackground-blur = macos-glass-regular\n")
    env = {"HOME": os.environ["HOME"], "USER": os.environ.get("USER", ""), "TMPDIR": os.environ.get("TMPDIR", "/tmp"),
           "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "CMUX_NEXT_SOCKET_MODE": "automation", "CMUX_DEV_BACKEND_MODE": "local",
           "CMUX_NEXT_AGENT_PANE_MOCK": "1", "CMUX_NEXT_CONFIG_FILE": config, "CMUX_NEXT_DEBUG_TUNABLES_FILE": tunables,
           "CMUX_NEXT_TEST_WINDOW_SCREEN": "last", "CMUX_NEXT_GHOSTTY_CONFIG": os.path.join(scratch, "ghostty"),
           "CMUX_NEXT_TEST_WINDOW_FRAME": "40,40,1200,900"}
    if mode == "chromium-nolimit":
        env["CMUX_NEXT_CEF_EXTRA_SWITCHES"] = opts.nolimit_switches  # read by DEBUG builds only (CEFSwitches)
    if not opts.activate:
        env["CMUX_NEXT_NO_ACTIVATE"] = "1"
    # The chromium modes type and scroll through the chat's page window (debug.key / debug.mouse target page), which
    # exists only with in-tree pages off, and they are on by default. apply() also sets this process's environment,
    # which BenchApp passes to every later launch, so every mode keeps them off: one Chromium hosting for the comparison.
    in_tree_mode.apply("off", env)
    log_path = os.path.join(opts.out, f"app-{TAG}-{mode}.log")
    if opts.open:
        # LaunchServices starts the app in the console user's GUI session, which a process
        # started over ssh is not in; the app gets this environment on top of the session's.
        pairs = [arg for key, value in env.items() if key not in ("HOME", "USER", "TMPDIR", "PATH")
                 for arg in ("--env", f"{key}={value}")]
        subprocess.run(["open", "-n", *([] if opts.activate else ["-g"]), "--stdout", log_path, "--stderr", log_path,
                        *pairs, APP], check=True, timeout=60)
        pid = wait(lambda: next((p for p, _, cmd in bench_memory.process_table() if bench_memory.is_binary(cmd, BINARY)), None), 60)
        if pid is None:
            return None
        app = Launched(pid)
    else:
        if opts.activate:
            env["CMUX_NEXT_NO_ACTIVATE"] = None  # bench_launch: not its default no-activate launch

        def started(process):
            global app
            app = process
        # One launch path (bench_launch.py): socket in the state folder, bench env, the reason when it does not come up.
        try:
            app, SOCKET = launch_app(APP, env, log_path, timeout=120, on_start=started)
        except LaunchError:
            return False
        return True
    return wait(lambda: os.path.exists(SOCKET) and (rpc("debug.windows") or {}).get("windows"), 120)


def quit_app():
    global app
    if app is None:
        return
    rpc("action.run", {"action": "quitEndSessions"}, timeout=10)
    try:
        app.wait(timeout=20)
    except subprocess.TimeoutExpired:
        os.kill(app.pid, signal.SIGKILL)
    subprocess.run([CLI, "server", "stop", "--session", f"cmux-app-{TAG}", "--end-terminals"],
                   env={k: v for k, v in os.environ.items() if not k.startswith("CMUX_")}, capture_output=True, timeout=30)
    bench_memory.end_bundle(APP)
    if os.path.exists(SOCKET):
        os.remove(SOCKET)
    app = None


def run_mode(mode):
    if os.path.exists(SOCKET):
        os.remove(SOCKET)
    if not launch(mode, tempfile.mkdtemp(prefix=f"agent-engine-{mode}-")):
        return {"error": "the tagged app did not come up"}
    in_tree_problem = in_tree_mode.mismatch("off", in_tree_mode.read(rpc))
    if in_tree_problem:
        return {"error": in_tree_problem}
    # sleep-ok: benchmark protocol, the fixed --settle s idle before each memory sample so runs compare
    time.sleep(opts.settle)
    result = {"baseline": memory("baseline", 0)}
    first = open_chat()
    result["first_chat"] = first
    print(mode, "first chat", json.dumps(first), flush=True)
    # sleep-ok: benchmark protocol, the fixed --settle s idle before each memory sample so runs compare
    time.sleep(opts.settle)
    result["one_chat"] = memory("one chat", 1)
    result["session"] = open_session()
    result["focus"] = focus_probe()
    result["shots"] = screen_shots(mode)
    result["cadence"] = cadence()
    result["typing"] = typing()
    print(mode, "typing", json.dumps({k: result["typing"].get(k) for k in ("keys", "to_listener", "to_before_input", "to_edited", "to_work", "to_frame", "to_paint", "native_posts")}), flush=True)
    print(mode, "cadence", json.dumps(result["cadence"]), flush=True)
    if opts.rate_arms:
        result["rate_arms"] = rate_arms(mode)
    result["seed"] = pane("seed_rows", count=opts.rows, timeout=60)
    page_settled(f"the seeded {opts.rows}-row transcript")
    pane("fling", seconds=3, wait=True, timeout=60)  # warms the transcript's layout, not reported
    result["flings"] = [measured_fling(result["seed"]) for _ in range(opts.flings)]
    result["measurement_complete"] = flings_complete(result["flings"], opts.flings)
    if opts.ticks > 0:
        result["ticks"] = [scroll_ticks(rows) for rows in (opts.tick_small_rows, opts.rows)]
        ticks_complete = all(t[kind].get("complete") for t in result["ticks"] for kind in ("trackpad", "wheel"))
        result["measurement_complete"] = result["measurement_complete"] and ticks_complete
    more = [open_chat() for _ in range(opts.chats - 1)]
    result["more_chats"] = more
    # sleep-ok: benchmark protocol, the fixed --settle s idle before each memory sample so runs compare
    time.sleep(opts.settle)
    result[f"chats_{opts.chats}"] = memory(f"{opts.chats} chats", opts.chats)
    base, one, many = (result[k]["total_footprint_mb"] for k in ("baseline", "one_chat", f"chats_{opts.chats}"))
    result["summary"] = {
        "engine": first.get("engine"), "engines_seen": sorted({c.get("engine") for c in [first] + more if c.get("engine")}),
        "first_content_ms": first.get("content_ms"), "first_interactive_ms": first.get("interactive_ms"),
        "next_content_ms_median": median(c.get("content_ms") for c in more),
        "next_interactive_ms_median": median(c.get("interactive_ms") for c in more),
        "first_chat_mb": round(one - base, 1), f"chats_{opts.chats}_mb": round(many - base, 1),
        "per_more_chat_mb": round((many - one) / max(1, opts.chats - 1), 1),
        "typing_to_frame": result["typing"].get("to_frame"), "typing_to_paint": result["typing"].get("to_paint"),
        "typing_to_listener": result["typing"].get("to_listener"), "typing_to_work": result["typing"].get("to_work"),
        "typing_to_before_input": result["typing"].get("to_before_input"), "typing_to_edited": result["typing"].get("to_edited"),
        "session_composer_ms": result["session"].get("composer_ms"),
        "typing_keys": result["typing"].get("keys"), "focus": result["focus"],
        "frame_interval": (result.get("cadence") or {}).get("frames"),
        "rate_arms": {arm: {"full_rate": a.get("full_rate"), "frame_interval": (a.get("cadence") or {}).get("frames"),
                            "typing_to_frame": a["typing"].get("to_frame"), "typing_to_work": a["typing"].get("to_work")}
                      for arm, a in (result.get("rate_arms") or {}).items()},
        "fling_dropped_frames": [f.get("dropped_frames") for f in result["flings"]],
        "fling_p95_ms": [f.get("p95_ms") for f in result["flings"]],
        "ticks": [{"rows": t["rows"], **{kind: {key: (t.get(kind) or {}).get(key) for key in
                   ("complete", "frames", "work", "work_over_8ms", "notch_events", "js_writes", "js_write_max_px")}
                   for kind in ("trackpad", "wheel")}} for t in result.get("ticks", [])],
    }
    return result


def main():
    results = {"tag": TAG, "host": os.uname().nodename, "cpus": os.cpu_count(), "modes": {},
               "requested_rows": opts.rows, "requested_fling_seconds": opts.fling_seconds, "target_hz": opts.target_hz}
    for mode in opts.modes.split(","):
        try:
            results["modes"][mode] = run_mode(mode)
        finally:
            quit_app()
        time.sleep(3)  # test harness: the last mode's processes leave
    print("\nSUMMARY", json.dumps({m: r.get("summary", r) for m, r in results["modes"].items()}, indent=1), flush=True)
    results["measurement_complete"] = all(r.get("measurement_complete") is True for r in results["modes"].values())
    if opts.json:
        os.makedirs(os.path.dirname(os.path.abspath(opts.json)), exist_ok=True)
        json.dump(results, open(opts.json, "w"), indent=1)
    return results["measurement_complete"] and all("summary" in r for r in results["modes"].values())


ok = False
try:
    ok = main()
finally:
    quit_app()
sys.exit(0 if ok else 1)
