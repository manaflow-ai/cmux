#!/usr/bin/env python3
"""Finder-style file drag across cmux NEXT with N panes: main-thread stalls, frame times, and a main-thread
`sample` profile during the drag. Lane drag-drop-pane-lag (Leo 2026-11-29: "the attachments when i drag and drop
from finder down to cmux it causes a bunch of lag when i have multiple panes open").

Run through scripts/measure/drag-lag.sh (it builds the arms and compiles the drag helper). By hand:
  drag-lag.py --app "cmux DEV <tag>.app" --helper DRAG_SWEEP --scripts CMUX_REPO/scripts/cmux-next [--layouts n1,n4,n6,n8,mixed,c1,c4,c6,c8]
                    [--runs 5] [--sweep-s 3] [--out DIR] [--video] [--hover-control]
Launches the app (isolated env, own socket, test window frame), builds each layout, then per run: clears debug.hangs,
starts debug.frames/main_cpu, runs drag-sweep (zigzag over the whole window, ends over its own window: no drop),
reads them back. One `sample` per layout spans all runs. Kills only the app it launched.

Attachment drops into the chat composer (Leo 2026-11-29: "i wonder if similar things happen with drag and drop
attachments. i feel like they do."): layouts c1, c4, c6 and c8 are n1/n4/n6/n8 with an agent chat opened in the focused
pane, and their drag dwells over that chat's composer (the bottom band of its pane, read from debug.layers) instead
of sweeping the whole window, so every move is a dragover the composer page answers. Each run also reads the chat
page's process CPU (debug.agent_pane pid: WebContent, or the Chromium renderer) across the sweep, since a page's
dragover work never shows on the app's main thread.
"""
import argparse, ast, json, os, statistics, subprocess, sys, tempfile, threading, time

p = argparse.ArgumentParser()
p.add_argument("--app", required=True)
p.add_argument("--scripts", required=True, help="cmux repo scripts/cmux-next (bench_launch, state_wait, anim-perf)")
p.add_argument("--helper", required=True, help="drag-lag-sweep.swift, compiled")
p.add_argument("--layouts", default="n1,n4,n6,n8,mixed,c1,c4,c6,c8")
p.add_argument("--runs", type=int, default=5)
p.add_argument("--sweep-s", type=float, default=3.0)
p.add_argument("--file", default="")
p.add_argument("--out", required=True)
p.add_argument("--video", action="store_true", help="screen-record the first drag sweep of the last layout")
p.add_argument("--hover-control", action="store_true", help="also run the same path with plain mouse moves")
p.add_argument("--no-sample", action="store_true")
o = p.parse_args()
sys.path.insert(0, o.scripts)
from bench_launch import LaunchError, launch_app  # noqa: E402
from state_wait import wait_stable, StateWaitTimeout  # noqa: E402
sys.path.append(os.path.join(os.path.dirname(os.path.abspath(__file__)), '../cmux-next'))
try:
    from safe_log import safe_print  # noqa: E402  (a line in a cleanup path never skips the kill)
except ImportError:  # a copy of this script outside scripts/: the same helper (scripts/cmux-next/safe_log.py)
    def safe_print(*args, **kwargs):
        try:
            print(*args, **kwargs)
        except (BrokenPipeError, OSError, ValueError):
            pass

# main_thread_hot + IDLE from anim-perf-terminal.py (that file parses args at import).
_src = open(os.path.join(o.scripts, "anim-perf-terminal.py")).read()
_ns = {}
for node in ast.parse(_src).body:
    if (isinstance(node, ast.FunctionDef) and node.name == "main_thread_hot") or \
       (isinstance(node, ast.Assign) and any(getattr(t, "id", "") == "IDLE" for t in node.targets)):
        exec(compile(ast.Module([node], []), "anim-perf", "exec"), _ns)
main_thread_hot = _ns["main_thread_hot"]

os.makedirs(o.out, exist_ok=True)
APP = os.path.abspath(o.app.rstrip("/"))
WINDOW = (80, 80, 1600, 1000)
SCRATCH = tempfile.mkdtemp(prefix="ddlag-")
open(os.path.join(SCRATCH, "ghostty"), "w").close()
CONFIG = os.path.join(SCRATCH, "cmux.json"); open(CONFIG, "w").write("{}\n")
FILE = o.file or os.path.join(SCRATCH, "Screenshot drag test.png")
if not o.file:
    subprocess.run(["/usr/sbin/screencapture", "-x", "-R0,0,64,64", FILE], capture_output=True)
    if not os.path.exists(FILE):
        open(FILE, "wb").write(b"\x89PNG\r\n\x1a\n" + b"\0" * 1024)
SOCKET = None


def rpc(method, params=None, timeout=30):
    import socket
    try:
        c = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM); c.settimeout(timeout); c.connect(SOCKET)
        c.sendall((json.dumps({"id": 1, "method": method, "params": params or {}}) + "\n").encode())
        buf = b""
        while not buf.endswith(b"\n"):
            chunk = c.recv(1 << 22)
            if not chunk:
                break
            buf += chunk
        c.close()
        r = json.loads(buf)
        return r.get("result") if r.get("ok") else {"error": r.get("error")}
    except (OSError, ValueError) as e:
        return {"error": str(e)}


def topology():
    return (rpc("snapshot.get") or {}).get("topology") or {}


def settled(what, timeout=10.0):
    try:
        wait_stable(topology, what, timeout=timeout, interval=0.05, reads=4)
    except StateWaitTimeout:
        print(f"  (warning: {what} never settled)", flush=True)


def action(name, args=None, settle=0.8):
    r = rpc("action.run", {"action": name, "args": args or {}, "focus": True, "origin": "script"}, timeout=60)
    if isinstance(r, dict) and r.get("error"):
        print(f"  action {name}: {r['error']}", flush=True)
    settled(f"after {name}", timeout=max(5.0, settle * 10))
    return r


def shown_panes():
    t = topology(); ws = (t.get("focus") or {}).get("workspace")
    for w in t.get("workspaces") or []:
        if w.get("id") == ws:
            return [p for s in w.get("screens") or [] for p in s.get("panes") or []]
    return []


def pane_kinds():
    out = []
    for pn in shown_panes():
        tabs = pn.get("tabs") or pn.get("surfaces") or []
        sel = next((t for t in tabs if t.get("selected") or t.get("active")), tabs[0] if tabs else {})
        out.append(sel.get("kind") or sel.get("type") or "?")
    return out


CHAT = {"pane": None, "pid": None, "rect": None, "engine": None, "pid_error": None}


def focused_pane_key():
    f = rpc("debug.focus") or {}
    keys = []

    def walk(v):
        if isinstance(v, dict):
            for k, x in v.items():
                if k == "pane" and isinstance(x, str):
                    keys.append(x)
                walk(x)
        elif isinstance(v, list):
            for x in v:
                walk(x)
    walk(f)
    return keys[0] if keys else None


def chat_rect(pane):
    """The chat pane's frame in CGEvent space (global, top-left origin), from debug.layers' rings."""
    for w in (rpc("debug.layers") or {}).get("windows") or []:
        wx, wy, _, _ = w.get("frame") or (0, 0, 0, 0)
        sx, sy, sw, sh = w.get("screen_frame") or (0, 0, 0, 0)
        for plane in w.get("planes") or []:
            for ring in plane.get("rings") or []:
                if pane and ring.get("pane") != pane:
                    continue
                fx, fy, fw, fh = ring.get("frame_in_window") or (0, 0, 0, 0)
                top = (sy + sh) - (wy + fy + fh)
                return (wx + fx, top, fw, fh)
    return None


def open_chat():
    pane = focused_pane_key()
    r = rpc("action.run", {"action": "palette.newAgentChat", "focus": True, "origin": "script",
                           **({"target": f"pane:{pane}"} if pane else {})}, timeout=60)
    if isinstance(r, dict) and r.get("error"):
        print(f"  action palette.newAgentChat: {r['error']}", flush=True)
    settled("after newAgentChat", timeout=20)
    got = {}
    for _ in range(60):  # bounded (30 s): the chat page has a process once it loads
        got = rpc("debug.agent_pane", {"action": "pid"}, timeout=40) or {}
        if isinstance(got, dict) and got.get("pid"):
            break
        time.sleep(0.5)  # sleep-ok: bounded poll for the chat page's process
    engine = (rpc("debug.agent_pane", {"action": "engine"}, timeout=40) or {}).get("engine")
    time.sleep(2)  # sleep-ok: the composer finishes its first layout before measuring
    pane = got.get("pane") or focused_pane_key() or pane
    pid = int(got["pid"]) if got.get("pid") else None
    CHAT.update(pane=pane, pid=pid, rect=chat_rect(pane), engine=engine, pid_error=got.get("error"))
    print(f"  chat pane {pane} engine {engine} page pid {pid} rect {CHAT['rect']} {got.get('error') or ''}", flush=True)


CHAT_LAYOUTS = ("c1", "c4", "c6", "c8")


def build(layout):
    action("workspace.newAtBottom", settle=1.5)
    if layout in CHAT_LAYOUTS:
        build_grid("n" + layout[1:])
        open_chat()
        return
    build_grid(layout)


def build_grid(layout):
    if layout == "n1":
        return
    if layout in ("n4", "n6", "n8"):
        for v in ("splitRight", "splitDown", "focusLeft", "splitDown"):
            action(v)
        if layout == "n6":  # the 2x2 grid, then splits down to 6 panes (a Finder drag at 1 vs 6 panes)
            n = 0
            while len(shown_panes()) < 6 and n < 6:
                action("splitDown"); n += 1
        if layout == "n8":
            for _ in range(4):
                action("splitRight"); action("focusRight")
                if len(shown_panes()) >= 8:
                    break
            n = 0
            while len(shown_panes()) < 8 and n < 8:
                action("splitDown"); n += 1
        return
    if layout == "mixed":  # terminal | browser / terminal | agent chat / terminal  (6 panes)
        action("splitBrowserRight", settle=1.5)
        action("splitDown"); action("focusLeft"); action("splitDown")
        action("splitRight"); action("newAgentChat", settle=2.0)
        action("focusLeft"); action("splitBrowserRight", settle=1.5)
        time.sleep(3)  # sleep-ok: browser and chat pages finish their first load before measuring


def composer_path():
    """A zigzag over the composer band (the bottom 140 pt of the chat pane), 6 passes."""
    x, y, w, h = CHAT["rect"] or WINDOW  # no ring read: the window's bottom band
    bottom = y + h
    pts = []
    for i in range(6):
        yy = bottom - 110 + 80 * (i % 3) / 2
        xs = (x + 30, x + w - 30) if i % 2 == 0 else (x + w - 30, x + 30)
        pts += [(xs[0], yy), (xs[1], yy)]
    return ";".join(f"{a:.0f},{b:.0f}" for a, b in pts)


def sweep_path():
    if LAYOUT[0] in CHAT_LAYOUTS:
        return composer_path()
    x, y, w, h = WINDOW
    rows = 5
    pts = []
    for i in range(rows):
        yy = y + 60 + (h - 120) * i / (rows - 1)
        xs = (x + 40, x + w - 40) if i % 2 == 0 else (x + w - 40, x + 40)
        pts += [(xs[0], yy), (xs[1], yy)]
    return ";".join(f"{a:.0f},{b:.0f}" for a, b in pts)


def run_helper(hover=False):
    cmd = [o.helper, "--file", FILE, "--start", "30,300", "--path", sweep_path(), "--duration", str(o.sweep_s)]
    if hover:
        cmd.append("--hover")
    r = subprocess.run(cmd, capture_output=True, text=True, timeout=o.sweep_s + 30)
    try:
        return json.loads(r.stdout.strip().splitlines()[-1])
    except (ValueError, IndexError):
        return {"ok": False, "error": (r.stdout + r.stderr)[-300:]}


LAYOUT = [""]


def cpu_s(pid):
    """A process's CPU seconds so far (ps cputime), or None."""
    if not pid:
        return None
    r = subprocess.run(["/bin/ps", "-o", "cputime=", "-p", str(pid)], capture_output=True, text=True)
    t = r.stdout.strip()
    if not t:
        return None
    parts = [float(v) for v in t.replace("-", ":").split(":")]
    secs = 0.0
    for v in parts:
        secs = secs * 60 + v
    return secs


def measure(hover=False):
    page0 = cpu_s(CHAT["pid"])
    rpc("debug.hangs", {"clear": True}); rpc("debug.frames", {"action": "start"}); rpc("debug.main_cpu", {"action": "start"})
    time.sleep(0.1)  # sleep-ok: frames at rest before the sweep
    t0 = time.monotonic(); helper = run_helper(hover); wall = time.monotonic() - t0
    page1 = cpu_s(CHAT["pid"])
    cpu = rpc("debug.main_cpu", {"action": "stop"}) or {}
    fr = rpc("debug.frames", {"action": "stop"}) or {}
    hg = rpc("debug.hangs") or {}
    recs = hg.get("records") or []
    durs = sorted([r.get("duration_ms") or r.get("ms") or 0 for r in recs], reverse=True)
    moves = helper.get("posted") or 0
    return {"helper": helper, "wall_s": round(wall, 2), "moves": moves,
            "page_cpu_ms": None if page0 is None or page1 is None else round((page1 - page0) * 1000, 1),
            "stall_ms_per_move": round((hg.get("total_ms") or 0) / moves, 3) if moves else None,
            "main_ms_per_move": round((cpu.get("main_ms_total") or 0) / moves, 3) if moves else None,
            "frames": fr.get("frames"), "frame_p50": fr.get("p50_ms"), "frame_p95": fr.get("p95_ms"), "frame_max": fr.get("max_ms"),
            "dropped": fr.get("missed"), "frames_over_8_33": fr.get("over_8_33_ms"),
            "main_ms_total": cpu.get("main_ms_total"), "main_ms_p95": cpu.get("main_ms_p95"), "main_ms_max": cpu.get("main_ms_max"),
            "hang_count": hg.get("count"), "hang_max_ms": hg.get("max_ms"), "hang_total_ms": hg.get("total_ms"),
            "gap_max_ms": hg.get("max_gap_ms"), "gaps_over_8_3": hg.get("frames_over_8_3ms"),
            "long_frames": hg.get("long_frames"), "long_frame_max_ms": hg.get("long_frame_max_ms"),
            "stalls_over_16": sum(1 for d in durs if d > 16), "stalls_over_50": sum(1 for d in durs if d > 50),
            "top_stall_records": recs[:0] if not recs else sorted(recs, key=lambda r: -(r.get("duration_ms") or 0))[:3],
            "frames_err": fr.get("error"), "cpu_err": cpu.get("error")}


def fmt(v):
    return "-" if v is None else (f"{v:.1f}" if isinstance(v, float) else str(v))


def main():
    global SOCKET
    env = {"HOME": os.environ["HOME"], "USER": os.environ.get("USER", ""), "TMPDIR": os.environ.get("TMPDIR", "/tmp"),
           "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "CMUX_NEXT_SOCKET_MODE": "automation", "CMUX_NEXT_CONFIG_FILE": CONFIG,
           "CMUX_NEXT_GHOSTTY_CONFIG": os.path.join(SCRATCH, "ghostty"),
           "CMUX_NEXT_TEST_WINDOW_FRAME": ",".join(str(v) for v in WINDOW),
           "CMUX_NEXT_CHIEF_ISOLATED": "1", "CMUX_NEXT_CHIEF_HOME": os.path.join(SCRATCH, "chief")}
    app, SOCKET = launch_app(APP, env, os.path.join(o.out, "app.log"), timeout=120)
    safe_print(f"launched pid {app.pid}; load {os.getloadavg()}; file {FILE}", flush=True)
    results = {}
    try:
        settled("launch", timeout=30)
        for layout in o.layouts.split(","):
            LAYOUT[0] = layout
            CHAT.update(pane=None, pid=None, rect=None, engine=None, pid_error=None)
            build(layout)
            kinds = pane_kinds()
            safe_print(f"== {layout}: {len(kinds)} panes {kinds}", flush=True)
            sampler = None
            spath = os.path.join(o.out, f"sample-{layout}.txt")
            if not o.no_sample:
                secs = int(o.runs * (o.sweep_s + 1.6)) + 2
                sampler = subprocess.Popen(["/usr/bin/sample", str(app.pid), str(secs), "1", "-mayDie", "-file", spath],
                                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                time.sleep(1.0)  # sleep-ok: sample attaches
            rows = []
            for i in range(o.runs):
                rec = None
                if o.video and i == 0 and layout == o.layouts.split(",")[-1]:
                    vpath = os.path.join(o.out, f"sweep-{layout}.mov")
                    rec = subprocess.Popen(["/usr/sbin/screencapture", "-v", "-V", str(int(o.sweep_s + 3)), "-x", vpath],
                                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                    time.sleep(0.5)  # sleep-ok: recorder starts
                r = measure(); rows.append(r)
                if rec:
                    rec.wait(timeout=60); safe_print(f"  video {vpath}", flush=True)
                safe_print(f"  drag run {i+1}: frame p50 {fmt(r['frame_p50'])} p95 {fmt(r['frame_p95'])} max {fmt(r['frame_max'])} "
                           f"dropped {r['dropped']}  main total {fmt(r['main_ms_total'])} max {fmt(r['main_ms_max'])}  "
                           f"stalls {r['hang_count']} (>16 {r['stalls_over_16']}, >50 {r['stalls_over_50']}) worst {fmt(r['hang_max_ms'])} "
                           f"gap max {fmt(r['gap_max_ms'])}  per move: main {fmt(r['main_ms_per_move'])} stall {fmt(r['stall_ms_per_move'])} "
                           f"page cpu {fmt(r['page_cpu_ms'])}  helper {r['helper'].get('ok')} {r['helper'].get('error','')}", flush=True)
            if sampler:
                sampler.wait(timeout=120)
                if os.path.exists(spath):
                    safe_print(f"  sample {spath}: main thread hot paths", flush=True)
                    for line in main_thread_hot(open(spath, errors="replace").read()):
                        safe_print("   " + line, flush=True)
            ctrl = []
            if o.hover_control:
                for i in range(min(2, o.runs)):
                    r = measure(hover=True); ctrl.append(r)
                    safe_print(f"  hover run {i+1}: frame p95 {fmt(r['frame_p95'])} max {fmt(r['frame_max'])} main total "
                               f"{fmt(r['main_ms_total'])}  stalls {r['hang_count']} worst {fmt(r['hang_max_ms'])}", flush=True)
            results[layout] = {"panes": kinds, "drag": rows, "hover": ctrl,
                               "chat": dict(CHAT) if CHAT["pid"] or CHAT["pane"] else None}
    finally:
        json.dump({"load": os.getloadavg(), "results": results}, open(os.path.join(o.out, "results.json"), "w"), indent=1)
        if app.poll() is None:
            app.terminate()
            try:
                app.wait(timeout=20)
            except subprocess.TimeoutExpired:
                app.kill()
    safe_print(f"results {os.path.join(o.out, 'results.json')}", flush=True)


main()
