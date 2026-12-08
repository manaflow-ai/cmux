"""The scroll-frames lane of the large-session stress check: the sidebar scrolled as a person scrolls it, a sustained
trackpad gesture from the top of the list towards its end and back, and what each display refresh of that scroll got.
`--lanes=scroll_frames` selects it; `--scroll-only` (large-session-bench.py) runs the seed, this lane and the relaunch
and nothing else, for a comparison of two builds on this one question.

How a frame is counted. `debug.frames` (DebugFrameProbe) runs a display link of the app's screen between `start` and
`stop` and records, for every tick delivered to the main thread, the time since the tick before (`intervals_ms`) and
the main run loop's awake time in between (`main_ms`). A refresh the main thread could not take shows as one interval
of two or more refresh periods. So `frames` is the refreshes the main thread served, `dropped_slots` the refreshes
that passed unserved (sum over intervals of round(interval / refresh) - 1), `long_frames` the intervals of 2 refresh
periods or more (over 16.7 ms at 60 Hz) and `very_long_frames` those of 3 or more (over 33.3 ms). It is the app's own
display-link clock, not the window server's presentation log: a frame the app committed on time and the compositor
showed late is not seen here. The display's rate is the report's `refresh_ms` (mini-cmux15: 16.67 ms, 60 Hz).

How the scroll is sent. One `debug.mouse` `scroll` event per call, 60 calls a second, with no phase: a wheel event
(pixel units, no precise deltas). The app builds an NSEvent and hands it to the view under the point, whose responder
chain is the sidebar's NSScrollView (`scrollWheel(with:)`), inside the app's input dispatch as a real event's
`sendEvent` is; AppKit scrolls such events on the main thread, one move of the clip view per event
(`discreteScrollWithEvent`), which is where a person's own sample of 2026-12-07 spent its scroll time. Nothing is
posted system-wide, the app is not fronted. A main thread that falls behind answers late, so the next event is sent
late (as a late run loop reads a real queue late): `event_ms` holds each call's time. Trackpad gestures (events with
began/changed/ended phases) are NOT measured: handed to the view this way they reach the sidebar's swipe tracker and
move nothing (0 clip moves for 1,184 events in the first smoke run), and AppKit's responsive scrolling of a real
gesture runs off the main thread, out of this probe's sight. Every scenario fails as an error when its events did
not move the clip view (`clip_moves`).

Scenarios (each: frames, counted sidebar work, stalls with their whole stacks):
  idle_wheel_fling,              quick aggressive scrolling as a person's hand does it on a long list: 24 flings back
  stress_wheel_fling (HEADLINE)  to back, each speeding up to 400 pt per event (24,000 pt/s) and coasting down (each
                                 event 0.92 of the one before), four down then four up, every third one cut short and
                                 reversed at full speed, two rounds; idle, and under load: the mock chats take turns
                                 (`stress-mock run`), lane chats tick (`debug.scale_fixture`), and a terminal tab opens
                                 and closes in the bench workspace
  stress_wheel_fling_pointer     the wheel fling with the pointer resting over the list, where a hand on a mouse has
                                 it: before every wheel event the tracking areas under POINT get the pointer's event
                                 at that same place (`debug.mouse` `hover`), as AppKit sends one when rows pass under
                                 a still pointer. Against stress_wheel_fling it is the cost of hover during a scroll
  idle_flick, idle_slow,         a steady scroll down and back: 180 pt per event (10,800 pt/s) and 10 pt per event
  stress_flick, stress_slow      (600 pt/s), idle and under the same load
  stress_burst                   the suite's sidebar burst steps (flings, jumps, short scrolls; `debug.sidebar_wheel`,
                                 many events per call, sent back to back) under the same load, with frames
  stress_still                   the control: 15 s under the same load with no scroll event, the list untouched. What
                                 the load alone costs in frames (it runs last: the load grows over its window, so it
                                 is compared with the scenarios beside it, not with the first)
  stress_wheel_fling_filmed      scroll-only runs: the stressed wheel fling once more with the app's own window recorder
                                 on (`debug.motion` `record_*`), the movie beside the report; told, never gated
  collapsed_flick                every group collapsed (`workspaceGroup.collapseAll`), then expanded again
  pinned_flick                   five workspaces pinned (`palette.toggleWorkspacePin`), then unpinned
  after_relaunch.launch_flick    the flick as soon as the relaunched app lists the session (the relaunch phase)
The stressed wheel fling is the headline: a person's session is never idle.

A loaded host (`--scroll-host-load CPU,MEM_GIB`, off by default): every scenario above with the Mac itself busy, CPU
one-core spinners and a process that holds memory at the `warn` pressure level (large_session_host_load.py). It asks
whether a busy Mac alone drops the frames, with the app unchanged. The load starts and ends inside the lane, the lane
waits for the Mac to recover before it returns, and `host_load` in the result says what the Mac was before, during
and after. Each scenario's `host` holds the load average, pressure level and swap as it ended, loaded or not.
"""

from __future__ import annotations

import json, os, statistics, subprocess, sys, threading, time

POINT = (120, 400)          # window points from the top left: over the sidebar's list, as the suite's wheel calls
EVENT_HZ = 60.0             # a trackpad's event rate
FLICK = (240, 180.0)        # events each way, points per event: 43,200 pt in 4 s (1,500 rows of about 30 pt)
SLOW = (300, 10.0)          # 3,000 pt in 5 s
FLICK_ROUNDS = 2
FLING_PEAK, FLING_DECAY, FLING_ROUNDS = 400.0, 0.92, 2  # points per event at full speed; the coast; down-and-up rounds
STACK_FRAMES = 48           # frames kept of each stall's stack (innermost first); the journal holds the whole stack
KEPT_STALLS = 24            # stalls kept with their stacks per scenario, longest first
COUNTERS = ("rows_made", "rows_walked", "row_configures", "scroll_realizes", "row_maps", "row_patches", "row_invalidations",
            "ffi_calls", "list_reloads", "section_sets", "rebuilds", "layout_rows", "row_cache_rows", "row_frames",
            "row_views_made", "row_contents_made", "stuck_header_updates", "viewport_rows", "layout_rows_sent",
            "layout_rows_read", "layout_seeds", "main_ns", "mirror_ns")
# What a summary and a gate read of a scenario (large_session_summary.flatten): higher is worse for every one.
GATED = ("dropped_pct", "long_frames_pct", "very_long_frames", "worst_ms", "frame_p95_ms", "main_p95_ms", "main_ms_per_frame",
         "stall_ms", "rows_made_per_frame", "rows_walked_per_frame", "row_configures_per_frame", "ffi_calls_per_frame",
         "list_reloads", "section_sets")


def number(value):
    return float(value) if isinstance(value, (int, float)) and not isinstance(value, bool) else None


def pct(values, q):
    if not values:
        return None
    ordered = sorted(values)
    return round(ordered[min(len(ordered) - 1, int(q * len(ordered)))], 2)


def frame_metrics(stats: dict) -> dict:
    """The frames of one window from a `debug.frames` stop reply with `raw` (pure). None values when the reply holds
    no interval: an unmeasured window is never a zero."""
    intervals = [v for v in stats.get("intervals_ms") or [] if number(v) is not None]
    busy = [v for v in stats.get("main_ms") or [] if number(v) is not None]
    refresh = number(stats.get("refresh_ms")) or 0
    if not intervals or refresh <= 0:
        return {"frames": None, "error": str(stats.get("error") or "debug.frames returned no interval")[:200]}
    duration = sum(intervals)
    slots = [max(1, int(v / refresh + 0.5)) for v in intervals]
    dropped = sum(s - 1 for s in slots)
    expected = len(intervals) + dropped
    out = {
        "frames": len(intervals), "refresh_ms": round(refresh, 3), "display_hz": round(1000 / refresh, 1),
        "duration_ms": round(duration, 1), "expected_frames": expected, "dropped_slots": dropped,
        "dropped_pct": round(dropped * 100 / expected, 2),
        "long_frames": sum(1 for s in slots if s >= 2), "very_long_frames": sum(1 for s in slots if s >= 3),
        "long_frames_pct": round(sum(1 for s in slots if s >= 2) * 100 / len(slots), 2),
        "worst_ms": round(max(intervals), 1), "frame_p50_ms": pct(intervals, .5), "frame_p95_ms": pct(intervals, .95),
        "frame_p99_ms": pct(intervals, .99), "fps": round(len(intervals) * 1000 / duration, 2),
        "main_p50_ms": pct(busy, .5), "main_p95_ms": pct(busy, .95), "main_max_ms": pct(busy, 1),
        "main_ms_per_frame": round(sum(busy) / len(busy), 3) if busy else None,
        "main_over_refresh": sum(1 for v in busy if v > refresh),
        "missed_split": stats.get("missed_split"), "probe_running": stats.get("running"),
    }
    # The frames themselves, for the report's strip: [interval ms, main busy ms] per frame.
    out["per_frame"] = [[round(v, 1), round(busy[i], 1) if i < len(busy) else None] for i, v in enumerate(intervals)]
    return out


def full_stalls(arm, after: int) -> list:
    """The journal's stalls with a sequence over `after`, each with its whole stack (the suite's own reader keeps four
    frames: the scroll's callers are far outside them)."""
    reply = arm.call("debug.hangs", {"after": after, "limit": 128}, timeout=120)
    out = []
    for record in reply.get("records") or []:
        if not isinstance(record, dict) or (record.get("kind") or "stall") != "stall":
            continue
        if int(number(record.get("sequence")) or 0) <= after:
            continue
        frames = [str(f)[:200] for f in (record.get("frames") or [])]
        out.append({"sequence": int(number(record.get("sequence")) or 0), "ms": round(number(record.get("duration_ms")) or 0, 1),
                    "cpu_ms": round(number(record.get("cpu_ms")) or 0, 1), "owner": str(record.get("task_owner") or "none").split("/")[-1],
                    "verdict": record.get("verdict"), "depth": len(frames), "frames": frames[:STACK_FRAMES],
                    "in_scroll": any(word in f for f in frames for word in ("scrollWheel", "NSScrollView", "NSClipView", "ScrollingBehavior"))})
    return sorted(out, key=lambda r: -r["ms"])


def gesture(arm, events: int, dy: float, times: list, delivered: set) -> None:
    """`events` wheel events (no phase) of `dy` points, one per call, EVENT_HZ a second."""
    for index in range(events):
        began = time.perf_counter()
        reply = arm.call("debug.mouse", {"action": "scroll", "x": POINT[0], "y": POINT[1], "dy": dy}, timeout=60)
        took = time.perf_counter() - began
        times.append(round(took * 1000, 2))
        delivered.add(str(reply.get("delivered_to") or reply.get("error") or "window"))
        rest = 1 / EVENT_HZ - took
        if rest > 0:
            time.sleep(rest)  # the event rate of the gesture, not a wait for the app


def to_top(arm) -> None:
    """The list back at its top: wheel events with no phase, which the scroll view clamps (a gesture this long past
    the top would leave it stretched). Outside every measured window."""
    for _ in range(3):
        arm.call("debug.mouse", {"action": "scroll", "x": POINT[0], "y": POINT[1], "dy": 100000}, timeout=60)
    time.sleep(1.0)


def top_rows(arm) -> list:
    """The keys of the first workspace rows the list holds views for (where the list is)."""
    windows = (arm.call("debug.sidebar_rows", timeout=120) or {}).get("windows") or []
    rows = [r for r in (windows[0].get("rows") if windows else None) or [] if str(r.get("key", "")).startswith("workspace(")]
    rows = [r for r in rows if isinstance(r.get("window_frame"), dict) and r["window_frame"].get("y", -1) >= 0]
    return [str(r.get("key"))[:60] for r in sorted(rows, key=lambda r: r["window_frame"].get("y", 0))[:3]]


def host_state() -> dict:
    """This Mac's own state, read by the bench (it runs on the Mac it measures): the load average, the memory
    pressure level (1 normal, 2 warn, 4 critical), swap in use, memory free and disk free."""
    def read(*command):
        try:
            return subprocess.run(list(command), capture_output=True, text=True, timeout=20).stdout.strip()
        except (OSError, subprocess.SubprocessError):
            return ""
    free = next((int(word.rstrip("%")) for line in read("memory_pressure", "-Q").splitlines() if "free percentage" in line
                 for word in line.split() if word.rstrip("%").isdigit()), None)
    level = read("sysctl", "-n", "kern.memorystatus_vm_pressure_level")
    disk = os.statvfs(os.path.expanduser("~"))
    return {"load1": round(os.getloadavg()[0], 1), "pressure_level": int(level) if level.isdigit() else None,
            "swap": read("sysctl", "-n", "vm.swapusage")[:120], "memory_free_pct": free,
            "disk_free_gib": round(disk.f_bavail * disk.f_frsize / 2**30, 1)}


HOST_LOAD_TOOL = os.path.join(os.path.dirname(os.path.abspath(__file__)), "large_session_host_load.py")
HOST_LOAD_S, HOST_RAMP_S, HOST_RECOVER_S, HOST_RECOVERED_FREE_PCT = 1200, 60, 600, 70


def host_load_tool(arm, verb: str, *more) -> dict:
    done = subprocess.run([sys.executable, HOST_LOAD_TOOL, verb, "--pids", os.path.join(arm.out, "host-load.pids"), *more],
                          capture_output=True, text=True, timeout=120)
    try:
        return json.loads(done.stdout.strip().splitlines()[-1])
    except (ValueError, IndexError):
        return {"error": (done.stderr or done.stdout or "no answer")[-300:]}


def host_load_start(arm, spec: str) -> dict:
    """`--scroll-host-load CPU,MEM_GIB`: the Mac itself loaded for the lane's scenarios (large_session_host_load.py):
    CPU one-core spinners and a process that takes memory up to the `warn` pressure level. Started here, inside the
    run's measurement lock; the scenarios begin after HOST_RAMP_S, when the load average and the memory are up."""
    cpu, _, mem = spec.partition(",")
    record = {"asked": {"cpu": int(cpu or 0), "mem_gib": int(mem or 0)}, "before": host_state()}
    record["started"] = host_load_tool(arm, "start", "--cpu", str(record["asked"]["cpu"]), "--mem-gib", str(record["asked"]["mem_gib"]),
                                       "--seconds", str(HOST_LOAD_S))
    time.sleep(HOST_RAMP_S)  # the load's own ramp, not a wait for the app
    record["loaded"] = dict(host_state(), tool=host_load_tool(arm, "status"))
    arm.say(f"scroll_frames: host load on: {record['started']}; after {HOST_RAMP_S} s: {record['loaded']}")
    return record


def host_load_stop(arm, record: dict) -> None:
    """Ends every process of the load by its own pid, then waits (bounded) until none is alive and the Mac's memory
    is free again, so the lock is not given back on a Mac that is still paging. Writes what it saw beside the report."""
    record["at_end"] = dict(host_state(), tool=host_load_tool(arm, "status"))
    record["stopped"] = host_load_tool(arm, "stop")
    began = time.monotonic()
    while True:
        status, state = host_load_tool(arm, "status"), host_state()
        clear = status.get("alive") == 0 and (state.get("memory_free_pct") or 0) > HOST_RECOVERED_FREE_PCT
        if clear or time.monotonic() - began > HOST_RECOVER_S:
            break
        time.sleep(5)
    record.update({"after": state, "left_alive": status.get("alive"), "recovered": bool(clear), "recover_s": round(time.monotonic() - began, 1)})
    try:
        with open(os.path.join(arm.out, "host-load.pids.log")) as handle:
            lines = [json.loads(line) for line in handle if line.strip()]
        record["memory_taker"] = {"most_gib": max((l.get("most_gib") or 0 for l in lines), default=0),
                                  "highest_pressure": max((l.get("pressure") or 0 for l in lines), default=0),
                                  "highest_swap_gib": max((l.get("swap_gib") or 0 for l in lines), default=0),
                                  "least_disk_free_gib": min((l.get("disk_free_gib") or 0 for l in lines), default=None),
                                  "said": sorted({str(l.get("what")) for l in lines})}
    except (OSError, ValueError):
        record["memory_taker"] = None
    with open(os.path.join(arm.out, "host-load.json"), "w") as handle:
        json.dump(record, handle, indent=1)
    arm.say(f"scroll_frames: host load off: stopped {record['stopped']}, recovered {record['recovered']} in {record['recover_s']} s, "
            f"before {record['before']}, at the end {record['at_end']}, after {record['after']}, memory taker {record['memory_taker']}")


def list_probe(arm) -> dict:
    """Where the list is, for the precheck's record: its rows, how many have a view, how far the first workspace row
    sits from its place at rest (`offset`: the list's scroll, from the row's own frame and its frame in the window),
    the selected row and the sidebar's paging state."""
    windows = (arm.call("debug.sidebar_rows", timeout=120) or {}).get("windows") or []
    window = windows[0] if windows else {}
    rows = [r for r in window.get("rows") or [] if str(r.get("key", "")).startswith("workspace(")]
    first = next((r for r in rows if isinstance(r.get("frame"), dict) and isinstance(r.get("window_frame"), dict)), None)
    selected = next((r for r in rows if r.get("selected")), None)
    return {"rows": len(rows), "all_rows": len(window.get("rows") or []), "sections": len(window.get("sections") or []),
            "with_view": sum(1 for r in rows if isinstance(r.get("view_frame"), dict)),
            "first_row_window_y": round(first["window_frame"].get("y", 0), 1) if first else None,
            "selected_window_y": round(selected["window_frame"].get("y", 0), 1) if selected and isinstance(selected.get("window_frame"), dict) else None,
            "paging": window.get("paging")}


def measured(arm, name: str, body, points: float | None = None) -> dict:
    """`body(times, delivered)` under the frame probe, the sidebar's counters and the stall journal."""
    arm.call("debug.sidebar_perf", {"reset": True})
    window = arm.hang_window()
    arm.call("debug.frames", {"action": "start"})
    times, delivered = [], set()
    began = time.monotonic()
    error = None
    try:
        body(times, delivered)
    except Exception as failure:  # noqa: BLE001  one scenario's failure must not lose the others
        error = f"{type(failure).__name__}: {failure}"[:300]
    wall = time.monotonic() - began
    stats = arm.call("debug.frames", {"action": "stop", "raw": True}, timeout=120)
    counters = arm.call("debug.sidebar_perf", {"reset": False})
    stalls = full_stalls(arm, window["after"])
    hangs = arm.hang_close(window)
    row = frame_metrics(stats)
    row["host"] = host_state()  # after the window: the Mac's load and memory as the scenario ended
    frames = row.get("frames") or 0
    counts = {key: number(counters.get(key)) for key in COUNTERS if number(counters.get(key)) is not None}
    row.update({
        "wall_s": round(wall, 2), "events": len(times), "event_ms_p50": pct(times, .5), "event_ms_p95": pct(times, .95),
        "event_ms_max": pct(times, 1), "delivered_to": sorted(delivered), "counts": counts,
        "stalls": hangs.get("stalls"), "stall_ms": hangs.get("stall_ms"), "stall_max_ms": hangs.get("max_ms"),
        "stalls_over_100ms": hangs.get("over_100ms"), "max_gap_ms": hangs.get("max_gap_ms"), "stalls_lost": hangs.get("lost"),
        "stall_owners_ms": hangs.get("owners_ms"), "stalls_in_scroll": sum(1 for s in stalls if s["in_scroll"]),
        "stall_stacks": stalls[:KEPT_STALLS],
    })
    for key in ("rows_made", "rows_walked", "row_configures", "ffi_calls", "scroll_realizes"):
        row[f"{key}_per_frame"] = round(counts[key] / frames, 3) if frames and key in counts else None
    for key in ("list_reloads", "section_sets", "rebuilds"):
        row[key] = counts.get(key)
    if counts.get("main_ns") is not None:
        row["sidebar_main_ms"] = round(counts["main_ns"] / 1e6, 1)
    moves = counts.get("scroll_realizes") or 0
    row["clip_moves"], row["clip_moves_per_event"] = moves, round(moves / len(times), 3) if times else None
    if points:
        row["points_sent"], row["rows_realized"] = round(points), counts.get("row_configures") or 0
    # Did the events scroll the list: the list realizes rows on every move of its clip view. No move at all is no
    # scroll and the scenario is an error (a phased gesture handed to `scrollWheel(with:)` went to the sidebar's swipe
    # tracker and moved nothing: smoke run 20261208T015415Z-80285, 0 moves for 1,184 events). Fewer than one move per
    # four events is told as a warning: a short list stops at its ends, a long one should not.
    if not error and name not in UNPACED and moves == 0:
        error = f"the list's clip view never moved for {len(times)} scroll events: the events did not scroll it, nothing was measured"
    elif name not in UNPACED and times and moves < len(times) * MIN_MOVES_PER_EVENT:
        row["warning"] = f"the list's clip view moved {moves:g} times for {len(times)} scroll events (a list too short to travel stops at its ends)"
    if error:
        row["error"] = error
    arm.say(f"scroll_frames {name}: frames {row.get('frames')}/{row.get('expected_frames')} dropped {row.get('dropped_pct')}% "
            f"long {row.get('long_frames')} (>33 ms {row.get('very_long_frames')}) worst {row.get('worst_ms')} ms "
            f"main p95 {row.get('main_p95_ms')} ms, stalls {row.get('stalls')} ({row.get('stall_ms')} ms), "
            f"rows made/walked per frame {row.get('rows_made_per_frame')}/{row.get('rows_walked_per_frame')}"
            + (f" ERROR {error}" if error else ""))
    return row


def flick(times, delivered, arm, rounds=FLICK_ROUNDS):
    for _ in range(rounds):
        gesture(arm, FLICK[0], -FLICK[1], times, delivered)
        gesture(arm, FLICK[0], FLICK[1], times, delivered)


def fling_plan() -> list:
    """The aggressive scroll, as a fixed list of gestures (each a list of points per event; pure). A fling speeds up
    over six events to FLING_PEAK and coasts down by FLING_DECAY per event; `cut` flings stop at full speed after
    twelve events and the next gesture goes the other way at once (a direction reversal mid-fling)."""
    def one(sign, cut=False):
        rise = [FLING_PEAK * (i + 1) / 6 for i in range(6)]
        hold = [FLING_PEAK] * 6
        if cut:
            return [sign * v for v in rise + hold]
        tail, v = [], FLING_PEAK
        while v > 4:
            v *= FLING_DECAY
            tail.append(v)
        return [sign * round(v, 1) for v in rise + hold + tail]
    plan = []
    for _ in range(FLING_ROUNDS):
        for sign in (-1, 1):  # down the list, then back up
            plan += [one(sign), one(sign), one(sign, cut=True), one(-sign, cut=True), one(sign), one(sign)]
    return plan


def fling(times, delivered, arm, pointer=False):
    """The plan's events, one wheel event (no phase) per call, which AppKit scrolls on the main thread event by
    event (`discreteScrollWithEvent`, where the person's own sample of 2026-12-07 spent its scroll time). `pointer`:
    the pointer rests over the list, so each event is preceded by the pointer's own event at POINT (`debug.mouse`
    `hover`: the list's tracking area gets a mouse moved there), inside the same sixtieth of a second."""
    for deltas in fling_plan():
        for dy in deltas:
            params = {"action": "scroll", "x": POINT[0], "y": POINT[1], "dy": dy}
            began = time.perf_counter()
            if pointer:
                hovered = arm.call("debug.mouse", {"action": "hover", "x": POINT[0], "y": POINT[1]}, timeout=60)
                if hovered.get("error") or not hovered.get("delivered"):
                    raise RuntimeError(f"the pointer's event reached no tracking area at {POINT}: {str(hovered)[:160]}")
            reply = arm.call("debug.mouse", params, timeout=60)
            took = time.perf_counter() - began
            times.append(round(took * 1000, 2))
            delivered.add(str(reply.get("delivered_to") or reply.get("error") or "window"))
            rest = 1 / EVENT_HZ - took
            if rest > 0:
                time.sleep(rest)  # the event rate of the gesture, not a wait for the app


def wheel_fling(times, delivered, arm):
    fling(times, delivered, arm)


def wheel_fling_pointer(times, delivered, arm):
    try:
        fling(times, delivered, arm, pointer=True)
    finally:
        arm.call("debug.mouse", {"action": "leave"}, timeout=60)  # the pointer off the window again


FLING_POINTS = sum(abs(dy) for deltas in fling_plan() for dy in deltas)
# Points the events of a scenario ask the list to travel (reported beside the rows it realized).
POINTS_SENT = {"fling": FLING_POINTS, "wheel_fling": FLING_POINTS, "wheel_fling_pointer": FLING_POINTS, "flick": 2 * FLICK[0] * FLICK[1] * FLICK_ROUNDS, "slow": 2 * SLOW[0] * SLOW[1]}
MIN_MOVES_PER_EVENT = 0.25
SETTLE_S = 60.0


def slow(times, delivered, arm):
    gesture(arm, SLOW[0], -SLOW[1], times, delivered)
    gesture(arm, SLOW[0], SLOW[1], times, delivered)


def burst(times, delivered, arm, seconds=10.0):
    """The suite's sidebar burst steps (large-session-bench.py `combos`), back to back, no pacing."""
    def wheel(dy, count):
        began = time.perf_counter()
        reply = arm.call("debug.sidebar_wheel", {"x": POINT[0], "y": POINT[1], "dy": dy, "count": count}, timeout=60)
        times.append(round((time.perf_counter() - began) * 1000, 2))
        delivered.add(str(reply.get("hit") or reply.get("error") or "window"))
    steps = [(-400, 12)] * 6 + [(400, 12)] * 6 + [(-4000, 40), (4000, 40)] + [(-40, 3)] * 8 + [(40, 3)] * 8
    began = time.monotonic()
    while time.monotonic() - began < seconds:
        for dy, count in steps:
            wheel(dy, count)


def still(times, delivered, arm, seconds=15.0):
    """No scroll event at all: the frames of the same window under the same load, the list untouched. What the load
    alone costs, beside the scenarios that scroll."""
    time.sleep(seconds)  # the length of the window: nothing is sent


def filmed(arm, name: str, run_scenario) -> dict:
    """`run_scenario()` with the app's own window recorder on (`debug.motion` `record_*`: every frame the window
    server composites for the app's windows, as a movie, with no main-thread work per frame and no screen-recording
    grant). The movie is `<arm.out>/scroll-<name>.mov`; the scenario's row says what the recorder counted. A filmed
    scenario is for a person's eyes: its numbers are told and never gated (the recorder's own encoder runs beside it)."""
    path = os.path.join(arm.out, f"scroll-{name}.mov")
    read = lambda: arm.call("debug.motion", {"action": "record_read"}, timeout=60) or {}
    movie = {"path": path}
    try:
        started = arm.call("debug.motion", {"action": "record_start", "path": path, "seconds": 90, "mbps": 8, "rows": [], "columns": []}, timeout=60) or {}
        deadline = time.monotonic() + 10
        state = started
        while not started.get("error") and time.monotonic() < deadline:
            state = read()
            if state.get("capturing") or state.get("error"):
                break
            time.sleep(0.1)
        movie["capturing"], movie["start_error"] = bool(state.get("capturing")), started.get("error") or state.get("error")
    except Exception as failure:  # noqa: BLE001  a recorder that is not there must not lose the scenario
        movie["start_error"] = f"{type(failure).__name__}: {failure}"[:200]
    try:
        run_scenario()
    finally:
        try:
            arm.call("debug.motion", {"action": "record_stop"}, timeout=60)
            deadline = time.monotonic() + 30
            while time.monotonic() < deadline:
                state = read()
                if state.get("written") or state.get("error"):
                    break
                time.sleep(0.25)
            movie.update({key: state.get(key) for key in ("written", "frames", "complete", "idle", "encoder_not_ready", "stopped_by",
                                                          "filter", "movie_status", "error") if key in state})
            movie["bytes"] = os.path.getsize(path) if os.path.exists(path) else None
            if os.path.exists(path + ".scan"):
                os.remove(path + ".scan")  # the recorder's pixel rows: not asked for, not kept
        except Exception as failure:  # noqa: BLE001
            movie["stop_error"] = f"{type(failure).__name__}: {failure}"[:200]
    return movie


# Scenarios whose events are not one-per-call wheel events: no clip move is asked of them.
UNPACED = ("stress_burst", "stress_still")
# The filmed scenario of a scroll-only run: the stressed wheel fling once more, with the window recorder on.
FILMED = "stress_wheel_fling_filmed"


class Load:
    """What a working session does while its sidebar is scrolled: the mock chats take turns, lane chats tick, and a
    terminal tab opens and closes in the bench workspace."""

    def __init__(self, arm, seconds):
        self.arm, self.stop, self.done = arm, threading.Event(), {"ticks": 0, "tabs_opened": 0, "tabs_closed": 0, "errors": []}
        self.driver, self.log = arm.start_turns(seconds, "scroll_frames")
        self.worker = threading.Thread(target=self.background, daemon=True)
        self.worker.start()

    def background(self):
        arm, done, turn = self.arm, self.done, 0
        while not self.stop.is_set():
            reply = arm.call("debug.scale_fixture", {"tick": arm.opts.tick_lanes})
            done["ticks"] += 0 if reply.get("error") else 1
            turn += 1
            if turn % 8 == 0:  # about every 2 s: a tab made, the next round it is closed
                opened = arm.act("newSurface")
                if opened.get("error"):
                    done["errors"] = (done["errors"] + [str(opened["error"])[:160]])[:4]
                else:
                    done["tabs_opened"] += 1
            elif turn % 8 == 4 and done["tabs_opened"] > done["tabs_closed"]:
                closed = arm.act("closeTab")
                if not closed.get("error"):
                    done["tabs_closed"] += 1
            self.stop.wait(0.25)

    def end(self) -> dict:
        self.stop.set()
        self.worker.join(20)
        while self.done["tabs_opened"] > self.done["tabs_closed"]:  # the bench workspace as it was
            if self.arm.act("closeTab").get("error"):
                break
            self.done["tabs_closed"] += 1
        turns = self.arm.end_turns(self.driver, self.log, wait=5) if self.driver else None
        return dict(self.done, turns={k: (turns or {}).get(k) for k in ("turns", "failed", "cut", "exit")},
                    mock_chats=self.arm.report["agents"].get("chats"))


def run(arm) -> dict:
    out: dict = {"how_counted": "debug.frames display-link ticks on the main thread; dropped = refreshes that passed "
                                "with no tick; long = an interval of 2+ refresh periods; one debug.mouse scroll event "
                                "per call at 60 Hz with no phase (a wheel event), delivered to the view under the point",
                 "gestures": {"flick": {"events_each_way": FLICK[0], "points_per_event": FLICK[1], "rounds": FLICK_ROUNDS},
                              "slow": {"events_each_way": SLOW[0], "points_per_event": SLOW[1]}, "event_hz": EVENT_HZ,
                              "fling": {"gestures": len(fling_plan()), "events": sum(len(g) for g in fling_plan()),
                                        "peak_points_per_event": FLING_PEAK, "decay": FLING_DECAY, "rounds": FLING_ROUNDS}},
                 "scenarios": {}}
    rows = out["scenarios"]
    arm.ensure_targets("scroll_frames")
    to_top(arm)
    # Does the gesture move this list at all: thirty events down, the clip view's moves counted, where the list is read
    # before and after, and back to the top. Straight after the seed 4 of 6 apps did not move for these first thirty
    # events and scrolled in every scenario after them (run 20261208T024238Z-4692; base, 531a457 and tip alike), so a
    # list that does not move is tried again in the ways that tell why: `frame_probe` with the frame probe's display
    # link running, as every scenario has it; `up_first` after thirty events up, for a list that sat at its bottom
    # end; then plainly every few seconds up to SETTLE_S. Told, not judged: each scenario fails by itself when its
    # events never moved the clip view.
    tries, began = [], time.monotonic()
    for how in ("plain", "frame_probe", "up_first", *["again"] * 12):
        before, at_rest = top_rows(arm), list_probe(arm)
        up_moves = None
        if how == "up_first":
            arm.call("debug.sidebar_perf", {"reset": True})
            gesture(arm, 30, FLICK[1], [], set())
            up_moves = number((arm.call("debug.sidebar_perf", {"reset": False}) or {}).get("scroll_realizes"))
        if how == "frame_probe":
            arm.call("debug.frames", {"action": "start"})
        arm.call("debug.sidebar_perf", {"reset": True})
        reached: set = set()
        gesture(arm, 30, -FLICK[1], [], reached)
        time.sleep(0.5)
        if how == "frame_probe":
            arm.call("debug.frames", {"action": "stop"}, timeout=120)
        moved, scrolled = top_rows(arm), list_probe(arm)
        counted = arm.call("debug.sidebar_perf", {"reset": False}) or {}
        to_top(arm)
        tries.append({"how": how, "at_s": round(time.monotonic() - began, 1), "clip_moves": number(counted.get("scroll_realizes")),
                      "clip_moves_up": up_moves, "rows_changed": bool(before and moved and before != moved),
                      "delivered_to": sorted(reached), "at_rest": at_rest, "after_events": scrolled})
        if tries[-1]["clip_moves"] or time.monotonic() - began > SETTLE_S:
            break
        if how == "again":
            time.sleep(3.0)
    out["moves_the_list"] = {"top_before": before, "top_after_30_events": moved, "moved": bool(tries[-1]["clip_moves"]),
                             "rows_changed": tries[-1]["rows_changed"], "tries": tries}
    arm.say(f"scroll_frames: thirty events moved the clip view: {out['moves_the_list']['moved']} at try {len(tries)} "
            f"({tries[-1]['how']}, {tries[-1]['at_s']} s); tries: "
            + "; ".join(f"{t['how']} moves {t['clip_moves']}" + (f" (up {t['clip_moves_up']})" if t['clip_moves_up'] is not None else "")
                        + f" first row y {t['at_rest'].get('first_row_window_y')} -> {t['after_events'].get('first_row_window_y')}"
                        f" selected y {t['at_rest'].get('selected_window_y')} rows {t['at_rest'].get('rows')}/{t['at_rest'].get('with_view')}"
                        for t in tries[:4]))

    spec = str(getattr(arm.opts, "scroll_host_load", "") or "")
    if spec:
        out["host_load"] = host_load_start(arm, spec)
    try:
        def scenario(name, body, points=None):
            to_top(arm)
            rows[name] = measured(arm, name, lambda times, delivered: body(times, delivered, arm),
                                  points if points is not None else POINTS_SENT.get(getattr(body, "__name__", "")))

        scenario("idle_wheel_fling", wheel_fling)
        scenario("idle_flick", flick)
        scenario("idle_slow", slow)
        if arm.report["agents"].get("chats"):
            # The chats take turns for the whole stressed block: longer on a loaded Mac (the same events take longer)
            # and in a scroll-only run (two scenarios more: the control and the filmed one).
            load = Load(arm, 420 if spec else 300 if getattr(arm.opts, "scroll_only", False) else 220)
            try:
                time.sleep(4)  # the first turns have started
                for name, body in (("stress_wheel_fling", wheel_fling), ("stress_wheel_fling_pointer", wheel_fling_pointer),
                                   ("stress_flick", flick), ("stress_slow", slow), ("stress_burst", burst), ("stress_still", still)):
                    scenario(name, body)
                    rows[name]["turns_still_running"] = load.driver.poll() is None  # the chats were taking turns to its end
                if getattr(arm.opts, "scroll_only", False):
                    # A scroll-only run is an investigation: its last stressed scenario is the headline again, filmed.
                    movie = filmed(arm, FILMED, lambda: scenario(FILMED, wheel_fling))
                    if FILMED in rows:
                        rows[FILMED]["movie"] = movie
                        rows[FILMED]["turns_still_running"] = load.driver.poll() is None
            finally:
                out["load"] = load.end()
        else:
            out["stress_not_measured"] = "no mock chat in this arm (no mock agent was built): nothing streams"
        arm.ensure_targets("scroll_frames collapsed")
        folded = arm.act("workspaceGroup.collapseAll", focus=True)
        if folded.get("error"):
            rows["collapsed_flick"] = {"frames": None, "error": f"workspaceGroup.collapseAll: {str(folded['error'])[:200]}"}
        else:
            time.sleep(1)
            collapsed = list_probe(arm)  # how long the list is with every group collapsed: one that fits cannot scroll
            scenario("collapsed_flick", lambda times, delivered, a: flick(times, delivered, a, rounds=1))
            rows["collapsed_flick"]["list"] = collapsed
            arm.act("workspaceGroup.expandAll", focus=True)
            time.sleep(1)
        pinned = []
        for ref in [r for r in arm.created if r not in (arm.bench_ws, arm.far_ws)][:5]:
            if not arm.act("palette.toggleWorkspacePin", target=f"workspace:{ref}", focus=False).get("error"):
                pinned.append(ref)
        if pinned:
            time.sleep(1)
            scenario("pinned_flick", lambda times, delivered, a: flick(times, delivered, a, rounds=1))
            rows["pinned_flick"]["pinned"] = len(pinned)
            for ref in pinned:
                arm.act("palette.toggleWorkspacePin", target=f"workspace:{ref}", focus=False)
        else:
            rows["pinned_flick"] = {"frames": None, "error": "no workspace could be pinned by target"}
    finally:
        if spec:
            host_load_stop(arm, out["host_load"])
    to_top(arm)
    arm.ensure_targets("the end of scroll_frames")
    with open(os.path.join(arm.out, "scroll-frames.json"), "w") as handle:
        json.dump(out, handle)
    # The report keeps the frames' strip of the headline scenarios only (two numbers per frame, a few thousand frames).
    for name, row in rows.items():
        if name not in ("stress_wheel_fling", "stress_wheel_fling_pointer", "idle_wheel_fling", FILMED):
            row.pop("per_frame", None)
    out["summary"] = summary(rows)
    return out


def summary(rows: dict) -> dict:
    """The gated numbers of each scenario, flat (pure)."""
    return {name: {} if row.get("error") else {key: row.get(key) for key in ("frames", "expected_frames", *GATED) if number(row.get(key)) is not None}
            for name, row in rows.items() if isinstance(row, dict) and name != FILMED}


def after_relaunch(arm, began) -> dict:
    """The flick right after the relaunched app lists the session: the first scroll of a person's morning."""
    to_top(arm)
    row = measured(arm, "launch_flick", lambda times, delivered: flick(times, delivered, arm, rounds=1))
    row["seconds_after_launch_began"] = round(time.monotonic() - began, 1)
    row.pop("per_frame", None)
    to_top(arm)
    return {"scenarios": {"launch_flick": row}, "summary": summary({"launch_flick": row})}


def median_of(values):
    values = [v for v in values if number(v) is not None]
    return statistics.median(values) if values else None
