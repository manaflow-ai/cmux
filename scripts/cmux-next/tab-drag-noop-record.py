#!/usr/bin/env python3
"""Record a tab drag that ends where it started, frame by frame, in an already running DEBUG cmux NEXT app.

Leo, 2026-12-09: "agent chats. when you have it placed at the end among multiple tabs in a pane. you drag it to
the left, then decide against the drag and put it back to the end, an animation kinda plays erroneously. i dont
know if there are other situations like that. it's a weird edge case."

Expected: a drag that ends at its own slot animates nothing beyond the tabs sliding back. No reorder, no ghost
flying elsewhere, no tab regrowing as if new, no jump of +.

  eval "$(scripts/cmux-next/side-instance.sh cli-env warm-a)"
  python3 scripts/cmux-next/tab-drag-noop-record.py --socket "$(scripts/cmux-next/side-instance.sh socket warm-a)" \
      --cli "$(scripts/cmux-next/side-instance.sh path warm-a)/Contents/Resources/bin/cmux" --out DIR \
      [--cases a,b,c_first,c_middle,e,d] [--agent] [--scale 0.25]

Run it on a fleet GUI Mac against a warm slot's side instance (`side-instance.sh socket warm-a` gives SOCK), never
on a person's Mac or a NIGHTLY. It makes a fresh workspace with four tabs in one pane (terminals; with --agent the
last one is an agent chat from `cmux chat --on here`, when that opens one), then for each case records the window
(`debug.new_tab {action: "frame_strip", above: true}`: the window and the panels over it, the drag ghost too)
while it drives the pointer through `debug.mouse` (press, then one drag event per step with press/release false,
then the release), sent paced so the springs run as they do by hand:

  a         the last tab: dragged left past two tabs in the strip, back to its own slot, released
  b         the last tab: left past two tabs, then 80 pt below the strip (the tear-off: the App's drag session takes
            it), back under its slot and up over it, released (a drop on its own place: a cancel)
  c_first   the first tab, the torn-off path of b to the right and back
  c_middle  the second tab, the torn-off path of b to the right and back
  d         the last tab: left past two tabs, torn off, Escape, released
  e         the last tab: straight down past the tear-off and back up onto its slot, released (no reorder first)

Each case records the path's last leg (from its last pause), the release and 1.6 s of landing; the legs before it run
unrecorded first. DIR/<case>/ gets frame-NNN.png, report.json (the recorder's report, the pointer path with times, the strip's
tab frames and order before and after). It changes nothing but the workspace it makes.
"""
import argparse, json, os, socket, subprocess, sys, threading, time

parser = argparse.ArgumentParser()
parser.add_argument("--socket", required=True)
parser.add_argument("--cli", required=True)
parser.add_argument("--out", required=True)
parser.add_argument("--cases", default="a,b,c_first,c_middle,e,d")  # d last: a missed Escape drops the tab elsewhere
parser.add_argument("--capture", default="window_list", help="window_list (works on a parked slot's virtual display) or screencapturekit (white there)")
parser.add_argument("--agent", action="store_true", help="make the last tab an agent chat (cmux chat --on here)")
parser.add_argument("--scale", type=float, default=0.25)  # the app has 15 s to write the frames and judge them
opts = parser.parse_args()
os.makedirs(opts.out, exist_ok=True)
CLI_ENV = dict(os.environ)  # the copy's CLI env: eval "$(side-instance.sh cli-env NAME)" first


def rpc(method, params=None, timeout=60):
    conn = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    conn.settimeout(timeout)
    conn.connect(opts.socket)
    conn.sendall((json.dumps({"id": 1, "method": method, "params": params or {}}) + "\n").encode())
    buf = b""
    while not buf.endswith(b"\n"):
        chunk = conn.recv(1 << 20)
        if not chunk:
            break
        buf += chunk
    conn.close()
    reply = json.loads(buf or b"{}")
    return reply.get("result") if reply.get("ok") else {"error": reply.get("error")}


def cli(*args, timeout=60):
    done = subprocess.run([opts.cli, *args], env=CLI_ENV, capture_output=True, text=True, timeout=timeout)
    return done.returncode, done.stdout, done.stderr


def wait(check, seconds, step=0.2):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:  # bounded wait on the app's state
        value = check()
        if value:
            return value
        time.sleep(step)
    return None


def strip(pane_hint=None):
    """The strip with the most tabs (the workspace made here), its tabs left to right."""
    best = None
    for s in (rpc("debug.tab_drag") or {}).get("strips") or []:
        tabs = sorted(s.get("tabs") or [], key=lambda t: t["frame"][0])
        if best is None or len(tabs) > len(best["tabs"]):
            best = dict(s, tabs=tabs)
    return best


def stable_strip(seconds=10):
    deadline, last, same = time.monotonic() + seconds, None, 0
    while time.monotonic() < deadline:  # bounded wait for the strip to stop moving
        s = strip()
        key = json.dumps(s and [(t.get("id"), t["frame"]) for t in s["tabs"]])
        same = same + 1 if key == last else 1
        last = key
        if same >= 3:
            return s
        time.sleep(0.2)
    return strip()


code, out, err = cli("workspace", "create", "--name", "tab-drag-noop", "--focus", "--json")
value = (json.loads(out or "{}").get("value") or {}) if code == 0 else {}
pane, workspace = value.get("pane_id"), value.get("workspace_id")
print("workspace", workspace, "pane", pane, err.strip()[-200:], flush=True)
if not pane:
    sys.exit(f"workspace create gave no pane: {out[-300:]} {err[-300:]}")
for i in range(3 if opts.agent else 3):
    code, out, err = cli("tab", "create", "terminal", "--pane", pane, "--name", f"term {i + 2}")
    print("terminal", i + 2, code, err.strip()[-200:], flush=True)
agent = None
if opts.agent:
    code, out, err = cli("chat", "--on", "here", "--no-folder", "--no-focus", "--name", "agent last", "--json", timeout=120)
    agent = {"code": code, "out": out[-400:], "err": err[-400:]}
    print("agent chat", agent, flush=True)
rpc("action.run", {"action": "goToWorkspace", "args": {"workspace": workspace}, "origin": "script"})
s0 = stable_strip(15)
print("tabs", [(t.get("label"), t["frame"]) for t in (s0 or {}).get("tabs", [])], flush=True)
if not s0 or len(s0["tabs"]) < 4:
    sys.exit("fewer than four tabs in the strip")


def center(t, dx=0.5):
    f = t["frame"]
    return (f[0] + f[2] * dx, f[1] + f[3] / 2)


def ramp(a, b, steps):
    return [(a[0] + (b[0] - a[0]) * i / steps, a[1] + (b[1] - a[1]) * i / steps) for i in range(1, steps + 1)]


def path_for(case, tabs):
    n = len(tabs)
    below = 80 + tabs[0]["frame"][3] / 2
    def tear(i, j):
        a, b = center(tabs[i]), center(tabs[j])
        low_b, low_a = (b[0], b[1] + below), (a[0], a[1] + below)
        return a, ramp(a, b, 14) + [None] + ramp(b, low_b, 8) + ramp(low_b, low_a, 14) + [None] + ramp(low_a, a, 8) + [None]
    if case == "a":
        a, b = center(tabs[n - 1]), center(tabs[n - 3])
        return a, ramp(a, b, 14) + [None] + ramp(b, a, 14) + [None], "up"
    if case == "b":
        a, p = tear(n - 1, n - 3)
        return a, p, "up"
    if case == "c_first":
        a, p = tear(0, 2)
        return a, p, "up"
    if case == "c_middle":
        a, p = tear(1, 3)
        return a, p, "up"
    if case == "d":
        a, b = center(tabs[n - 1]), center(tabs[n - 3])
        low = (b[0], b[1] + below)
        return a, ramp(a, b, 14) + [None] + ramp(b, low, 8) + [None], "escape"
    if case == "e":
        a = center(tabs[n - 1])
        low = (a[0], a[1] + below)
        return a, ramp(a, low, 8) + [None] + ramp(low, a, 8) + [None], "up"
    raise SystemExit(f"unknown case {case}")


STEP_S, PAUSE_S, SETTLE_S = 0.016, 0.2, 1.3


def drag_to(at, p):
    rpc("debug.mouse", {"action": "drag", "x": at[0], "y": at[1], "to_x": p[0], "to_y": p[1], "steps": 1, "press": False, "release": False})


for case in [c for c in opts.cases.split(",") if c]:
    before = stable_strip(10)
    tabs = before["tabs"]
    start, path, end = path_for(case, tabs)
    # The recording covers the path's last leg (after its last pause), the release and the landing: the part where
    # a drop on the tab's own place shows what it animates. The legs before it are driven first, unrecorded.
    cut = max(i for i, p in enumerate(path[:-1]) if p is None) + 1 if end == "up" else len(path)
    lead, tail = path[:cut], [p for p in path[cut:] if p]
    d = os.path.join(opts.out, case)
    os.makedirs(d, exist_ok=True)
    rpc("debug.mouse", {"action": "down", "x": start[0], "y": start[1]})
    t0 = time.monotonic()
    sent, at = [{"at_s": 0, "down": [round(start[0], 1), round(start[1], 1)]}], start
    for p in lead:
        if p is None:
            time.sleep(PAUSE_S)  # sleep-ok: a hand's pause at a turn
            continue
        drag_to(at, p)
        sent.append({"at_s": round(time.monotonic() - t0, 4), "x": round(p[0], 1), "y": round(p[1], 1)})
        at = p
        time.sleep(STEP_S)  # sleep-ok: pointer pacing
    # A drag step takes ~90 ms while the recorder runs (it shares the main thread).
    total = 0.3 + len(tail) * 0.11 + (0.2 if end == "escape" else 0) + SETTLE_S
    record = {}
    first = tail[0] if tail else at

    def run_strip():
        record["report"] = rpc("debug.new_tab", {
            "action": "frame_strip", "gesture": "mouse",
            "mouse": {"action": "drag", "x": at[0], "y": at[1], "to_x": first[0], "to_y": first[1], "steps": 1, "press": False, "release": False},
            "above": True, "capture": opts.capture, "scale": opts.scale, "duration_ms": int(total * 1000), "content": "none", "dir": d}, timeout=180)

    thread = threading.Thread(target=run_strip)
    thread.start()
    time.sleep(0.2)  # sleep-ok: the recorder's 120 ms lead and the first step it sends itself
    rec0 = time.monotonic() - t0
    sent.append({"at_s": round(rec0, 4), "recording": True, "x": round(first[0], 1), "y": round(first[1], 1)})
    at = first
    for p in tail[1:]:
        drag_to(at, p)
        sent.append({"at_s": round(time.monotonic() - t0, 4), "x": round(p[0], 1), "y": round(p[1], 1)})
        at = p
        time.sleep(STEP_S)  # sleep-ok: pointer pacing
    if end == "escape":
        # Raw key transitions through the app's event queue (the drag session's local monitor sees them), not
        # `debug.key {key}`, which goes to the responder chain and never reaches the monitor.
        esc = rpc("debug.key", {"address_when_inactive": True, "sequence": [{"key_code": 53, "down": True}, {"key_code": 53, "down": False, "after_ms": 40}]})
        sent.append({"at_s": round(time.monotonic() - t0, 4), "key": "escape", "result": esc})
        time.sleep(0.1)  # sleep-ok: the sequence plays after the call returns
    sent.append({"at_s": round(time.monotonic() - t0, 4), "up": [round(at[0], 1), round(at[1], 1)], "recording_ms": round((time.monotonic() - t0 - rec0) * 1000)})
    rpc("debug.mouse", {"action": "up", "x": at[0], "y": at[1]})
    thread.join()
    after = stable_strip(10)
    order = lambda s: [t.get("id") or t.get("label") for t in (s or {}).get("tabs", [])]
    rep = record.get("report") or {}
    with open(os.path.join(d, "report.json"), "w") as f:
        json.dump({"case": case, "agent": agent, "path": sent, "start": start, "tabs_before": tabs, "tabs_after": (after or {}).get("tabs"),
                   "order_before": order(before), "order_after": order(after), "report": rep}, f, indent=1)
    print(case, "frames", rep.get("frames") if not isinstance(rep.get("frames"), list) else len(rep["frames"]),
          "order kept" if order(before) == order(after) else f"ORDER CHANGED {order(before)} -> {order(after)}",
          "error" if rep.get("error") else "", flush=True)
