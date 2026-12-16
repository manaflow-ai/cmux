#!/usr/bin/env python3
"""Hidden-sidebar title bar reveal along a fixed pointer path, recorded (cmux#60461, Leo 2026-11-27: "if you've
revealed those leftmost buttons, they should stay until you move out of the top tab area / and maybe the hoverable
situatoin would be like... should only be around the sidebar toggle + maybe its constituent padding?").

  python3 -I scripts/cmux-next/titlebar-hover-reveal.py --app APP --tag TAG --arm NAME --out DIR

Launches the tagged DEBUG app (scratch config), reads where the open toolbar band sits (sidebar shown), hides the
sidebar, then walks the pointer: content, the gap after the traffic lights, the toggle, Back, Forward, the middle and
far right of the tab bar, down into the content, up to Back from below (at rest), the toggle. At each stop it dwells
0.7 s and prints one TRH-STEP line from `debug.pane_chrome` (pointer inside, revealed, band presence, button alphas).

The pointer: real mouse-moved events along each leg (pointer-probe.swift `path`) when this session may post them (the
cursor arrives); else CuaDriver's `move_cursor` (desktop scope, foreground delivery, through the recording's own
`cua-driver mcp` session) warps the real cursor there and `debug.mouse hover` gives the tracking areas the entered and
exited events a real move would. The mode prints as TRH-MODE. Every stop reads the cursor back (`where`); a run whose
cursor never lands fails with TRH-FAIL instead of recording a walk the app never saw: HoverRevealProbe re-reads the
real cursor whenever its region's frame changes (the sticky reveal grows it), so a synthetic hover over a cursor left
elsewhere reads as "outside" a moment later (step e6593cccbd30b9f99bce2a04: the `cua-driver call` CLI found no daemon
under the step's HOME, the cursor sat at 10,10, and every row of both arms read pointer_inside=False). The display is recorded through CuaDriver (tab_switch_capture.CuaSession) into DIR/recording.mp4 when it
can; TRH-VIDEO names it. Quits the app with its own quit; signals only the PID it started.
"""
import argparse, json, os, plistlib, socket, subprocess, sys, tempfile, time
sys.path.append(os.path.join(os.path.dirname(os.path.abspath(__file__)), '.'))
try:
    from safe_log import safe_print  # noqa: E402  (a line in a cleanup path never skips the kill)
except ImportError:  # a copy of this script outside scripts/: the same helper (scripts/cmux-next/safe_log.py)
    def safe_print(*args, **kwargs):
        try:
            print(*args, **kwargs)
        except (BrokenPipeError, OSError, ValueError):
            pass

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

p = argparse.ArgumentParser()
p.add_argument("--app", required=True)
p.add_argument("--tag", required=True)
p.add_argument("--arm", required=True)
p.add_argument("--out", required=True)
p.add_argument("--probe", required=True, help="the built pointer-probe binary")
o = p.parse_args()
SOCK = f"/tmp/cmux-debug-{o.tag}.sock"
FRAME = (40, 40, 1100, 760)


def rpc(method, params=None, timeout=30):
    c = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    c.settimeout(timeout)
    c.connect(SOCK)
    c.sendall((json.dumps({"id": 1, "method": method, "params": params or {}}) + "\n").encode())
    buf = b""
    while not buf.endswith(b"\n"):
        chunk = c.recv(1 << 20)
        if not chunk:
            break
        buf += chunk
    c.close()
    r = json.loads(buf or b"{}")
    return r.get("result") if r.get("ok") else {"error": r.get("error")}


def wait(check, seconds, step=0.2):
    end = time.monotonic() + seconds
    while time.monotonic() < end:  # bounded wait on the app's state
        try:
            v = check()
        except OSError:
            v = None
        if v:
            return v
        time.sleep(step)
    return None


def chrome():
    w = ((rpc("debug.pane_chrome") or {}).get("windows") or [{}])[0]
    return w.get("window_controls") or {}, w.get("titlebar_buttons") or {}


def probe(*args):
    r = subprocess.run([o.probe, *map(str, args)], capture_output=True, text=True, timeout=30)
    return r.stdout.strip()


def where():
    """The real cursor, global top-left points, or None."""
    try:
        x, y = (float(v) for v in probe("where").split()[:2])
    except ValueError:
        return None
    return x, y


def landed(target, tolerance=2.0):
    at = where()
    return at is not None and abs(at[0] - target[0]) < tolerance and abs(at[1] - target[1]) < tolerance, at


APP = o.app.rstrip("/")
with open(os.path.join(APP, "Contents/Info.plist"), "rb") as f:
    BIN = os.path.join(APP, "Contents/MacOS", plistlib.load(f)["CFBundleExecutable"])
cfg = os.path.join(tempfile.mkdtemp(prefix=f"trh-{o.tag}-"), "cmux.json")
with open(cfg, "w") as f:
    f.write("{}\n")
if os.path.exists(SOCK):
    os.unlink(SOCK)
os.makedirs(o.out, exist_ok=True)
app = subprocess.Popen([BIN], env={
    "HOME": os.environ["HOME"], "USER": os.environ.get("USER", ""), "TMPDIR": os.environ.get("TMPDIR", "/tmp"),
    "PATH": "/usr/bin:/bin", "CMUX_NEXT_SOCKET_MODE": "automation", "CMUX_NEXT_CONFIG_FILE": cfg,
    "CMUX_NEXT_TEST_WINDOW_FRAME": ",".join(map(str, FRAME))},
    stdout=open(os.path.join(o.out, "app.log"), "w"), stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL)
session = None
try:
    wait(lambda: os.path.exists(SOCK) and "error" not in (rpc("debug.focus") or {"error": 1}), 180)
    if not (rpc("debug.focus") or {}).get("windows"):
        rpc("action.run", {"action": "newWindow", "origin": "script"})
    wait(lambda: (rpc("debug.focus") or {}).get("windows"), 60)
    time.sleep(2)
    # A scratch HOME is a first run: "Make cmux Yours" opens as its own window over the main one, and the CG window
    # list put it first, so 7b32f9af (2026-11-28) walked the onboarding window's coordinates and every step
    # read pointer_inside=False in both arms. Close it, and find the main window by its number below.
    rpc("debug.onboarding", {"action": "close"})

    def shown_windows():
        listing = rpc("debug.window_list") or {}
        return [w for w in listing.get("windows") or [] if w.get("visible", True)]

    wait(lambda: all(w.get("kind") == "main" for w in shown_windows()), 10)
    shown = shown_windows()
    safe_print(f"TRH-WINDOWS {o.arm} " + " ".join(f"{w.get('id')}:{w.get('kind')}" for w in shown), flush=True)
    main = next((w for w in shown if w.get("kind") == "main"), None)
    if main is None:
        raise SystemExit(f"TRH-FAIL {o.arm} no main window in debug.window_list")
    # The open band's place: with the sidebar shown it is fully present, where the hover opens it over a hidden one.
    controls, _ = chrome()
    if controls.get("sidebar_hidden"):
        rpc("action.run", {"action": "toggleSidebar", "origin": "script"})
        wait(lambda: not chrome()[0].get("sidebar_hidden") and chrome()[0].get("band_presence", 0) >= 1, 10)
    controls, _ = chrome()
    bx, by, bw, bh = controls["band_frame"]
    # The main window where it really is (the test frame is a request: a fleet Mac put a 1100x760 ask at 410,93, 1100x720).
    # The probe lists window number, top-left x, y, width, height; debug.window_list's id is that number.
    wx = wy = ww = wh = None
    for line in probe("windows", app.pid).splitlines():
        fields = line.split()
        if len(fields) >= 5 and fields[0].isdigit() and int(fields[0]) == int(main.get("id") or -1):
            wx, wy, ww, wh = (float(v) for v in fields[1:5])
    if wx is None:
        raise SystemExit(f"TRH-FAIL {o.arm} main window {main.get('id')} is not in the on-screen window list")
    # Park the cursor in the content before hiding: the walk ends on the toggle, so the next arm's window opens under
    # a cursor already in the band, and the sticky reveal (#60461) rightly keeps the band open over the hidden sidebar
    # (step 3162aad4, 2026-11-29: base passed every stop, head failed here with "the sidebar did not hide").
    # One `cua-driver mcp` session moves the cursor and records (the `cua-driver call` CLI looks for its daemon under
    # the step's HOME and finds none: tab_switch_capture.driver_env).
    try:
        from tab_switch_capture import CuaSession
        session = CuaSession()
        session.open()
    except Exception as error:  # noqa: BLE001 - posted moves still work without it
        safe_print(f"TRH-CUA {o.arm} none ({error})", flush=True)
        session = None
    scale = 2.0
    if session is not None:
        try:
            scale = float(session.tool("get_screen_size", {}).get("scale_factor") or 2.0)
        except Exception as error:  # noqa: BLE001
            safe_print(f"TRH-CUA {o.arm} get_screen_size failed ({error})", flush=True)

    def cua_move(tx, ty):
        session.tool("move_cursor", {"scope": "desktop", "delivery_mode": "foreground",
                                     "x": round(tx * scale), "y": round(ty * scale)})

    # Posted moves do not move the real cursor on every fleet Mac (step 94b07382, cmux9s, 2026-11-30: base read
    # "posted move: cursor at (10.0, 10.0)", and head's park left the cursor on the toggle at window (105, 21)),
    # so the park falls back to the CuaDriver warp plus the debug hover, as the walk below does.
    park = (wx + ww / 2, wy + min(320, wh / 2))
    probe("move", *park)
    time.sleep(0.3)
    if not landed(park)[0] and session is not None:
        try:
            cua_move(*park)
        except Exception as error:  # noqa: BLE001 - the hide check below names where the cursor is
            safe_print(f"TRH-CUA {o.arm} park move_cursor failed ({error})", flush=True)
        rpc("debug.mouse", {"action": "hover", "x": ww / 2, "y": min(320, wh / 2)})
        time.sleep(0.3)
    rpc("action.run", {"action": "toggleSidebar", "origin": "script"})
    if not wait(lambda: chrome()[0].get("sidebar_hidden") and chrome()[0].get("band_presence", 1) == 0, 10):
        c = chrome()[0]
        raise SystemExit(f"titlebar-hover-reveal: the sidebar did not hide (sidebar_hidden={c.get('sidebar_hidden')} "
                         f"band_presence={c.get('band_presence')} cursor={where()})")
    row_y = wh - (by + bh / 2)  # window-local, from the top
    safe_print(f"TRH-BAND {o.arm} open_band_frame={[bx, by, bw, bh]} row_y={row_y} window={[wx, wy, ww, wh]}", flush=True)
    toggle, back, forward = bx + bw / 6, bx + bw / 2, bx + bw * 5 / 6
    content_x, content_y = ww / 2, min(320, wh / 2)
    path = [("content", content_x, content_y), ("lights_gap", bx - 4, row_y), ("toggle", toggle, row_y),
            ("back", back, row_y), ("forward", forward, row_y), ("tab_mid", ww / 2, row_y),
            ("tab_right", ww - 40, row_y), ("content_below", ww - 40, content_y),
            ("below_back", back, content_y), ("back_from_below", back, row_y), ("toggle_again", toggle, row_y)]

    def screen(x, y):
        return wx + x, wy + y

    # Real moves when posting works: the cursor arrives where the event put it. Else the CuaDriver warp, read back.
    # Test posting with a point away from where the cursor sits: the park above already put it on `start`, so a posted
    # move to `start` "landed" without moving anything, the walk took real-events mode, and every later posted path
    # left the cursor parked (step 93b89aef, 2026-11-30: head missed 10 of 11 stops at (960, 412)).
    start = screen(content_x, content_y)
    trial = screen(content_x - 80, content_y + 40)
    probe("move", *trial)
    time.sleep(0.2)
    real, at = landed(trial)
    if real:
        probe("move", *start)
        time.sleep(0.2)
        real, at = landed(start)
    warped = False
    why = f"posted move: cursor at {at}"
    if not real and session is not None:
        try:
            cua_move(*start)
            time.sleep(0.2)
            warped, at = landed(start)
            why += f"; cua move_cursor: cursor at {at}"
        except Exception as error:  # noqa: BLE001
            why += f"; cua move_cursor failed ({error})"
    mode = "real-events" if real else "warp+debug-hover" if warped else "none"
    safe_print(f"TRH-MODE {o.arm} {mode} window_at={wx},{wy} scale={scale} target={start} ({why})", flush=True)
    if mode == "none":
        safe_print(f"TRH-FAIL {o.arm} the real cursor cannot be moved here ({why}): the reveal re-reads it, so a walk "
                   "would prove nothing", flush=True)
        raise SystemExit(1)

    if session is not None:
        try:
            session.start(o.out)
        except Exception as error:  # noqa: BLE001 - a run with no recording still prints its steps
            safe_print(f"TRH-VIDEO {o.arm} none ({error})", flush=True)
            session.close()
            session = None
            if not real:
                raise SystemExit(f"TRH-FAIL {o.arm} the CuaDriver session closed ({error})")
    time.sleep(0.5)
    last = (content_x, content_y)
    rows = []
    misses = []
    for name, x, y in path:
        if real:
            (ax, ay), (tx, ty) = screen(*last), screen(x, y)
            probe("path", ax, ay, tx, ty, 24)
        else:
            tx, ty = screen(x, y)
            cua_move(tx, ty)
            rpc("debug.mouse", {"action": "hover", "x": x, "y": y})
        last = (x, y)
        time.sleep(0.7)
        ok, at = landed(screen(x, y))
        if not ok:
            misses.append(name)
            safe_print(f"TRH-FAIL {o.arm} step {name}: cursor at {at}, not {screen(x, y)}", flush=True)
        controls, buttons = chrome()
        row = {"arm": o.arm, "step": name, "x": round(x, 1), "y": round(y, 1), "cursor_ok": ok,
               "pointer_inside": buttons.get("pointer_inside"), "revealed": buttons.get("revealed"),
               "band_presence": round(controls.get("band_presence", -1), 3),
               "toggle_alpha": round(buttons.get("toggle_alpha", -1), 2), "back_alpha": round(buttons.get("back_alpha", -1), 2)}
        rows.append(row)
        safe_print("TRH-STEP " + " ".join(f"{k}={v}" for k, v in row.items()), flush=True)
    with open(os.path.join(o.out, "steps.json"), "w") as f:
        json.dump(rows, f, indent=1)
    if session is not None:
        try:
            safe_print(f"TRH-VIDEO {o.arm} {session.stop(o.out)}", flush=True)
        except Exception as error:  # noqa: BLE001
            safe_print(f"TRH-VIDEO {o.arm} none ({error})", flush=True)
    if misses:
        raise SystemExit(f"TRH-FAIL {o.arm} the cursor missed {len(misses)} stop(s): {' '.join(misses)}")
    # Every build reveals with the pointer on the toggle (the old one and the new one alike): a walk where it never did
    # was not over the title bar, so it proves nothing (7b32f9af read flat in both arms and still exited 0).
    if not any(r["pointer_inside"] for r in rows if r["step"] in ("toggle", "toggle_again")):
        raise SystemExit(f"TRH-FAIL {o.arm} pointer_inside never went true on the toggle: the walk missed the title bar")
finally:
    if session is not None:
        session.close()
    try:
        rpc("action.run", {"action": "quit", "origin": "script"}, timeout=5)
    except OSError:
        pass
    try:
        app.wait(15)
    except subprocess.TimeoutExpired:
        app.terminate()  # the PID this script started
