"""Bench-build sidebar scrolling in the tab-switch harness's isolated app and stream load."""

import json
import math
import re
import subprocess
import time


SCENARIO = "sidebar-scroll"
EVENTS = 150
RATE = 60
PERF_KEYS = ("main_ns", "rebuilds", "section_sets", "list_reloads", "layout_rows", "row_configures",
             "row_patches", "band_updates", "scroll_realizes", "rows_walked", "row_invalidations",
             "row_maps", "rows_made", "row_maps_unchanged", "row_flushes")
STREAM_WORD = re.compile(r"word[0-9]+ ")


def call(control, method, params=None):
    reply = control.call(method, params)
    if not isinstance(reply, dict) or "error" in reply:
        raise RuntimeError(f"{method}: {reply}")
    return reply


def workspace_rows(control, window_id=None):
    windows = call(control, "debug.sidebar_rows").get("windows", [])
    window = next((w for w in windows if window_id is None or w.get("window") == window_id), {})
    rows = {r["key"]: r for r in window.get("rows", []) if r["key"].startswith("workspace(")}
    return window.get("window"), rows


def scroll_position(row):
    # Position in the document minus position in the window cancels changes in the row's document layout.
    return row["frame"]["y"] - row["window_frame"]["y"]


def sample(control):
    window, rows = workspace_rows(control)
    point = next((r["window_frame"] for r in rows.values() if r.get("in_list")
                  and 120 <= r["window_frame"]["y"] <= 650), None)
    if point is None:
        raise RuntimeError("no visible workspace row for the scroll gesture")
    x, y = point["x"] + point["width"] / 2, point["y"] + point["height"] / 2
    event = {"action": "scroll", "window": window, "x": x, "y": y}
    for _ in range(3):
        call(control, "debug.mouse", {**event, "dy": 100000, "phase": "began"})
        call(control, "debug.mouse", {**event, "dy": 0, "phase": "ended", "hover": False})
    # Let scroll-to-top finish before starting the measured window.
    time.sleep(0.3)
    _, before = workspace_rows(control, window)
    counters = call(control, "debug.sidebar_perf", {"reset": False})
    if call(control, "debug.hangs", {"clear": True, "limit": 0}).get("installed") is not True:
        raise RuntimeError("the main-thread watchdog is unavailable")
    if call(control, "debug.frames", {"action": "start"}).get("running") is not True:
        raise RuntimeError("the app display-link probe did not start")
    started = time.time_ns() // 1_000_000
    try:
        for index in range(EVENTS):
            tick = time.monotonic()
            phase = "began" if index == 0 else "ended" if index == EVENTS - 1 else "changed"
            call(control, "debug.mouse", {**event, "dy": -30, "phase": phase, "hover": index == 0})
            time.sleep(max(0, 1 / RATE - (time.monotonic() - tick)))
    finally:
        frames = call(control, "debug.frames", {"action": "stop", "raw": True})
    ended = time.time_ns() // 1_000_000
    hangs = call(control, "debug.hangs", {"limit": 5})
    final = call(control, "debug.sidebar_perf", {"reset": False})
    _, after = workspace_rows(control, window)
    distance = max((scroll_position(after[key]) - scroll_position(before[key]) for key in before.keys() & after),
                   default=0)
    perf = {key: final[key] - counters[key] for key in PERF_KEYS if key in counters and key in final}
    intervals = frames.get("intervals_ms") or []
    refresh = frames.get("refresh_ms", 0)
    complete = (frames.get("running") is True and bool(intervals) and len(intervals) == frames.get("frames")
                and refresh > 0 and sum(intervals) > 0)
    dropped = sum(max(0, math.floor(ms / refresh + 0.5) - 1) for ms in intervals) if complete else None
    return {"start_unix_ms": started, "end_unix_ms": ended, "wheel_events": EVENTS,
            "scroll_distance_pt": distance, "frames": frames, "dropped_refresh_slots": dropped, "hangs": hangs,
            "sidebar_perf_delta": perf,
            "complete": bool(distance > 10 and complete and hangs.get("installed") and perf.get("main_ns", -1) >= 0)}


def count_chunks(lines, windows):
    """Count actual synthetic text chunks in the daemon's millisecond timestamped event log."""
    counts = [0] * len(windows)
    for line in lines:
        event = json.loads(line)
        if event.get("kind") != "agent_message_chunk" or not isinstance(event.get("at"), int):
            continue
        update = event["msg"]["params"]["update"]
        if not STREAM_WORD.match(update.get("content", {}).get("text", "")):
            continue
        for index, (start, end) in enumerate(windows):
            counts[index] += start <= event["at"] < end
    return counts


def verify_load(samples, agents, sessions, expected):
    """Read transcripts after all measured windows so evidence collection adds no measured load."""
    windows = [(s["start_unix_ms"], s["end_unix_ms"]) for s in samples]
    counts, errors = {}, []
    for session, cursor in sessions.items():
        try:
            tail = subprocess.run([agents.cli, "session", "tail", session, "--since", str(cursor)], env=agents.env,
                                  capture_output=True, text=True, check=True, timeout=60)
            counts[session] = count_chunks(tail.stdout.splitlines(), windows)
        except (OSError, subprocess.SubprocessError, ValueError, KeyError, TypeError) as error:
            errors.append(f"{session}: {error}")
    for index, sample in enumerate(samples):
        chunks = {session: counts[session][index] for session in counts}
        sample["stream_chunks"] = chunks
        sample["stream_errors"] = errors
        sample["expected_streams"] = expected
        sample["complete"] &= not errors and len(chunks) == expected and all(chunks.values())
