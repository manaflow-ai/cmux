#!/usr/bin/env python3
"""The flight recorder's live check (`debug.perf`, PerfRecorder): a tagged DEBUG or bench app records a window edge
drag and a divider drag, and `debug.perf` answers both gestures with their steps, Core Animation commits and frames.

  perf-recorder-live.py --app "/path/cmux DEV <tag>.app" --out DIR [--steps 60] [--activate [--idle 30]]

Launches the app with BenchApp (its own tag, no activation, kills only what it started), splits the workspace right,
then drags through the real mouse path (`debug.mouse` down, one drag event per 120 Hz frame, up):
  window:  the bottom-right corner out by 240 x 120 points and back (AppKit's live resize: `ShellWindow.setFrame`);
  divider: the split's divider 160 points left and back (the layout's frame tick).
`--activate` (a leased capture Mac only: it changes the frontmost app) launches the app able to activate, then after
those drags makes Finder frontmost for `--idle` seconds, activates the app again (`open -b <its bundle id>`), and drags
the window edge at once and once more: the first of those is the first gesture since the activation.
Before the drags it reads `debug.perf` once (the empty ring); after them, the summary and the gestures' records, and
checks, failing with exit 1:
  - the recorder is on, compiled in, and its jsonl exists and has a header line;
  - one window gesture and one divider gesture or more, each with steps whose time reaches `step_ca_commit` (the real
    commit, ResizeCommitMarks), display ticks (`frames.ticks` > 0) and pointer frames;
  - busy spans and marks are reported (a count, possibly 0);
  - with --activate: an `app_active` mark, and the first window gesture after it flagged first, the next one not.
A build without the recorder answers `debug.perf` with an unknown-method error: the check fails (the red run).
Writes DIR/debug-perf-empty.json, DIR/debug-perf.json (the summary answer), DIR/debug-perf-events.json, the launch's
jsonl (DIR/perf.jsonl) and DIR/report.json.
"""
from __future__ import annotations

import argparse
import json
import os
import plistlib
import shutil
import subprocess
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from bench_launch import BenchApp, LaunchError  # noqa: E402

PERIOD = 1 / 120


def drag(app, x0, y0, dx, dy, steps):
    """Pressed at (x0, y0), one drag event per 120 Hz frame to (x0 + dx, y0 + dy), released there."""
    app.rpc("debug.mouse", {"action": "down", "x": x0, "y": y0})
    began = time.monotonic()
    for step in range(1, steps + 1):
        x, y = x0 + dx * step / steps, y0 + dy * step / steps
        app.rpc("debug.mouse", {"action": "drag", "x": x, "y": y, "to_x": x, "to_y": y, "steps": 1, "press": False,
                                "release": False})
        wait = began + step * PERIOD - time.monotonic()
        if wait > 0:
            time.sleep(wait)
    app.rpc("debug.mouse", {"action": "up", "x": x0 + dx, "y": y0 + dy})
    time.sleep(0.5)  # past the recorder's 250 ms gesture gap, so the next drag is its own gesture


def wait_for_divider(app, timeout=10.0):
    """The split's divider once it is laid out (`debug.mouse` hover answers its point), up to `timeout` s; {} if never."""
    deadline = time.monotonic() + timeout
    while True:
        hover = app.rpc("debug.mouse", {"divider": "first", "action": "hover"}) or {}
        if hover.get("x") is not None or time.monotonic() >= deadline:
            return hover
        time.sleep(0.1)


def window_size(app):
    """The first window's width and height in points (`debug.layers`' frame: x, y, width, height), as
    resize-frames-live.py reads it."""
    layers = app.rpc("debug.layers") or {}
    frame = ((layers.get("windows") or [{}])[0] if isinstance(layers, dict) else {}).get("frame")
    return (float(frame[2]), float(frame[3])) if frame and len(frame) == 4 else None


def activate_after_idle(app, bundle, idle):
    """Finder frontmost for `idle` seconds, then the app active again (LaunchServices, as a Dock click); waits up to
    10 s for the app's `app_active` mark. Returns whether it came."""
    subprocess.run(["open", "-b", "com.apple.finder"], check=False)
    time.sleep(idle)
    subprocess.run(["open", "-b", bundle], check=False)
    deadline = time.monotonic() + 10
    while time.monotonic() < deadline:
        answer = app.rpc("debug.perf", {"kinds": ["mark"], "since_ms": 2_000}) or {}
        if any(e.get("m") == "app_active" for e in (answer.get("events") or [])):
            return True
        time.sleep(0.05)
    return False


def check_activation(summary):
    gestures = [g for g in (summary.get("summary") or {}).get("gestures") or [] if g.get("kind") == "window"]
    after = [g for g in gestures if g.get("since_activation_ms", -1) >= 0]
    if len(after) < 2:
        return [f"fewer than two window gestures after the activation: {[(g.get('g'), g.get('first')) for g in gestures]}"]
    if after[-2].get("first") is not True or after[-1].get("first") is not False:
        return [f"the first gesture after the activation is not the only one flagged first: "
                f"{[(g.get('g'), g.get('first'), g.get('since_activation_ms')) for g in after]}"]
    return []


def check(summary, events):
    problems = []
    if summary.get("error"):
        return [f"debug.perf answered an error: {summary['error']}"]
    if summary.get("on") is not True or summary.get("compiled_in") is not True:
        problems.append(f"recorder not on: on={summary.get('on')} compiled_in={summary.get('compiled_in')}")
    path = summary.get("path")
    if not path or not os.path.exists(path):
        problems.append(f"no jsonl at {path}")
    else:
        with open(path, encoding="utf-8") as handle:
            first = handle.readline()
        if '"k":"header"' not in first:
            problems.append(f"the jsonl's first line is no header: {first[:120]}")
    gestures = (summary.get("summary") or {}).get("gestures") or []
    for kind in ("window", "divider"):
        mine = [g for g in gestures if g.get("kind") == kind and g.get("steps", 0) > 0]
        if not mine:
            problems.append(f"no {kind} gesture with steps (gestures: {[(g.get('kind'), g.get('steps')) for g in gestures]})")
            continue
        if not any((g.get("frames") or {}).get("ticks", 0) > 0 for g in mine):
            problems.append(f"no display ticks in any {kind} gesture")
        if not any((g.get("frames") or {}).get("pointer_frames", 0) > 0 for g in mine):
            problems.append(f"no pointer frames in any {kind} gesture")
    phases = {e.get("p") for e in events if e.get("k") == "phase"}
    if "step_ca_commit" not in phases:
        problems.append(f"no step_ca_commit phase among {sorted(p for p in phases if p)[:20]}")
    busy = (summary.get("summary") or {}).get("busy") or {}
    if "count" not in busy:
        problems.append("no busy span count in the summary")
    return problems


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--app", required=True)
    parser.add_argument("--out", required=True)
    parser.add_argument("--steps", type=int, default=60)
    parser.add_argument("--activate", action="store_true", help="a leased capture Mac only: changes the frontmost app")
    parser.add_argument("--idle", type=float, default=30, help="seconds Finder stays frontmost (--activate)")
    opts = parser.parse_args()
    os.makedirs(opts.out, exist_ok=True)
    env = {"CMUX_NEXT_NO_ACTIVATE": "0"} if opts.activate else None
    app = BenchApp(opts.app, out=opts.out, env=env, window=(40, 40, 1100, 700))
    report = {"app": opts.app, "activate": opts.activate}
    try:
        app.launch()
        empty = app.rpc("debug.perf", {}, timeout=60) or {}
        with open(os.path.join(opts.out, "debug-perf-empty.json"), "w") as handle:
            json.dump(empty, handle, indent=2, sort_keys=True)
        report["split"] = app.rpc("action.run", {"action": "splitRight", "focus": True}, timeout=30)
        hover = wait_for_divider(app)
        size = window_size(app) or (1100.0, 700.0)
        report["window_before"] = size
        width, height = size
        drag(app, width - 1, height - 1, 240, 120, opts.steps)
        drag(app, width + 239, height + 119, -240, -120, opts.steps)
        report["divider"] = hover
        if hover.get("x") is not None:
            drag(app, hover["x"], hover["y"], -160, 0, opts.steps)
            drag(app, hover["x"] - 160, hover["y"], 160, 0, opts.steps)
        if opts.activate:
            with open(os.path.join(opts.app, "Contents", "Info.plist"), "rb") as handle:
                bundle = plistlib.load(handle)["CFBundleIdentifier"]
            report["activated"] = activate_after_idle(app, bundle, opts.idle)
            drag(app, width - 1, height - 1, 240, 120, opts.steps)
            drag(app, width + 239, height + 119, -240, -120, opts.steps)
        summary = app.rpc("debug.perf", {"summary_only": True}, timeout=60) or {}
        events = app.rpc("debug.perf", {"kinds": ["gesture", "phase", "mark"]}, timeout=60) or {}
        listed = (events.get("events") or []) if isinstance(events, dict) else []
        with open(os.path.join(opts.out, "debug-perf.json"), "w") as handle:
            json.dump(summary, handle, indent=2, sort_keys=True)
        with open(os.path.join(opts.out, "debug-perf-events.json"), "w") as handle:
            json.dump(events, handle, indent=2, sort_keys=True)
        report["problems"] = check(summary if isinstance(summary, dict) else {"error": summary}, listed)
        if opts.activate:
            report["problems"] += [] if report.get("activated") else ["no app_active mark after the activation"]
            report["problems"] += check_activation(summary)
        if isinstance(summary, dict) and summary.get("path") and os.path.exists(summary["path"]):
            shutil.copy(summary["path"], os.path.join(opts.out, "perf.jsonl"))
    except LaunchError as error:
        report["problems"] = [f"launch failed: {error}"]
    finally:
        app.stop()
        with open(os.path.join(opts.out, "report.json"), "w") as handle:
            json.dump(report, handle, indent=2, sort_keys=True, default=str)
    for problem in report["problems"]:
        print(f"FAIL {problem}")
    print("PASS perf-recorder-live" if not report["problems"] else f"FAIL perf-recorder-live ({len(report['problems'])})")
    return 1 if report["problems"] else 0


if __name__ == "__main__":
    sys.exit(main())
