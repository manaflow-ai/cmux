#!/usr/bin/env python3
"""Generate and verify a private Cmd-W capture during Chromium navigation."""
from __future__ import annotations

import argparse
import base64
import json
from pathlib import Path
import zlib


FIXTURE = r"""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from socketserver import TCPServer
import sys
from threading import Lock
from time import CLOCK_UPTIME_RAW, clock_gettime, monotonic, sleep

events = {}
lock = Lock()

def uptime():
    return clock_gettime(CLOCK_UPTIME_RAW)

class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        if self.path != '/stall-report':
            self.send_error(404)
            return
        try:
            count = int(self.headers['Content-Length'])
            if not 0 < count <= 128:
                raise ValueError('invalid marker length')
            trial, phase, elapsed = json.loads(self.rfile.read(count))
            minimum = {'busy': 100, 'finished': 1800}[phase]
            if not minimum <= elapsed < 10000:
                raise ValueError('invalid marker')
            with lock:
                trial_events = events[trial]
                if phase in trial_events or (phase == 'finished' and 'busy' not in trial_events):
                    raise ValueError('duplicate or out-of-order marker')
                trial_events[phase] = {'host_s': uptime(), 'elapsed_ms': elapsed}
        except (KeyError, TypeError, ValueError):
            self.send_error(400)
            return
        self.send_response(204)
        self.end_headers()

    def do_GET(self):
        end = b''
        if self.path == '/page-1':
            start = b'<!doctype html><title>Neighbor</title><p id="edit">Neighbor</p>'
        elif self.path == '/fixture-proof':
            with lock:
                proof = json.dumps(events)
            start = f'<!doctype html><script>window.stallResults={proof}</script>'.encode()
        elif self.path in TRIALS:
            start = (b'<!doctype html><title>Loading page</title><h1 id="fixture-ready">Loading</h1>'
                     b'<script>' + SCRIPT.encode() + b'</script>' + b' ' * 8192)
            end = b'<p id="fixture-complete">Complete</p>'
            with lock:
                events[self.path] = {'stream_started_host_s': uptime()}
        else:
            self.send_error(404)
            return
        self.send_response(200)
        self.send_header('Content-Type', 'text/html; charset=utf-8')
        self.send_header('Cache-Control', 'no-store')
        self.send_header('Content-Length', str(len(start) + len(end)))
        self.end_headers()
        try:
            self.wfile.write(start)
            self.wfile.flush()
            if end:
                sleep(8)
                with lock:
                    events[self.path]['stream_ending_host_s'] = uptime()
                self.wfile.write(end)
        except (BrokenPipeError, ConnectionResetError):
            pass

class Server(ThreadingHTTPServer):
    def server_bind(self):
        TCPServer.server_bind(self)
        self.server_name, self.server_port = self.server_address

with Server(('127.0.0.1', int(sys.argv[1])), Handler) as fixture:
    fixture.timeout = 0.5
    deadline = monotonic() + 240
    while monotonic() < deadline:
        fixture.handle_request()
"""

STALL = """
setTimeout(() => {
  const start = performance.now();
  const spinUntil = ms => { while (performance.now() - start < ms) {} };
  const mark = phase => {
    const request = new XMLHttpRequest();
    request.open('POST', '/stall-report', false);
    request.send(JSON.stringify([location.pathname, phase, performance.now() - start]));
  };
  spinUntil(100);
  mark('busy');
  spinUntil(1800);
  mark('finished');
}, 1200);
"""


def scene(trials, port, stall):
    script = "window.addEventListener('beforeunload', () => {});" + (STALL if stall else "")
    paths = [f"/trial-{index}" for index in range(1, trials + 1)]
    server = f"TRIALS = {paths!r}\nSCRIPT = {script!r}\n" + FIXTURE
    payload = base64.b64encode(zlib.compress(server.encode())).decode()
    command = f"exec(__import__('zlib').decompress(__import__('base64').b64decode({payload!r})))"
    origin = f"http://127.0.0.1:{port}"
    steps = []

    def cli(title, *command, wait=0):
        steps.append({"title": title, "cmux": list(command), "wait": wait, "shot": False})

    def rpc(title, method, params=None, *, record=False, wait=0):
        step = {"title": title, "rpc": {"method": method, "params": params or {}}, "wait": wait, "shot": False}
        if record:
            step["record"] = "file"
        steps.append(step)

    def browser(name, path, wait=0):
        cli(f"Open Chromium tab {name}", "tab", "create", "browser", "--name", name, "--url", origin + path, wait=wait)
        cli(f"Focus {name}", "tab", f"name:{name}", "focus")

    cli("Set Chromium as the benchmark browser engine", "action", "run", "browser.defaultEngine.chromium", wait=0.5)
    cli("Serve the bounded loopback fixture", "workspace", "create", "--name", "Close benchmark fixture",
        "--", "python3", "-u", "-c", command, str(port), wait=0.75)
    cli("Open the benchmark workspace", "workspace", "new", "--name", "Close while loading", wait=0.4)
    cli("Focus the benchmark workspace", "workspace", "name:Close while loading", "focus", wait=0.4)
    browser("Loading neighbor", "/page-1", wait=0.5)
    cli("Wait for Neighbor to load", "browser", "page", "wait", "#edit", "--timeout-ms", "12000")

    for index, path in enumerate(paths, 1):
        rpc(f"Read topology before trial {index}", "snapshot.get", record=True)
        rpc(f"Begin display trace for trial {index}", "debug.motion",
            {"action": "trace_start", "targets": ["tabs", "window"], "at": "commit", "rescan": True})
        browser(f"Loading {index}", path)
        rpc(f"Trial {index} focus after focus command", "snapshot.get", record=True)
        cli(f"Verify trial {index} is loading", "browser", "page", "wait", "--function",
            f"location.pathname === '{path}' && document.readyState === 'loading' "
            "&& !!document.getElementById('fixture-ready') && !document.getElementById('fixture-complete')",
            "--timeout-ms", "5000")
        rpc(f"Trial {index} focus after DOM wait", "snapshot.get", record=True)
        rpc(f"Record Chromium loading events for trial {index}", "debug.browser.page_status", record=True)
        rpc(f"Trial {index} focus at dispatch", "snapshot.get", record=True)
        rpc(f"Mark the frames before Cmd-W for trial {index}", "debug.motion", {"action": "trace_read"},
            wait=1.45 if stall else 0.5)
        rpc(f"Send Cmd-W during trial {index}", "debug.new_tab",
            {"action": "frame_strip", "key": "w", "modifiers": ["command"], "duration_ms": 640,
             "crop": "strip", "scale": 0.5}, record=True, wait=0.25)
        rpc(f"Read the rendered frames for trial {index}", "debug.motion", {"action": "trace_stop"}, record=True)
        rpc(f"Verify only the loading tab closed in trial {index}", "snapshot.get", record=True,
            wait=8.5 if index == trials else 0)

    browser("Load proof", "/fixture-proof")
    cli("Wait for the renderer stall proof page", "browser", "page", "wait", "--function",
        "!!window.stallResults", "--timeout-ms", "4000")
    rpc("Read renderer stall proof", "browser.page.eval", {"script": "window.stallResults"}, record=True)
    return {"title": "Cmd-W during Chromium navigation", "frameInterval": 0.25, "steps": steps}


def workspace(snapshot):
    topology = snapshot.get("topology", {})
    focus = topology.get("focus", {})
    current = next((w for w in topology.get("workspaces", []) if w["id"] == focus.get("workspace")), {})
    tabs = {t["id"] for screen in current.get("screens", []) for pane in screen.get("panes", [])
            for t in pane.get("tabs", [])}
    return focus.get("workspace"), focus.get("tab"), tabs


def frame_intervals(trace, sent, target):
    origin, refresh = trace.get("t0_s"), trace.get("refresh_ms")
    if not origin or not refresh or not sent:
        return None

    def visible(row):
        return bool(row) and row[2] > 0.5 and row[3] > 0.02

    samples = [(f["t"] + (origin - sent) * 1000,
                next((row for row in f.get("tabs", []) if row[0] == target), ()))
               for f in trace.get("samples", [])]
    before = [(t, row) for t, row in samples if t <= -refresh]
    after = [(t, row) for t, row in samples if t > -refresh]
    if not before or not after or not visible(before[-1][1]) or visible(after[-1][1]):
        return None
    anchor = before[-1][1]
    onset = next((i for i, (_, row) in enumerate(after)
                  if not visible(row) or row[2] < anchor[2] - 0.5 or row[3] < anchor[3] - 0.02), None)
    if onset is None:
        return None
    last_visible = max((i for i, (_, row) in enumerate(after) if visible(row)), default=-1)

    def bracket(index):
        previous = after[index - 1][0] if index else before[-1][0]
        return [round(max(0, previous), 1), round(max(0, after[index][0] + refresh), 1)]

    return {"motion_ms": bracket(onset), "removal_ms": bracket(last_visible + 1), "refresh_ms": refresh}


def renderer_stall(markers, sent):
    busy, finished = markers.get("busy"), markers.get("finished")
    if not (busy and finished and sent):
        return False
    after_busy = (sent - busy["host_s"]) * 1000
    before_finish = (finished["host_s"] - sent) * 1000
    elapsed = finished["elapsed_ms"] - busy["elapsed_ms"]
    return (markers["stream_started_host_s"] < busy["host_s"] < finished["host_s"]
            < markers["stream_ending_host_s"] and min(after_busy, before_finish) >= 100
            and elapsed >= 1500 and abs(after_busy + before_finish - elapsed) <= 150)


def read_capture(folder):
    manifest = json.loads((folder / "result.json").read_text())
    steps = {step["title"]: step for step in manifest["steps"]}

    def get(title):
        step = steps.get(title, {})
        if step.get("status") != "ok" or not step.get("resultFile"):
            return {}
        name = step["resultFile"]
        if Path(name).name != name:
            raise ValueError(f"invalid result file for {title}")
        return json.loads((folder / name).read_text())

    proof = get("Read renderer stall proof").get("value") or {}
    trials = []
    for index in range(1, 11):
        title = f"Verify trial {index} is loading"
        if title not in steps:
            break
        ws, _, survivors = workspace(get(f"Read topology before trial {index}"))
        focus = [workspace(get(f"Trial {index} focus {when}"))
                 for when in ("after focus command", "after DOM wait", "at dispatch")]
        _, target, at_key = focus[-1]
        after_ws, _, after = workspace(get(f"Verify only the loading tab closed in trial {index}"))
        events = get(f"Record Chromium loading events for trial {index}").get("events", "")
        key = get(f"Send Cmd-W during trial {index}")
        sent = key.get("sent_host_s")
        trace = get(f"Read the rendered frames for trial {index}")
        marker = proof.get(f"/trial-{index}", {})
        loading = (steps[title]["status"] == "ok" and f"/trial-{index}" in events
                   and "loadingState(true" in events and "loadingState(false" not in events)
        closes_target = (bool(ws and target and survivors)
                         and all(w == ws and t == target and target in tabs for w, t, tabs in focus)
                         and target not in survivors and at_key == survivors | {target}
                         and after_ws == ws and after == survivors)
        stream_start = marker.get("stream_started_host_s")
        stream_end = marker.get("stream_ending_host_s")
        streaming = bool(stream_start and sent and stream_end and stream_start < sent < stream_end)
        dispatched = key.get("key", {}).get("action") == "closeTab"
        timings = frame_intervals(trace, sent, target) if loading and closes_target and dispatched else None
        trials.append({"trial": index, "timings": timings, "stream_confirmed_at_input": streaming,
                       "renderer_stall_verified": bool(timings and streaming and renderer_stall(marker, sent))})

    return {"job": manifest.get("job"), "capture_step": manifest.get("capture_step"),
            "worker": manifest.get("host", "").removeprefix("fleet-step:"), "trials": trials}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    subparsers = parser.add_subparsers(dest="command", required=True)
    create = subparsers.add_parser("scene", help="print a scene for a disposable capture build")
    create.add_argument("--trials", type=int, choices=range(1, 11), default=3)
    create.add_argument("--port", type=int, default=47561)
    create.add_argument("--stall", action="store_true", help="also try to verify a page-timed renderer stall")
    read = subparsers.add_parser("read", help="print timings from an existing private capture directory")
    read.add_argument("directory", type=Path)
    args = parser.parse_args()
    if args.command == "scene":
        if not 1024 <= args.port <= 65535:
            parser.error("--port must be 1024 through 65535")
        report = scene(args.trials, args.port, args.stall)
    else:
        report = read_capture(args.directory)
    print(json.dumps(report, indent=2))


if __name__ == "__main__":
    main()
