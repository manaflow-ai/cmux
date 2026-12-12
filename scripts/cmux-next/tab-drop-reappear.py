#!/usr/bin/env python3
"""Does a dropped tab show back in its old strip before it moves? One drop on a tagged DEBUG build, no real mouse.

  CMUX_NEXT_TEST_RESYNC_DELAY_MS=600 <launch the tagged app>      # holds every snapshot 600 ms (DEBUG builds)
  python3 scripts/cmux-next/tab-drop-reappear.py --socket SOCKET   (the tagged build's debug socket)

Aziz 2026-12-07: "when a tab moves for any reason it reappears before moving into the new place". The focused
window needs a pane with two tabs or more. The script drags that pane's last tab to the bottom edge of the shown
workspace with `debug.mouse` (events posted to the app's own queue; the pointer never moves, no app is fronted)
and reads `debug.tab_drag` every few ms until the tab shows in another strip. It prints one JSON line:
`reappeared_ms` is how long the old strip listed the dropped tab again after the drag took it out and before a new
strip showed it (0 with the fix, about the snapshot's time without it), `landed_ms` the time from the drop to the
new strip. Exit 1 when the tab reappeared, 2 when the drop could not be made or never landed.
"""
from __future__ import annotations

import argparse
import json
import socket
import sys
import time

parser = argparse.ArgumentParser()
parser.add_argument("--socket", required=True, help="the tagged app's debug socket")
parser.add_argument("--edge", default="bottom", choices=["left", "right", "top", "bottom"])
parser.add_argument("--timeout", type=float, default=8.0, help="seconds to wait for the tab to land")
opts = parser.parse_args()


def rpc(method, params=None, timeout=10):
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
    return reply.get("result") if reply.get("ok") else {"error": reply.get("error")}


def strips():
    state = rpc("debug.tab_drag")
    return (state or {}).get("strips") or [], bool((state or {}).get("dragging"))


def labels(strip):
    return [tab.get("label") for tab in strip.get("tabs") or []]


def fail(why):
    print(json.dumps({"error": why}))
    sys.exit(2)


before, _ = strips()
source = next((s for s in before if len(s.get("tabs") or []) >= 2), None)
if source is None:
    fail("no strip with two tabs: open a second tab in a pane first")
tab = source["tabs"][-1]
label, pane = tab.get("label"), source.get("pane")
if labels(source).count(label) != 1 or any(label in labels(s) for s in before if s is not source):
    fail("the last tab's title is not unique: give it another title")
x, y, w, h = tab["frame"]
sent = rpc("debug.mouse", {"action": "drag", "x": x + w / 2, "y": y + h / 2, "to_edge": opts.edge, "steps": 30})
if isinstance(sent, dict) and sent.get("error"):
    fail("debug.mouse: %s" % sent["error"])

dropped = time.monotonic()
taken_out = False       # the drag took the tab out of its strip
back_since = None       # when the old strip listed it again
reappeared = 0.0
landed = None
while time.monotonic() - dropped < opts.timeout:
    now_strips, dragging = strips()
    now = time.monotonic()
    old = next((s for s in now_strips if s.get("pane") == pane), None)
    elsewhere = any(label in labels(s) for s in now_strips if s.get("pane") != pane)
    in_old = old is not None and label in labels(old)
    if not in_old:
        taken_out = True
        if back_since is not None:
            reappeared += now - back_since
            back_since = None
    elif taken_out and not dragging and back_since is None:
        back_since = now
    if elsewhere:
        if back_since is not None:
            reappeared += now - back_since
        landed = now - dropped
        break
    time.sleep(0.004)  # sleep-ok: the sampling pace of a proof script, not a wait for a state

if landed is None:
    fail("the tab never showed in another strip (taken_out=%s): was the drop refused?" % taken_out)
print(json.dumps({"tab": label, "edge": opts.edge, "reappeared_ms": round(reappeared * 1000, 1),
                  "landed_ms": round(landed * 1000, 1)}))
sys.exit(1 if reappeared > 0 else 0)
