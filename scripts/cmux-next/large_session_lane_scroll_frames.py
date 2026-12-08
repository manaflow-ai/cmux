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

Which path the scroll takes into the app (`input`). An app from before its debug scroll verbs were sent through
`NSApp.sendEvent` (2026-12-08) hands the event straight to the view as said above, past `sendEvent` and every local
event monitor of the app: the interactivity policy that holds background work back while a person scrolls, the New Tab
spare pool's warm that every scroll pushes back, the hover cards' dismissal. That is the SHORT path: frames of a scroll
the app did not treat as a person's, with held-back work free to run during it. An app with the change sends the event
where a person's scroll enters: the APP path. The lane proves which, per side, outside every measured window:
`debug.input_dispatch` (an app without it is on the short path) read before and straight after the precheck's thirty
events must show `dispatched.scrolls` risen by the events sent and `interacting` true, and every scenario's own events
are counted the same way before and after its window (`input`, `input_warning`). A side whose path could not be proved
is `unknown`. Sides on different paths are never compared (large_session_summary.scroll_gate): not judged, never a pass.

The New Tab spare pool against the scroll (`spare_pool`, every scenario). The load opens and closes a tab every 2 s and
the pool fits and warms spares for the next one. Its stalls (the journal's `NewTabSparePool.*` tag, or one of the
pool's functions on the stack) are placed against the scenario's events by the journal's own clock: begun before the
first event (and how many ms of it the scroll then waited behind), during the scroll (and how soon after an event:
on the app path every scroll pushes the pool's warm back, so a warm that begins a few ms after an event was not held),
or after the last. The lane's first event is sent when the app has just answered a call, so it cannot begin a scroll
in the middle of a block as a hand can: what it sees is the pool's work that begins while events arrive.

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
                                 a still pointer. Against stress_wheel_fling it is the cost of hover during a scroll.
                                 When it ends the pointer is taken off the list (`pointer_off`): `leave` alone moved
                                 only the layout's pointer, the hover cards kept POINT as the pointer for the rest of
                                 the run (the Mac's own pointer never moves), and a card that opened at a rest was
                                 laid out again on every later scroll tick, which a person's wheel never pays (a real
                                 wheel event dismisses the card; the short path's is handed straight to the view). Found by
                                 the scroll-after probe, run 20261208T055428Z-54457: 20.2 % dropped with the card
                                 against 4.0 % without, for the same flick. Every row now says whether a card showed
                                 or was laid out inside it (`hover_card`), and one that did is flagged (`card_warning`)
  idle_flick, idle_slow,         a steady scroll down and back: 180 pt per event (10,800 pt/s) and 10 pt per event
  stress_flick, stress_slow      (600 pt/s), idle and under the same load
  stress_burst                   the suite's sidebar burst steps (flings, jumps, short scrolls; `debug.sidebar_wheel`,
                                 many events per call, sent back to back) under the same load, with frames
  stress_still                   the control: 15 s under the same load with no scroll event, the list untouched. What
                                 the load alone costs in frames (it runs last: the load grows over its window, so it
                                 is compared with the scenarios beside it, not with the first)
  stress_wheel_fling_late,       appended 2026-12-08 after everything compared, in the same load window: the first
  stress_still_late              fling's events again (is the first fling mild because it is first: the load grows over
                                 its window), then a minute with no scroll event, told per 15 s slice. During its last
                                 slice the app is sampled (`/usr/bin/sample`, 1 ms): the main thread's time by the
                                 app's function that started the work and by the one it was in (`main_thread_sample`),
                                 which names the short intervals the stall journal does not record. The main
                                 thread is the one whose stack holds AppKit's run of the app, never one chosen by
                                 its name; a thread whose idle + busy is not the sampled window within 5% fails the
                                 side (`sample_failed`: tables withheld, the check never passes; the frames stay)
  stress_wheel_fling_filmed      scroll-only runs: the stressed wheel fling once more with the app's own window recorder
                                 on (`debug.motion` `record_*`), the movie beside the report; told, never gated
  collapsed_flick                every group collapsed (`workspaceGroup.collapseAll`), then expanded again
  pinned_flick                   five workspaces pinned (`palette.toggleWorkspacePin`), then unpinned
  after_load_flick               the same one-round flick with nothing pinned, straight after: beside pinned_flick it
                                 says what the pins cost, beside idle_flick what the load before it left behind
  between_ramps_still,           a second ramp, last in the lane, when the app is at rest again (15 s
  ramp2_still,                   stills with no load until one drops under 5% of its refreshes, at most four): the
  ramp2_wheel_fling              load started again and the order reversed, the still first (4 s in, where the first
                                 window has the fling), then the fling. Not the first ramp: the app has been through
                                 the first window's tabs and turns. Told, never gated
  after_relaunch.launch_flick    the flick as soon as the relaunched app lists the session (the relaunch phase)
The stressed wheel fling is the headline: a person's session is never idle. Every scenario also names who held the
main thread in its stalls (`stall_owners`: owner, stalls, ms), from the stacks the journal kept, named with the run's
dSYMs (`--symbols`): the owner is the app's function the main thread was in, with the function that started the work.

A loaded host (`--scroll-host-load CPU,MEM_GIB`, off by default): every scenario above with the Mac itself busy, CPU
one-core spinners and a process that holds memory at the `warn` pressure level (large_session_host_load.py). It asks
whether a busy Mac alone drops the frames, with the app unchanged. The load starts and ends inside the lane, the lane
waits for the Mac to recover before it returns, and `host_load` in the result says what the Mac was before, during
and after. Each scenario's `host` holds the load average, pressure level and swap as it ended, loaded or not.
"""

from __future__ import annotations

import json, os, statistics, subprocess, sys, threading, time

POINT = (120, 400)          # window points from the top left: over the sidebar's list, as the suite's wheel calls
OFF_LIST = (700, 400)       # over the pane, when the app names no focused pane: off every row
EVENT_HZ = 60.0             # a trackpad's event rate
FLICK = (240, 180.0)        # events each way, points per event: 43,200 pt in 4 s (1,500 rows of about 30 pt)
SLOW = (300, 10.0)          # 3,000 pt in 5 s
FLICK_ROUNDS = 2
FLING_PEAK, FLING_DECAY, FLING_ROUNDS = 400.0, 0.92, 2  # points per event at full speed; the coast; down-and-up rounds
STACK_FRAMES = 48           # frames kept of each stall's stack (innermost first); the journal holds the whole stack
KEPT_STALLS = 24            # stalls kept with their stacks per scenario, longest first
OWNERS_KEPT = 12            # rows of a scenario's stall-owner table
SLICE_S = 15.0              # a long still is told per slice of this length
STILL_LATE_S, SAMPLE_S = 60.0, 13  # the late still; the seconds of its last slice the app is sampled for
SAMPLE_ROWS = 15            # rows of the sample's tables
# The main thread of a sample is the one whose stack holds AppKit's run of the app. Never a thread's name: a bench app's
# main thread is named by Chromium ("CrBrowserMain") and its watchdog thread has "main-thread" in its own name, and a
# parser that went by the name read the watchdog (run 20261208T061934Z-64565).
APP_RUN = ("NSApplicationMain", "-[NSApplication run]")
SAMPLE_SUM_PCT = 5.0        # the read thread's idle + busy must be the sample's window within this share, or the side fails
# The tool's own cycle on a process with next to nothing to stop and walk, asked for a sample every 1 ms (mini-cmux14,
# 2026-12-08: 8,213 samples in 13.03 s; 3,522 in 6.01 s; 3,506 in 6.05 s). A larger process's longer cycle is, by this
# estimate, the time the app is stopped for each sample.
SAMPLE_SMALL_CYCLE_MS = (1.59, 1.73)
# A stall of a sampled window that is the sampling tool's, not the app's: `/usr/bin/sample` holds the app stopped
# while it reads a binary it has not read before, and the app's watchdog then sees its main thread stand still. Seen
# 2026-12-08 on five sides, each the first sampled side of an app on that Mac: 2,163 to 2,711 ms long with 13 to 29 ms
# of them on the CPU, and about a thousand samples fewer than a side without it. A stall the app made itself burns
# CPU or waits far less long: a second or more with under 5 % of it on the CPU is the tool's.
SAMPLER_STOP_MS = 1000.0
SAMPLER_STOP_CPU_PCT = 5.0
# The New Tab spare pool's work in a stall: the journal's tag (`NewTabSparePool.fit`, `.warm`, `.refill`, ...) or one of the
# pool's functions on the stack. A scroll that enters by the app's own event path pushes the pool's warm back
# (AgentPaneSpareWarm.watchInput, a local event monitor); the short path's scroll did not.
SPARE_TAG, SPARE_WORDS = "NewTabSparePool", ("NewTabSparePool", "AgentPaneSpare", "NewTabSpareFrames")
SPARE_EACH = 16             # the pool's stalls of a scenario kept one by one, in the order they began
# The app's own images: a frame of one of these is the app's code (named by the run's dSYMs, or `Image +0xoffset`).
APP_IMAGES = ("CmuxNextApp", "libcmux_app_ffi.dylib", "cmux")
# The app's frame scheduler and actor hops: every frame-driven piece of work enters through them, so they say nothing
# about whose work it is. The first function of the app past these is "what started the work".
PLUMBING = ("FrameScheduler.", "FrameClient.", "FrameBatchQueue.", "MainFrameBudget.", "MainActor.assumeIsolated",
            "LayoutRootView.runStillWork")
# Code in the app's image that is nobody's function: value witnesses, outlined copies, the standard library's generics
# specialized into the app, Rust's core and alloc. An owner is the app's function around them.
HELPERS = ("destroy for ", "initializeWith", "assignWith", "outlined ", "value witness", "type metadata", "__swift", "swift_",
           "dynamic_cast", "Set.", "Dictionary.", "Array.", "ContiguousArray.", "ArraySlice.", "_Native", "__Raw", "_ArrayBuffer",
           "_ContiguousArrayBuffer", "Sequence.", "Collection.", "MutableCollection.", "RangeReplaceableCollection.",
           "BidirectionalCollection.", "String.", "Substring.", "Hasher.", "Optional.", "Range.", "ClosedRange.", "Unsafe",
           "ManagedBuffer", "KeyPath", "Task.", "TaskGroup.", "CheckedContinuation", "withUnsafe", "withExtendedLifetime",
           "_$LT$", "core::", "alloc::", "std::", "hashbrown::", "<core::", "<alloc::", "<std::", "objc_", "DYLD-STUB$$")
# Leaves of a sampled stack that are a wait, not work (the thread is parked in the kernel).
WAITS = ("mach_msg2_trap", "mach_msg_overwrite", "__psynch_cvwait", "__psynch_mutexwait", "semaphore_wait_trap",
         "semaphore_timedwait_trap", "__ulock_wait", "__ulock_wait2", "kevent_id", "kevent64", "__semwait_signal")
COUNTERS = ("rows_made", "rows_walked", "row_configures", "scroll_realizes", "row_maps", "row_patches", "row_invalidations",
            "ffi_calls", "list_reloads", "section_sets", "rebuilds", "layout_rows", "row_cache_rows", "row_frames",
            "row_views_made", "row_contents_made", "stuck_header_updates", "viewport_rows", "layout_rows_sent",
            "layout_rows_read", "layout_seeds", "main_ns", "mirror_ns",
            # Kept beside the others, read by no row: of the row maps how many gave an equal row, and in how many frame
            # batches they came; the last three only where the app counts them (an app without one keeps none).
            "row_maps_unchanged", "row_flushes", "row_batch_runs", "snapshot_rows", "snapshot_rows_main")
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
                    "verdict": record.get("verdict"), "depth": len(frames), "frames": frames,  # whole: cut to STACK_FRAMES once owned
                    "start_uptime_ns": number(record.get("start_uptime_ns")),
                    "in_scroll": any(word in f for f in frames for word in ("scrollWheel", "NSScrollView", "NSClipView", "ScrollingBehavior"))})
    return sorted(out, key=lambda r: -r["ms"])


def uptime_ns() -> int:
    """`CLOCK_UPTIME_RAW` now: the clock the watchdog stamps a stall's start with."""
    clock = getattr(time, "CLOCK_UPTIME_RAW", None)
    return time.clock_gettime_ns(clock) if clock is not None else time.monotonic_ns()


def app_function(frame: str) -> str | None:
    """The app's function a frame is in, without its arguments, closures and line (pure): `Type.method`, or
    `Image +0xoffset` for a frame of the app no dSYM named. None for a frame of the system, and for a thunk (it names
    no function), an `@objc` entry (the method itself is the frame inside it, and atos names an unnamed one after
    its neighbour) and the runtime's helpers (HELPERS). Frames are the journal's (`Image symbol + n`,
    `Image +0xoffset`) or atos lines (`symbol (in Image) (File.swift:n)`)."""
    import re
    text = str(frame).strip()
    named = re.match(r"(.*?)\s+\(in (%s)\)" % "|".join(re.escape(i) for i in APP_IMAGES), text)
    if named:
        name = named.group(1).strip()
    else:
        raw = re.match(r"(%s) (.+)$" % "|".join(re.escape(i) for i in APP_IMAGES), text)
        if not raw:
            return None
        if raw.group(2).startswith("+0x"):
            return text.split(" (")[0]
        name = re.sub(r" \+ \d+$", "", raw.group(2)).strip()
    if not name or name == "???" or name.startswith("@objc "):
        return None
    for _ in range(12):
        before = name
        name = re.sub(r"^(partial apply forwarder for |partial apply for |specialized |merged |static |"
                      r"generic specialization <.*?> of |\(\d+\) (await|suspend) resume partial function for )", "", name)
        if name.startswith("protocol witness for "):
            name = name[len("protocol witness for "):].split(" in conformance ")[0]
        if re.match(r"^(implicit closure|closure|[A-Za-z_][\w]*) #\d+ ", name) and " in " in name:
            name = name.split(" in ", 1)[1]
        if name == before:
            break
    if "thunk " in name or name.startswith("thunk") or name in ("main", "start") or name.startswith(HELPERS) or "__rust_" in name:
        return None  # (`__rust_alloc`, `__rust_realloc`: the allocator's entries, under whatever mangling)
    name = re.sub(r"<[^<>]*>$", "", re.sub(r"\(.*$", "", name)).strip()
    return name or None


def app_path(frames_outermost_first: list) -> list:
    """The app's functions of one stack, outermost first (pure): everything up to AppKit's event loop is left out
    (`main` is the app's own and starts nothing), thunks are left out."""
    frames = [str(f) for f in frames_outermost_first]
    entry = max((i for i, f in enumerate(frames) if "NSApplication run]" in f or "NSApplicationMain" in f), default=-1)
    return [name for name in (app_function(f) for f in frames[entry + 1:]) if name]


def owner_of(frames_outermost_first: list) -> tuple:
    """(where, started_by) of one stack (pure): the app's innermost function (where the main thread was) and the first
    function of the app under the run loop that is not the frame scheduler's own (what started the work). A stack with
    no frame of the app is owned by the system frame it was in."""
    path = app_path(frames_outermost_first)
    if not path:
        leaf = next((str(f) for f in reversed(frames_outermost_first) if not str(f).startswith("libsystem_kernel")), "")
        import re
        leaf = re.sub(r"\s+\+ ?(0x[0-9a-f]+|\d+).*$", "", leaf).strip()
        return f"no app frame: {leaf[:90] or 'no frames'}", "no app frame"
    started = next((name for name in path if not name.startswith(PLUMBING)), path[0])
    return path[-1], started


def stall_owners(stalls: list) -> list:
    """Who held the main thread in a window's stalls (pure): [{"owner", "stalls", "ms", "cpu_ms", "started_by",
    "journal_owners"}], longest first. `stalls` are `full_stalls` rows (frames innermost first, named when the run had
    dSYMs). `cpu_ms` far under `ms` is a wait, close to it is work."""
    table: dict = {}
    for stall in stalls:
        where, started = owner_of(list(reversed(stall.get("frames") or [])))
        entry = table.setdefault(where, {"owner": where, "stalls": 0, "ms": 0.0, "cpu_ms": 0.0, "started_by": {}, "journal_owners": {}})
        entry["stalls"] += 1
        entry["ms"] = round(entry["ms"] + (stall.get("ms") or 0), 1)
        entry["cpu_ms"] = round(entry["cpu_ms"] + (stall.get("cpu_ms") or 0), 1)
        entry["started_by"][started] = round(entry["started_by"].get(started, 0) + (stall.get("ms") or 0), 1)
        tag = str(stall.get("owner") or "none")
        entry["journal_owners"][tag] = round(entry["journal_owners"].get(tag, 0) + (stall.get("ms") or 0), 1)
    rows = sorted(table.values(), key=lambda r: -r["ms"])
    for row in rows:
        row["started_by"] = dict(sorted(row["started_by"].items(), key=lambda item: -item[1])[:4])
    return rows[:OWNERS_KEPT]


def slice_rows(per_frame: list, refresh: float, stalls: list, began_ns: int | None, slice_s: float = SLICE_S) -> list:
    """One window told per slice of `slice_s` (pure): the frames that began in each slice, their dropped refreshes,
    and the stalls that began in it (by the journal's own clock, when the window's start was read on it)."""
    out: list = []
    clock = 0.0
    # A tail shorter than a quarter of a slice (the window ends a little after its last whole slice) belongs to the
    # slice before it: a "slice" of a few frames says nothing.
    span = slice_s * 1000
    total = sum(interval for interval, _ in per_frame)
    whole = max(1, int(total / span) + (1 if total - int(total / span) * span >= span / 4 else 0)) if span > 0 else 1
    for interval, busy in per_frame:
        index = min(int(clock / span), whole - 1)
        while len(out) <= index:
            out.append({"slice": len(out) + 1, "from_s": round(len(out) * slice_s, 1), "frames": 0, "dropped_slots": 0, "worst_ms": 0.0,
                        "main_ms": 0.0, "stalls": 0, "stall_ms": 0.0})
        row = out[index]
        slots = max(1, int(interval / refresh + 0.5)) if refresh > 0 else 1
        row["frames"] += 1
        row["dropped_slots"] += slots - 1
        row["worst_ms"] = max(row["worst_ms"], interval)
        row["main_ms"] += busy or 0
        clock += interval
    for stall in stalls:
        start = stall.get("start_uptime_ns")
        if not began_ns or not start or not out:
            continue
        row = out[min(len(out) - 1, max(0, int((start - began_ns) / 1e9 / slice_s)))]
        row["stalls"] += 1
        row["stall_ms"] = round(row["stall_ms"] + (stall.get("ms") or 0), 1)
    for row in out:
        expected = row["frames"] + row["dropped_slots"]
        row["dropped_pct"] = round(row["dropped_slots"] * 100 / expected, 2) if expected else None
        row["main_ms_per_frame"] = round(row.pop("main_ms") / row["frames"], 3) if row["frames"] else None
        row["worst_ms"] = round(row["worst_ms"], 1)
        if not began_ns:
            row["stalls"] = row["stall_ms"] = None  # not placed: the window's start was not read on the journal's clock
    return out


def sample_stacks(text: str) -> dict:
    """The main thread of a `/usr/bin/sample` report as stacks (pure): {"samples", "stacks": [[count, [frame, ...]]]},
    frames outermost first, `count` the samples that ended in that frame. A frame is `Image symbol`, or
    `Image +0xoffset` for one the tool could not name (a bench build is stripped; the run's dSYMs name it).
    The main thread is chosen by its stack, never by its name: the thread that holds `NSApplicationMain` or
    `-[NSApplication run]` (`chosen_by`: "stack"); a report in which no thread does gives the first thread of the
    process (`chosen_by`: "first thread"), which is how the tool orders them. `thread_samples` is that thread's own
    count, `process_samples` the most any thread has (the samples the tool took), `accounted` the samples the stacks
    read here hold: `sample_sum` checks the three against the window."""
    import re
    graph = text.split("Call graph:", 1)[-1].split("\nTotal number in stack", 1)[0].splitlines()
    line_of = re.compile(r"^([ +!:|]*?)(\d+) (\S.*)$")
    rows = []
    for line in graph:
        found = line_of.match(line)
        if found:
            rows.append((len(found.group(1)), int(found.group(2)), found.group(3)))
    threads = [i for i, (_, _, what) in enumerate(rows) if what.startswith("Thread_")]
    if not threads:
        return {"samples": 0, "stacks": [], "error": "no thread in the sample's call graph"}
    ends = {i: next((j for j in threads if j > i), len(rows)) for i in threads}
    running_the_app = [i for i in threads if any(word in rows[k][2] for k in range(i + 1, ends[i]) for word in APP_RUN)]
    first = running_the_app[0] if running_the_app else threads[0]
    last = ends[first]

    def label(what: str) -> str:
        found = re.match(r"^(.*?)\s+\(in ([^)]+)\)(.*)$", what)
        if not found:
            return what[:160]
        symbol, image, rest = found.group(1).strip(), found.group(2), found.group(3)
        if symbol == "???":
            offset = re.search(r"load address 0x[0-9a-f]+ \+ (0x[0-9a-f]+)", rest)
            return f"{image} +{offset.group(1)}" if offset else f"{image} ???"
        return f"{symbol} (in {image})" if image in APP_IMAGES else f"{image} {symbol}"[:200]

    stacks, path = [], []  # path: [(indent, count, label, children's samples)]

    def close(until: int) -> None:
        while path and path[-1][0] >= until:
            _, count, name, below = path.pop()
            if count - below > 0:  # the samples that ended in this frame: its own, not its callees'
                stacks.append([count - below, [entry[2] for entry in path] + [name]])

    for indent, count, what in rows[first + 1:last]:
        close(indent)
        if path:
            path[-1][3] += count
        path.append([indent, count, label(what), 0])
    close(-1)
    return {"samples": rows[first][1], "thread": rows[first][2][:80], "stacks": stacks,
            "chosen_by": "stack" if running_the_app else "first thread", "threads_running_the_app": len(running_the_app),
            "thread_index": threads.index(first), "threads": len(threads), "thread_samples": rows[first][1],
            "process_samples": max(rows[i][1] for i in threads), "accounted": sum(count for count, _ in stacks)}


def sample_table(stacks: list, samples: int, seconds: float, rows: int = SAMPLE_ROWS) -> dict:
    """The main thread's sampled time by the app's function (pure). `samples` is the samples the tool took in
    `seconds` (the most any thread has), so each is `seconds / samples` of the thread's time (the tool takes about
    0.55 samples a millisecond when asked for one). `idle_ms`: parked in the run loop with no function of the app above
    it. `busy_ms`: every other sample read, counted (not the window less the idle), so `idle_ms + busy_ms` is what the
    stacks read here account for and `sample_sum` can hold it against the window. `by_first_app_frame`: the function
    that started the work (past the frame scheduler's own); `by_deepest_app_frame`: the function the thread was in;
    `no_app_frame`: work under the run loop with no frame of the app, by its two outermost frames under the loop.
    `waiting_ms` of a row is the part parked in the kernel under that function (a wait, not work)."""
    each = seconds * 1000 / samples if samples else 0.0
    idle = 0.0
    first: dict = {}
    deep: dict = {}
    none: dict = {}
    for count, frames in stacks:
        ms = count * each
        waiting = any(frames[-1].endswith(word) for word in WAITS) if frames else False
        path = app_path(frames)
        if not path:
            if waiting:
                idle += ms
                continue
            entry = max((i for i, f in enumerate(frames) if "__CFRunLoopRun" in f), default=-1)
            key = " > ".join(f[:70] for f in frames[entry + 1:entry + 3]) or "no frames"
            none[key] = none.get(key, 0.0) + ms
            continue
        for table, key in ((first, next((n for n in path if not n.startswith(PLUMBING)), path[0])), (deep, path[-1])):
            row = table.setdefault(key, {"frame": key, "ms": 0.0, "waiting_ms": 0.0})
            row["ms"] += ms
            row["waiting_ms"] += ms if waiting else 0.0
    busy = sum(none.values()) + sum(r["ms"] for r in first.values())
    top = lambda table: [dict(frame=r["frame"], ms=round(r["ms"], 1), waiting_ms=round(r["waiting_ms"], 1),  # noqa: E731
                              pct_of_busy=round(r["ms"] * 100 / busy, 1) if busy else None)
                         for r in sorted(table.values(), key=lambda r: -r["ms"])[:rows]]
    return {"samples": samples, "ms_per_sample": round(each, 3), "sampled_ms": round(samples * each, 1), "idle_ms": round(idle, 1),
            "busy_ms": round(busy, 1), "app_ms": round(sum(r["ms"] for r in first.values()), 1),
            "by_first_app_frame": top(first), "by_deepest_app_frame": top(deep),
            "no_app_frame": [{"frame": k, "ms": round(v, 1)} for k, v in sorted(none.items(), key=lambda item: -item[1])[:8]]}


def sample_window(said: list) -> float | None:
    """The seconds the tool sampled for, by its own two lines as the lane heard them (pure): `said` is
    [(monotonic seconds, line)]. None when either line was not heard."""
    began = next((at for at, line in said if line.startswith("Sampling process")), None)
    ended = next((at for at, line in said if line.startswith("Sampling completed")), None)
    return round(ended - began, 3) if began is not None and ended is not None and ended > began else None


def sample_sum(table: dict, asked_s: float, window_s: float | None, within_pct: float = SAMPLE_SUM_PCT) -> dict:
    """Whether the thread that was read adds up to the sample's window (pure). `idle_plus_busy_ms` is the samples the
    stacks account for, each worth the window the tool took (`window_s`, timed by the lane from the tool's own lines;
    the asked one when not timed) over the samples the tool took. It is off the asked window when the stacks lost or
    doubled samples, when the thread read has fewer samples than the process (it did not live through the window: not
    the main thread), or when the tool sampled for another time than asked. `ok` is within `within_pct` of the asked
    window. What it does NOT catch: a wrong thread that lived through the whole window (the watchdog thread adds up
    too); `sample_stacks` choosing by the stack is the guard for that."""
    asked = asked_s * 1000
    total = (number(table.get("idle_ms")) or 0.0) + (number(table.get("busy_ms")) or 0.0)
    off = round((total - asked) * 100 / asked, 2) if asked else None
    return {"asked_ms": round(asked, 1), "window_ms": round(window_s * 1000, 1) if window_s else None,
            "window": "timed from the tool's own lines" if window_s else "as asked, not timed",
            "idle_plus_busy_ms": round(total, 1), "off_pct": off, "within_pct": within_pct,
            "ok": off is not None and abs(off) <= within_pct}


def sampler_cost(sample: dict) -> dict | None:
    """What the sampler itself cost the slice it ran in (pure): an ESTIMATE FROM COUNTS, never a measurement. The app is
    stopped while each sample is taken; the estimate is this sample's cycle (`ms_per_sample`) less the tool's cycle on
    a small process, as a range (`SAMPLE_SMALL_CYCLE_MS`, another Mac of the same kind). `at_most_pct` is the bound the
    tool itself gives: it leaves the app 1 ms of run time between samples. None when no sample was read."""
    cycle, samples = number(sample.get("ms_per_sample")), number(sample.get("samples"))
    if not cycle or not samples:
        return None
    low, high = (max(0.0, cycle - small) for small in sorted(SAMPLE_SMALL_CYCLE_MS, reverse=True))
    return {"what": "estimate from sample counts, not measured: the app is stopped while each sample is taken",
            "ms_per_sample": cycle, "small_process_ms_per_sample": list(SAMPLE_SMALL_CYCLE_MS),
            "app_stopped_ms_per_sample": [round(low, 2), round(high, 2)],
            "app_stopped_ms": [round(low * samples), round(high * samples)],
            "app_stopped_pct_of_sampled_time": [round(low * 100 / cycle, 1), round(high * 100 / cycle, 1)],
            "at_most_pct": round(max(0.0, cycle - 1.0) * 100 / cycle, 1),
            "note": "this slice's dropped % is not comparable with a slice that was not sampled"}


def sampler_stops(stalls: list | None) -> list:
    """The stalls that are the sampling tool holding the app stopped (pure): SAMPLER_STOP_MS or longer with under
    SAMPLER_STOP_CPU_PCT % of it on the CPU. [{"sequence", "ms", "cpu_ms", "journal_owner"}]; a stall with no CPU
    figure is never one (it cannot be told from the app's own)."""
    out = []
    for stall in stalls or []:
        ms, cpu = number(stall.get("ms")), number(stall.get("cpu_ms"))
        if ms is not None and cpu is not None and ms >= SAMPLER_STOP_MS and cpu * 100 < SAMPLER_STOP_CPU_PCT * ms:
            out.append({"sequence": stall.get("sequence"), "ms": ms, "cpu_ms": cpu, "journal_owner": stall.get("owner")})
    return out


def mark_sampled(row: dict) -> None:
    """Puts what the sampler is estimated to have cost beside the slice it ran in (in place: `row["sampler_cost"]`, and
    `sampled` with the same cost on every slice from `sampled_slice` on), so nobody holds a sampled slice's dropped %
    against a clean slice's. A stall that is the tool's own stop (`sampler_stops`) is marked `sampler_stop` in
    `stall_stacks`, listed in `row["sampler_stops"]`, and `row["without_sampler_stops"]` gives the scenario's stalls
    without it: the owners' table (`own_stalls`) then names the app's stalls only. `unsampled_worst_ms`: the worst
    frame of the slices before the sampled one."""
    row["sampler_cost"] = cost = sampler_cost(row.get("main_thread_sample") or {})
    stops = row["sampler_stops"] = sampler_stops(row.get("stall_stacks")) if row.get("sampled_slice") else []
    if stops:
        theirs = {stop["sequence"] for stop in stops}
        rest = []
        for stall in row.get("stall_stacks") or []:
            if stall.get("sequence") in theirs:
                stall["sampler_stop"] = True
            else:
                rest.append(number(stall.get("ms")) or 0.0)
        row["without_sampler_stops"] = {"stalls": len(rest), "stall_ms": round(sum(rest), 1), "stall_max_ms": round(max(rest, default=0.0), 1)}
    if row.get("sampled_slice"):
        # The tool's stop is not always in the watchdog's journal (2026-12-08, one side: a 2,348 ms frame and no such
        # stall): the worst frame of the slices the tool was not in is the still's own worst, whatever the journal has.
        row["unsampled_worst_ms"] = max((part.get("worst_ms") or 0.0 for part in row.get("slices") or []
                                         if part.get("slice", 0) < row["sampled_slice"]), default=None)
    for part in row.get("slices") or []:
        if row.get("sampled_slice") and part.get("slice", 0) >= row["sampled_slice"]:
            part["sampled"] = True
            part["sampler_cost"] = cost or {"note": "sampled; no sample was read, so its cost is not estimated: this slice's dropped % is "
                                                    "not comparable with a slice that was not sampled"}


def name_frames(arm, value: dict) -> dict:
    """Names the app's frames in `value` in place with the run's dSYMs (`arm.name_frames`: the bench's own
    `symbolicate`, `--symbols`). A bench with no such method, or a run with no dSYMs, leaves the offsets."""
    try:
        return arm.name_frames(value) if hasattr(arm, "name_frames") else {"note": "this bench names no frames"}
    except Exception as failure:  # noqa: BLE001  unnamed frames must not lose the lane
        return {"error": f"{type(failure).__name__}: {failure}"[:200]}


def sample_start(arm, seconds: int) -> dict:
    """Starts `/usr/bin/sample` on the app (its own PID, 1 ms) for `seconds`; the tool ends by itself. Its lines are
    heard as it says them (`said`, each with the time it came), so the window it really sampled for is known."""
    path = os.path.join(arm.out, "scroll-still-sample.txt")
    try:
        pid = arm.bench.process.pid
        tool = subprocess.Popen(["/usr/bin/sample", str(pid), str(int(seconds)), "1", "-file", path],
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        said: list = []

        def hear() -> None:
            for line in tool.stdout:
                said.append((time.monotonic(), line.strip()))

        ear = threading.Thread(target=hear, daemon=True)
        ear.start()
        return {"path": path, "seconds": int(seconds), "tool": tool, "said": said, "ear": ear}
    except Exception as failure:  # noqa: BLE001  no sample must not lose the scenario
        return {"path": path, "error": f"{type(failure).__name__}: {failure}"[:200]}


def sample_finish(arm, started: dict) -> dict:
    """Waits for the sample's report (bounded), reads the main thread's stacks, names the app's frames and returns the
    tables. Whatever fails is told as `error`; the report file stays beside the lane's own. A thread that does not add
    up to the window (`sample_sum`) is `failed`: its tables are withheld, so nothing read from it can be quoted."""
    out = {key: value for key, value in started.items() if key not in ("tool", "said", "ear")}
    tool = started.get("tool")
    if not tool:
        out.setdefault("error", "the sampler was not started")
        return out
    try:
        try:
            tool.wait(timeout=180)
        except subprocess.TimeoutExpired:
            tool.kill()  # the PID this script started
            tool.wait()
            out["error"] = "the sampler had not written its report 180 s after its window"
        if started.get("ear"):
            started["ear"].join(timeout=10)
            if not started["ear"].is_alive() and tool.stdout:
                tool.stdout.close()
        said = list(started.get("said") or [])
        with open(out["path"], errors="replace") as handle:
            read = sample_stacks(handle.read())
        if read.get("error") or not read["samples"]:
            out["error"] = read.get("error") or f"the sample holds no main-thread sample ({' / '.join(line for _, line in said)[-160:]})"
            return out
        out.update(sample_read(read, out["seconds"], sample_window(said), lambda held: name_frames(arm, held)))
    except Exception as failure:  # noqa: BLE001
        out["error"] = f"{type(failure).__name__}: {failure}"[:200]
    return out


def sample_read(read: dict, asked_s: float, window_s: float | None, name=None) -> dict:
    """The tables of one read report, guarded (the lane's own path and an offline read of a kept report use this one
    function). `name(held)` names `held["frames"]` in place and returns what it did. Tells which thread was read and
    how it was chosen; `failed` with an `error` and no table when `sample_sum` is not ok."""
    out = {key: read.get(key) for key in ("thread", "chosen_by", "thread_index", "threads", "threads_running_the_app",
                                          "thread_samples", "process_samples", "accounted")}
    held = {"frames": sorted({f for _, frames in read["stacks"] for f in frames})}
    before = list(held["frames"])
    if name:
        out["symbols"] = name(held)
    named = dict(zip(before, held["frames"]))
    stacks = [[count, [named.get(f, f) for f in frames]] for count, frames in read["stacks"]]
    table = sample_table(stacks, read.get("process_samples") or read["samples"], window_s or asked_s)
    table["sum"] = total = sample_sum(table, asked_s, window_s)
    if read.get("chosen_by") != "stack":
        table["thread_warning"] = ("no thread of the report holds NSApplicationMain or -[NSApplication run]: the first thread of the "
                                   "process was read as the main one")
    if not total["ok"]:
        out["failed"] = True
        out["error"] = (f"the thread read as the main one ({out['thread']}) does not add up to the sample's window: idle + busy "
                        f"{total['idle_plus_busy_ms']:g} ms against {total['asked_ms']:g} ms asked ({total['off_pct']:+g}%, allowed "
                        f"{total['within_pct']:g}%); {out['accounted']} of {out['process_samples']} samples accounted for, the tool's window "
                        f"{total['window_ms'] if total['window_ms'] is not None else 'not timed'} ms. Its tables are withheld")
        table = {key: table[key] for key in ("samples", "ms_per_sample", "sampled_ms", "idle_ms", "busy_ms", "app_ms", "sum")}
    out.update(table)
    return out


class Sent(list):
    """A scenario's event times (ms per call, as the plain list it was) that also keeps when each call came back on
    the journal's clock (`back_ns`) and how many events were asked for (`events`: one burst call asks for many)."""

    def __init__(self):
        super().__init__()
        self.back_ns, self.events = [], 0

    def append(self, ms) -> None:
        super().append(ms)
        self.back_ns.append(uptime_ns())
        self.events += 1

    def more(self, count: int) -> None:
        self.events += count

    def sent_ns(self) -> list:
        """When each call was sent: when it came back less the time it took."""
        return [int(back - ms * 1e6) for back, ms in zip(self.back_ns, self)]


def dispatch_state(said) -> dict:
    """`debug.input_dispatch`'s reply as the lane keeps it (pure). `verb`: True when the app answered with its counts,
    False when it has no such method (an app from before its debug scroll took the app's own event path), None when
    the read failed in any other way."""
    if not isinstance(said, dict):
        return {"verb": None, "error": f"no reply ({type(said).__name__})"}
    error = said.get("error")
    if error:
        text = (str(error.get("message") or json.dumps(error)) if isinstance(error, dict) else str(error))[:160]
        return {"verb": False if "method_not_found" in json.dumps(error) else None, "error": text}
    counts = said.get("dispatched")
    if not isinstance(counts, dict) or number(counts.get("scrolls")) is None:
        return {"verb": None, "error": f"debug.input_dispatch gave no count of dispatched scrolls: {json.dumps(said)[:120]}"}
    return {"verb": True, "scrolls": int(counts["scrolls"]), "scrolls_layout_took": int(number(counts.get("scrolls_layout_took")) or 0),
            "interacting": said.get("interacting") is True}


def dispatch(arm) -> dict:
    """What `debug.input_dispatch` says now (`dispatch_state`). Told, never raised; read outside every measured window."""
    try:
        return dispatch_state(arm.call("debug.input_dispatch", timeout=60))
    except Exception as failure:  # noqa: BLE001  a read beside a scenario must not lose it
        return {"verb": None, "error": f"{type(failure).__name__}: {failure}"[:160]}


def input_proof(before: dict, after: dict, events: int) -> dict:
    """Which path a run of `events` scroll events took into the app (pure), from `debug.input_dispatch` read before the
    first and straight after the last. `path`: "short" for an app without the verb (its debug scroll is handed to the
    view under the point, past `NSApp.sendEvent` and every local event monitor); "app" when every event reached the
    input dispatch context and the interactivity policy, which only a local event monitor sets, said a person was
    scrolling straight after them (where a person's scroll enters); "unknown" for anything else, with why."""
    if before.get("verb") is False or after.get("verb") is False:
        return {"path": "short", "verb": False,
                "why": "this app has no debug.input_dispatch: it is from before its debug scroll took the app's own event path, so each "
                       "event went straight to the view under the point, past NSApp.sendEvent and every local event monitor"}
    if not before.get("verb") or not after.get("verb"):
        return {"path": "unknown", "verb": None, "why": f"debug.input_dispatch could not be read: {before.get('error') or after.get('error')}"}
    rose = after["scrolls"] - before["scrolls"]
    out = {"verb": True, "events": events, "scrolls_dispatched": rose, "interacting_after": after.get("interacting")}
    if rose != events:
        return dict(out, path="unknown", why=f"{events} scroll events were sent and {rose} reached the app's input dispatch")
    if not after.get("interacting"):
        return dict(out, path="unknown", why="every event reached the input dispatch context, and the interactivity policy, which a local "
                                             "event monitor sets, did not say a person was scrolling straight after them")
    return dict(out, path="app", why="every event reached the app's input dispatch and its local event monitors (the interactivity policy "
                                     "said a person was scrolling): the scroll entered where a person's does")


def input_count(before: dict, after: dict, events: int) -> dict | None:
    """Whether one scenario's scroll events reached the app's input dispatch (pure): the count read before and after
    its window against the events asked for. None for an app without the verb (the short path: nothing counts them)."""
    if before.get("verb") is False or after.get("verb") is False:
        return None
    if not before.get("verb") or not after.get("verb"):
        return {"events": events, "scrolls_dispatched": None, "all_dispatched": None, "error": str(before.get("error") or after.get("error"))[:160]}
    rose = after["scrolls"] - before["scrolls"]
    return {"events": events, "scrolls_dispatched": rose, "all_dispatched": rose == events}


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


def to_top(arm, prove: bool = False) -> dict | None:
    """The list back at its top: wheel events with no phase, which the scroll view clamps (a gesture this long past
    the top would leave it stretched). Outside every measured window. `prove`: the path these three events took into
    the app (`input_proof`), read around them."""
    before = dispatch(arm) if prove else None
    for _ in range(3):
        arm.call("debug.mouse", {"action": "scroll", "x": POINT[0], "y": POINT[1], "dy": 100000}, timeout=60)
    proof = input_proof(before, dispatch(arm), 3) if prove else None
    time.sleep(1.0)
    return proof


def to_top_checked(arm, tries: int = 5) -> dict:
    """`to_top`, then the list read: again while its first workspace row is above the view (bounded). Selecting the
    bench workspace reveals its row with an animated scroll to the list's bottom end, which can pass a `to_top` sent
    while it runs; thirty events down then move nothing (run 20261208T052536Z-69141 head-1: first row at y -47,699,
    0 moves; at the top again, 60 moves). Used before the first measured window only: no scenario's place moves."""
    probe: dict = {}
    for count in range(1, tries + 1):
        to_top(arm)
        probe = list_probe(arm)
        at = probe.get("first_row_window_y")
        if at is None or at >= 0:
            break
    return {"tries": count, "first_row_window_y": probe.get("first_row_window_y"), "rows": probe.get("rows")}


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
HOST_LOAD_S, HOST_RAMP_S, HOST_RECOVER_S, HOST_RECOVERED_FREE_PCT = 1800, 60, 600, 70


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


def unpaced(name: str) -> bool:
    """Scenarios whose events are not one-per-call wheel events (the burst, every still): no clip move is asked."""
    return name == "stress_burst" or "still" in name


def measured(arm, name: str, body, points: float | None = None, slice_s: float | None = None) -> dict:
    """`body(times, delivered)` under the frame probe, the sidebar's counters and the stall journal. `slice_s`: the
    window is also told per slice of that length (`slices`). `hover_card`: whether a hover card showed before or
    after the window (read outside it) or its window was laid out inside it; a row that carried one is flagged.
    `input`: the scroll events the app's input dispatch counted over the window against those asked for (read first
    and last, outside it); an app without the count is on the short path and has none."""
    sent_before = dispatch(arm)
    card_before = cards(arm)
    if card_before.get("showing") or card_before.get("pending_target"):
        try:  # as a person's first wheel event dismisses it; the row still says a card was there before its window
            arm.call("debug.hover_cards", {"dismiss": True}, timeout=60)
            time.sleep(0.5)
            card_before["dismissed_before_the_window"] = not cards(arm).get("showing")
        except Exception as failure:  # noqa: BLE001
            card_before["dismiss_error"] = f"{type(failure).__name__}: {failure}"[:160]
    arm.call("debug.sidebar_perf", {"reset": True})
    window = arm.hang_window()
    arm.call("debug.frames", {"action": "start"})
    began_ns = uptime_ns()
    times, delivered = Sent(), set()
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
    row["hover_card"] = card = card_told(card_before, cards(arm), card_passes(stats))
    if card["carried"]:
        passes = (card["window_passes"] or {}).get("passes")
        row["card_warning"] = (f"a hover card showed or was laid out in this scenario (its window: {passes} layout passes): "
                               + ("this app sends the lane's wheel events by its own event path, where one dismisses a card as a person's "
                                  "does, so the card came back or was laid out in spite of that; the row is told and not judged"
                                  if sent_before.get("verb") else
                                  "the lane's wheel event does not dismiss a card as a person's does, so this row holds a cost a person does not pay"))
    counted_in = input_count(sent_before, dispatch(arm), times.events)
    if counted_in is not None:
        row["input"] = counted_in
        if counted_in["all_dispatched"] is not True:
            row["input_warning"] = (f"{counted_in['events']} scroll events were asked for and {counted_in['scrolls_dispatched']} reached the app's "
                                    f"input dispatch{': ' + counted_in['error'] if counted_in.get('error') else ''}")
    refused = sorted(said for said in delivered if " " in said or "{" in said)  # a view's class has no space: this is what the app said instead
    if refused:
        row["event_errors"] = refused[:4]
    if times.back_ns:  # for `spare_pool` (own_stalls takes them out again)
        row["event_sent_ns"], row["event_last_back_ns"] = times.sent_ns(), times.back_ns[-1]
    row["host"] = host_state()  # after the window: the Mac's load and memory as the scenario ended
    frames = row.get("frames") or 0
    counts = {key: number(counters.get(key)) for key in COUNTERS if number(counters.get(key)) is not None}
    row.update({
        "wall_s": round(wall, 2), "events": len(times), "event_ms_p50": pct(times, .5), "event_ms_p95": pct(times, .95),
        "event_ms_max": pct(times, 1), "delivered_to": sorted(delivered), "counts": counts,
        "stalls": hangs.get("stalls"), "stall_ms": hangs.get("stall_ms"), "stall_max_ms": hangs.get("max_ms"),
        "stalls_over_100ms": hangs.get("over_100ms"), "max_gap_ms": hangs.get("max_gap_ms"), "stalls_lost": hangs.get("lost"),
        "stall_owners_ms": hangs.get("owners_ms"), "stalls_in_scroll": sum(1 for s in stalls if s["in_scroll"]),
        "stall_stacks": stalls,  # every stall, whole: `own_stalls` names them, counts their owners and keeps KEPT_STALLS
    })
    if slice_s:
        try:
            row["slices"] = slice_rows(row.get("per_frame") or [], number(row.get("refresh_ms")) or 0, stalls, began_ns, slice_s)
        except Exception as failure:  # noqa: BLE001  the slices are told beside the window, never instead of it
            row["slices_error"] = f"{type(failure).__name__}: {failure}"[:200]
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
    if not error and not unpaced(name) and moves == 0:
        error = (f"the list's clip view never moved for {len(times)} scroll events: the events did not scroll it, nothing was measured"
                 + (f" (the app said: {'; '.join(refused[:2])})" if refused else ""))
    elif not unpaced(name) and times and moves < len(times) * MIN_MOVES_PER_EVENT:
        row["warning"] = f"the list's clip view moved {moves:g} times for {len(times)} scroll events (a list too short to travel stops at its ends)"
    if error:
        row["error"] = error
    arm.say(f"scroll_frames {name}: frames {row.get('frames')}/{row.get('expected_frames')} dropped {row.get('dropped_pct')}% "
            f"long {row.get('long_frames')} (>33 ms {row.get('very_long_frames')}) worst {row.get('worst_ms')} ms "
            f"main p95 {row.get('main_p95_ms')} ms, stalls {row.get('stalls')} ({row.get('stall_ms')} ms), "
            f"rows made/walked per frame {row.get('rows_made_per_frame')}/{row.get('rows_walked_per_frame')}"
            + (f" CARD {json.dumps(card)[:240]}" if card["carried"] else "")
            + (f" INPUT {row['input_warning']}" if row.get("input_warning") else "")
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
        arm.call("debug.mouse", {"action": "leave"}, timeout=60)  # the layout's pointer off the window; `pointer_off` does the rest


def cards(arm) -> dict:
    """What the hover cards say right now (`debug.hover_cards`): whether a card shows or is about to. Told, never raised."""
    try:
        said = arm.call("debug.hover_cards", timeout=60) or {}
    except Exception as failure:  # noqa: BLE001  a read beside a scenario must not lose it
        return {"error": f"{type(failure).__name__}: {failure}"[:160]}
    return card_state(said)


def card_state(said: dict) -> dict:
    """`debug.hover_cards`' reply as the lane keeps it (pure). The app answers in strings."""
    if not isinstance(said, dict) or said.get("error") or "card_showing" not in said:
        return {"error": str((said or {}).get("error") if isinstance(said, dict) else said)[:160] or "debug.hover_cards said nothing of a card"}
    target = lambda key: None if str(said.get(key) or "-") == "-" else str(said.get(key))[:80]  # noqa: E731
    return {"showing": str(said.get("card_showing")) == "true", "shown_target": target("shown_target"),
            "pending_target": target("pending_target"), "phase": str(said.get("phase"))[:60]}


def card_passes(stats: dict) -> dict | None:
    """The hover card window's layout passes inside one frame probe window (`debug.frames`: `window_passes`, by window
    role; pure). None when the app gives no passes by role: unknown, never a zero."""
    roles = stats.get("window_passes") if isinstance(stats, dict) else None
    if not isinstance(roles, dict):
        return None
    passes = frames = 0
    for role, told in roles.items():
        if "HoverCard" in str(role) and isinstance(told, dict):
            passes += int(number(told.get("passes")) or 0)
            frames += int(number(told.get("frames")) or 0)
    return {"passes": passes, "frames": frames}


def card_told(before: dict, after: dict, passes: dict | None) -> dict:
    """A scenario's hover-card record (pure): the cards' state before and after its window, the card window's layout
    passes inside it, and `carried`: True when a card showed at either end or its window was laid out, False when
    neither, None when the app told none of it."""
    known = [value for value in (before.get("showing"), after.get("showing")) if value is not None]
    if passes is not None:
        known.append(passes["passes"] > 0)
    return {"before": before, "after": after, "window_passes": passes, "carried": any(known) if known else None}


def pointer_off(arm) -> dict:
    """Takes the lane's pointer off the list for the rest of the run, outside every measured window. The pointer's own
    event at the middle of the focused pane (the list's tracking area gets its exit, and the hover cards a pointer that
    is over no row), then `leave` (the layout's pointer out of the window), then a card that still shows or is about
    to is dismissed as an app action dismisses one. What each step said is told; nothing here is raised."""
    out: dict = {}
    try:
        moved = arm.call("debug.mouse", {"action": "hover", "pane": "focused"}, timeout=60) or {}
        if moved.get("error"):
            out["no_focused_pane"] = str(moved.get("error"))[:120]
            moved = arm.call("debug.mouse", {"action": "hover", "x": OFF_LIST[0], "y": OFF_LIST[1]}, timeout=60) or {}
        out["over_pane"] = {key: moved.get(key) for key in ("x", "y", "delivered", "crossings", "error") if key in moved}
        out["list_got_its_exit"] = any("exited:SidebarListView" in str(c) for c in moved.get("crossings") or [])
        arm.call("debug.mouse", {"action": "leave"}, timeout=60)
        out["card_before_dismiss"] = before = cards(arm)
        if before.get("showing") or before.get("pending_target"):
            arm.call("debug.hover_cards", {"dismiss": True}, timeout=60)
            time.sleep(0.5)  # the card's own way out
        out["card_after"] = cards(arm)
    except Exception as failure:  # noqa: BLE001
        out["error"] = f"{type(failure).__name__}: {failure}"[:200]
    arm.say(f"scroll_frames pointer off the list: {json.dumps(out)[:400]}")
    return out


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
        getattr(times, "more", lambda extra: None)(count - 1)  # `count` events in this one call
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


def spare_pool(stalls: list, sent_ns: list | None = None, last_back_ns: int | None = None, tabs: list | None = None) -> dict:
    """The New Tab spare pool's stalls of one window, placed against its scroll (pure). A stall is the pool's when the
    journal tags it `NewTabSparePool.*` or a function of the pool is on its stack (SPARE_WORDS; `stalls` are
    `full_stalls` rows with whole stacks, named). `sent_ns`: when each scroll event was sent and `last_back_ns` when
    the last one's call came back, on the journal's clock; `tabs`: the load's tab opens and closes ([kind, ns]).
    A stall began `before_the_scroll` (before its first event; `ms_into_the_scroll`: how much of it was left when the
    first event was sent, which that event waited behind), `during_the_scroll` (`ms_after_an_event`: how long after the
    latest event sent before it; `with_the_scroll_on_the_stack`: the pool's work ran inside a scroll event's own
    handling) or `after_the_scroll` (after its last event's call came back). A window with no event has no scroll to
    place against (`scroll_s` None) and only the totals. `each`: the first SPARE_EACH, in the order they began."""
    import bisect
    sent = sorted(at for at in sent_ns or [] if at)
    first, last = (sent[0], max(last_back_ns or 0, sent[-1])) if sent else (None, None)
    opened = sorted((at, str(kind)) for kind, at in tabs or [] if at)
    out: dict = {"stalls": 0, "ms": 0.0, "scroll_s": round((last - first) / 1e9, 2) if sent else None,
                 "before_the_scroll": {"stalls": 0, "ms": 0.0, "ms_into_the_scroll": 0.0},
                 "during_the_scroll": {"stalls": 0, "ms": 0.0, "soonest_after_an_event_ms": None, "with_the_scroll_on_the_stack": 0},
                 "after_the_scroll": {"stalls": 0, "ms": 0.0}, "not_placed": 0, "by_tag": {}, "started_by": {}, "each": []}
    for stall in sorted(stalls, key=lambda s: s.get("start_uptime_ns") or 0):
        tag = str(stall.get("owner") or "none")
        frames = list(reversed(stall.get("frames") or []))
        if not (tag.startswith(SPARE_TAG) or any(word in name for name in app_path(frames) for word in SPARE_WORDS)):
            continue
        ms, start = stall.get("ms") or 0, stall.get("start_uptime_ns")
        where, started = owner_of(frames)
        one = {"ms": ms, "tag": tag, "where": where, "started_by": started}
        out["stalls"] += 1
        out["ms"] = round(out["ms"] + ms, 1)
        by = out["by_tag"].setdefault(tag, {"stalls": 0, "ms": 0.0})
        by["stalls"], by["ms"] = by["stalls"] + 1, round(by["ms"] + ms, 1)
        out["started_by"][started] = round(out["started_by"].get(started, 0) + ms, 1)
        if sent and not start:
            one["began"] = "not placed: the journal gave this stall no start"
            out["not_placed"] += 1
        elif sent:
            one["at_s"] = round((start - first) / 1e9, 3)  # from the scroll's first event
            if start < first:
                part, one["began"] = out["before_the_scroll"], "before the scroll"
                one["ms_into_the_scroll"] = into = round(max(0.0, min(start + ms * 1e6, last) - first) / 1e6, 1)
                part["ms_into_the_scroll"] = round(part["ms_into_the_scroll"] + into, 1)
            elif start <= last:
                part, one["began"] = out["during_the_scroll"], "during the scroll"
                one["ms_after_an_event"] = gap = round((start - sent[bisect.bisect_right(sent, start) - 1]) / 1e6, 1)
                soonest = part["soonest_after_an_event_ms"]
                part["soonest_after_an_event_ms"] = gap if soonest is None else min(soonest, gap)
                part["with_the_scroll_on_the_stack"] += 1 if stall.get("in_scroll") else 0
            else:
                part, one["began"] = out["after_the_scroll"], "after the scroll"
            part["stalls"], part["ms"] = part["stalls"] + 1, round(part["ms"] + ms, 1)
        if opened and start:
            index = bisect.bisect_right(opened, (start, "~")) - 1
            if index >= 0:  # the load's latest tab open or close before it: what the pool is most likely answering
                one["after_the_loads_tab"] = {"what": opened[index][1], "ms": round((start - opened[index][0]) / 1e6, 1)}
        if len(out["each"]) < SPARE_EACH:
            out["each"].append(one)
    out["started_by"] = dict(sorted(out["started_by"].items(), key=lambda item: -item[1])[:4])
    return out


def own_stalls(arm, out: dict) -> None:
    """The lane's stalls, owned: names the app's frames of every stack in `out` (the run's dSYMs), gives each scenario
    its `stall_owners` table and the spare pool's stalls placed against its scroll (`spare_pool`) from all of its
    stalls, then keeps the KEPT_STALLS longest with STACK_FRAMES frames."""
    out["symbols"] = name_frames(arm, out)
    tabs = [tab for key in ("load", "load_ramp2") for tab in ((out.get(key) or {}).get("tab_ns") or [])]
    for name, row in (out.get("scenarios") or {}).items():
        if not isinstance(row, dict) or not isinstance(row.get("stall_stacks"), list):
            continue
        try:
            row["stall_owners"] = stall_owners([stall for stall in row["stall_stacks"] if not stall.get("sampler_stop")])
        except Exception as failure:  # noqa: BLE001  the table is told beside the numbers, never instead of them
            row["stall_owners_error"] = f"{type(failure).__name__}: {failure}"[:200]
        try:
            pool = row["spare_pool"] = spare_pool(row["stall_stacks"], row.pop("event_sent_ns", None), row.pop("event_last_back_ns", None), tabs)
            if pool["stalls"]:
                arm.say(f"scroll_frames {name} spare pool: {pool['stalls']} stalls {pool['ms']} ms"
                        + (f"; began before the scroll {pool['before_the_scroll']['stalls']} ({pool['before_the_scroll']['ms_into_the_scroll']} ms "
                           f"into it), during it {pool['during_the_scroll']['stalls']} ({pool['during_the_scroll']['ms']} ms, soonest "
                           f"{pool['during_the_scroll']['soonest_after_an_event_ms']} ms after an event), after it {pool['after_the_scroll']['stalls']}"
                           if pool["scroll_s"] is not None else "; no scroll event in this window")
                        + f"; by tag {json.dumps(pool['by_tag'])[:200]}")
        except Exception as failure:  # noqa: BLE001
            row["spare_pool_error"] = f"{type(failure).__name__}: {failure}"[:200]
        row["stall_stacks"] = [dict(stall, frames=stall["frames"][:STACK_FRAMES]) for stall in row["stall_stacks"][:KEPT_STALLS]]


# The filmed scenario of a scroll-only run: the stressed wheel fling once more, with the window recorder on.
FILMED = "stress_wheel_fling_filmed"


class Load:
    """What a working session does while its sidebar is scrolled: the mock chats take turns, lane chats tick, and a
    terminal tab opens and closes in the bench workspace."""

    def __init__(self, arm, seconds):
        self.arm, self.stop, self.done = arm, threading.Event(), {"ticks": 0, "tabs_opened": 0, "tabs_closed": 0, "errors": [], "tab_ns": []}
        self.driver, self.log = arm.start_turns(seconds, "scroll_frames")
        self.worker = threading.Thread(target=self.background, daemon=True)
        self.worker.start()

    def background(self):
        arm, done, turn = self.arm, self.done, 0
        while not self.stop.is_set():
            reply = arm.call("debug.scale_fixture", {"tick": arm.opts.tick_lanes})
            done["ticks"] += 0 if reply.get("error") else 1
            turn += 1
            at = uptime_ns()  # when the tab's action was sent, on the journal's clock (`spare_pool` places stalls after it)
            if turn % 8 == 0:  # about every 2 s: a tab made, the next round it is closed
                opened = arm.act("newSurface")
                if opened.get("error"):
                    done["errors"] = (done["errors"] + [str(opened["error"])[:160]])[:4]
                else:
                    done["tabs_opened"] += 1
                    done["tab_ns"].append(["tab opened", at])
            elif turn % 8 == 4 and done["tabs_opened"] > done["tabs_closed"]:
                closed = arm.act("closeTab")
                if not closed.get("error"):
                    done["tabs_closed"] += 1
                    done["tab_ns"].append(["tab closed", at])
            self.stop.wait(0.25)

    def end(self) -> dict:
        self.stop.set()
        self.worker.join(20)
        while self.done["tabs_opened"] > self.done["tabs_closed"]:  # the bench workspace as it was
            at = uptime_ns()
            if self.arm.act("closeTab").get("error"):
                break
            self.done["tabs_closed"] += 1
            self.done["tab_ns"].append(["tab closed", at])
        turns = self.arm.end_turns(self.driver, self.log, wait=5) if self.driver else None
        return dict(self.done, turns={k: (turns or {}).get(k) for k in ("turns", "failed", "cut", "exit")},
                    mock_chats=self.arm.report["agents"].get("chats"))


def run(arm) -> dict:
    out: dict = {"how_counted": "debug.frames display-link ticks on the main thread; dropped = refreshes that passed "
                                "with no tick; long = an interval of 2+ refresh periods; one debug.mouse scroll event "
                                "per call at 60 Hz with no phase (a wheel event); `input` says by which path it entered the app",
                 "gestures": {"flick": {"events_each_way": FLICK[0], "points_per_event": FLICK[1], "rounds": FLICK_ROUNDS},
                              "slow": {"events_each_way": SLOW[0], "points_per_event": SLOW[1]}, "event_hz": EVENT_HZ,
                              "fling": {"gestures": len(fling_plan()), "events": sum(len(g) for g in fling_plan()),
                                        "peak_points_per_event": FLING_PEAK, "decay": FLING_DECAY, "rounds": FLING_ROUNDS}},
                 "scenarios": {}}
    rows = out["scenarios"]
    arm.ensure_targets("scroll_frames")
    out["at_top_before_the_precheck"] = to_top_checked(arm)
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
        sent_before = dispatch(arm)
        gesture(arm, 30, -FLICK[1], [], reached)
        proof = input_proof(sent_before, dispatch(arm), 30)  # straight after the last event: the policy's hold decays in under a second
        time.sleep(0.5)
        if how == "frame_probe":
            arm.call("debug.frames", {"action": "stop"}, timeout=120)
        moved, scrolled = top_rows(arm), list_probe(arm)
        counted = arm.call("debug.sidebar_perf", {"reset": False}) or {}
        to_top(arm)
        tries.append({"how": how, "at_s": round(time.monotonic() - began, 1), "clip_moves": number(counted.get("scroll_realizes")),
                      "clip_moves_up": up_moves, "rows_changed": bool(before and moved and before != moved),
                      "delivered_to": sorted(reached), "at_rest": at_rest, "after_events": scrolled, "input": proof})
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
    # Which path the lane's scroll takes into this app, proved by the precheck's last thirty events (outside every
    # measured window). Sides on different paths are never compared (large_session_summary.scroll_gate).
    out["input"] = dict(tries[-1]["input"], proved_by=f"the precheck's thirty events (try {len(tries)}, {tries[-1]['how']}), outside every measured window")
    arm.say(f"scroll_frames INPUT PATH {out['input']['path']}: {out['input']['why']}"
            + (f" ({out['input'].get('scrolls_dispatched')} of {out['input'].get('events')} events dispatched, interacting after them: "
               f"{out['input'].get('interacting_after')})" if out["input"].get("verb") else ""))

    spec = str(getattr(arm.opts, "scroll_host_load", "") or "")
    if spec:
        out["host_load"] = host_load_start(arm, spec)
    try:
        def scenario(name, body, points=None, slice_s=None):
            to_top(arm)
            rows[name] = measured(arm, name, lambda times, delivered: body(times, delivered, arm),
                                  points if points is not None else POINTS_SENT.get(getattr(body, "__name__", "")), slice_s)

        scenario("idle_wheel_fling", wheel_fling)
        scenario("idle_flick", flick)
        scenario("idle_slow", slow)
        if arm.report["agents"].get("chats"):
            # The chats take turns for the whole stressed block: its length here is a bound, longer on a loaded Mac
            # (the same events take longer) and in a scroll-only run (the filmed scenario more). The driver is ended
            # when the block is, so a bound longer than the block costs nothing.
            load = Load(arm, 840 if spec else 640 if getattr(arm.opts, "scroll_only", False) else 460)
            try:
                time.sleep(4)  # the first turns have started
                for name, body in (("stress_wheel_fling", wheel_fling), ("stress_wheel_fling_pointer", wheel_fling_pointer),
                                   ("stress_flick", flick), ("stress_slow", slow), ("stress_burst", burst), ("stress_still", still)):
                    scenario(name, body)
                    rows[name]["turns_still_running"] = load.driver.poll() is None  # the chats were taking turns to its end
                    if name == "stress_wheel_fling_pointer":
                        out["pointer_off"] = pointer_off(arm)  # outside every window: no later row may carry its card
                # Appended after everything compared (2026-12-08), so no compared scenario moved: the first fling's
                # events again, late in the window, and a minute of the still, told per 15 s; the app is sampled in
                # the minute's last slice only (the sampler stops the app for every sample: that slice says its cost).
                # Whatever fails here is told (`appended_error`) and loses nothing measured before it.
                try:
                    scenario("stress_wheel_fling_late", wheel_fling)
                    rows["stress_wheel_fling_late"]["turns_still_running"] = load.driver.poll() is None
                    sampling: dict = {}

                    def still_late(times, delivered, a):
                        time.sleep(STILL_LATE_S - SLICE_S)  # three slices with nothing beside the app
                        sampling.update(sample_start(a, SAMPLE_S))
                        time.sleep(SLICE_S)                 # the fourth, sampled (the tool ends inside it)

                    scenario("stress_still_late", still_late, slice_s=SLICE_S)
                    late = rows["stress_still_late"]
                    late["turns_still_running"] = load.driver.poll() is None
                    late["sampled_slice"] = int(STILL_LATE_S / SLICE_S)
                    clean = [r for r in late.get("slices") or [] if r["slice"] < late["sampled_slice"]]
                    expected = sum(r["frames"] + r["dropped_slots"] for r in clean)
                    late["unsampled_dropped_pct"] = round(sum(r["dropped_slots"] for r in clean) * 100 / expected, 2) if expected else None
                    late["main_thread_sample"] = sample_finish(arm, sampling)  # before the film: the tool's own work is over
                    mark_sampled(late)
                    if late["main_thread_sample"].get("failed"):
                        # The side fails on it (large_session_summary: a failed sample never passes); the frames
                        # counted by the app's own display link do not come from the sample and stay.
                        out["sample_failed"] = late["main_thread_sample"].get("error")
                        arm.say(f"scroll_frames SAMPLE FAILED: {out['sample_failed']}")
                    if late.get("sampler_stops"):
                        arm.say(f"scroll_frames stress_still_late: the sampling tool held the app stopped {len(late['sampler_stops'])} time(s), "
                                f"{[(stop['ms'], stop['cpu_ms']) for stop in late['sampler_stops']]} (ms, of them on the CPU): not the app's stall; "
                                f"without it {json.dumps(late['without_sampler_stops'])}; worst frame of the unsampled slices {late.get('unsampled_worst_ms')} ms")
                    arm.say(f"scroll_frames stress_still_late: dropped % per slice {[r.get('dropped_pct') for r in late.get('slices') or []]} "
                            f"(the last sampled, the sampler's estimated cost {json.dumps(late['sampler_cost'])}; the first three together "
                            f"{late['unsampled_dropped_pct']}%); main-thread sample: "
                            f"{json.dumps({k: v for k, v in late['main_thread_sample'].items() if k in ('thread', 'chosen_by', 'samples', 'idle_ms', 'busy_ms', 'app_ms', 'sum', 'error')})}, "
                            f"started by {[(r['frame'][:60], r['ms']) for r in (late['main_thread_sample'].get('by_first_app_frame') or [])[:5]]}")
                except Exception as failure:  # noqa: BLE001
                    out["appended_error"] = f"{type(failure).__name__}: {failure}"[:300]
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
            fits = collapsed.get("rows") == collapsed.get("with_view") and (collapsed.get("all_rows") or 0) <= 40
            if not rows["collapsed_flick"].get("clip_moves") and fits:
                # Every row of the collapsed list is on screen: there is nothing to scroll, which is no error.
                rows["collapsed_flick"].pop("error", None)
                rows["collapsed_flick"]["not_applicable"] = (
                    f"not applicable at this seed: with every group collapsed the list holds {collapsed.get('all_rows')} rows "
                    f"({collapsed.get('rows')} workspace rows), all on screen, and cannot scroll")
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
        # The same one-round flick with nothing pinned, straight after (2026-12-08): the pinned flick dropped 26-43%
        # with the load off where the idle flick dropped 4%, and this says whether the pins or the minutes of load
        # before it are why.
        time.sleep(1)  # as before the pinned flick: the rows are back in their groups
        scenario("after_load_flick", lambda times, delivered, a: flick(times, delivered, a, rounds=1))
        if arm.report["agents"].get("chats"):
            # A second ramp (2026-12-08), last in the lane so that nothing before it moved (the collapsed and the
            # pinned flick stay straight after the first window): is the first fling mild because it is first? The
            # load is started again and the order reversed: the still where the first window has the fling (4 s in),
            # then the fling. First the app at rest again: 15 s stills with no load until one drops under 5% of its
            # refreshes (at most four), each told. Not the first ramp: the app has been through the first window.
            try:
                rest = out["between_ramps"] = []
                for _ in range(4):
                    scenario("between_ramps_still", still)
                    rest.append(rows["between_ramps_still"].get("dropped_pct"))
                    if number(rest[-1]) is not None and rest[-1] < 5:
                        break
                again = Load(arm, 150)
                try:
                    time.sleep(4)  # as the first window
                    for name, body in (("ramp2_still", still), ("ramp2_wheel_fling", wheel_fling)):
                        scenario(name, body)
                        rows[name]["turns_still_running"] = again.driver.poll() is None
                finally:
                    out["load_ramp2"] = again.end()
            except Exception as failure:  # noqa: BLE001  the second ramp is told beside the first, never instead of it
                out["ramp2_error"] = f"{type(failure).__name__}: {failure}"[:300]
    finally:
        if spec:
            host_load_stop(arm, out["host_load"])
    to_top(arm)
    arm.ensure_targets("the end of scroll_frames")
    own_stalls(arm, out)
    miscounted = [name for name, row in rows.items() if isinstance(row, dict) and row.get("input_warning")]
    if miscounted:
        out["input_warnings"] = miscounted
        arm.say(f"scroll_frames INPUT MISMATCH in {len(miscounted)} scenarios ({', '.join(miscounted[:6])}): their events did not all reach the "
                "app's input dispatch; such a scenario's path is unknown and it is not compared")
    with open(os.path.join(arm.out, "scroll-frames.json"), "w") as handle:
        json.dump(out, handle)
    for key in ("load", "load_ramp2"):  # the tabs' times stay in the lane's own file
        (out.get(key) or {}).pop("tab_ns", None)
    # The report keeps the frames' strip of the headline scenarios only (two numbers per frame, a few thousand frames).
    for name, row in rows.items():
        if name not in ("stress_wheel_fling", "stress_wheel_fling_pointer", "idle_wheel_fling", FILMED):
            row.pop("per_frame", None)
    out["summary"] = summary(rows, out["input"].get("path"))
    return out


def summary(rows: dict, path: str | None = None) -> dict:
    """The gated numbers of each scenario, flat (pure). None of a scenario with an error or one that does not apply.
    `path`: the path the side's scroll took into the app (`input_proof`); with it every scenario says `input_app` 1
    (the app's own event path, and its own events all reached the input dispatch), 0 (the short path), or
    `input_unknown` 1 (not proved, or its events were not all counted). The spare pool's stalls are told beside them
    (`spare_*`: all of the window's, those begun during the scroll, and the ms of those begun before it that ran into it).
    `hover_card`: 1 when the scenario carried a hover card, 0 when it did not, absent when the app did not say.
    `sample_failed`: 1 when the scenario's main-thread sample did not add up to its window, 0 when it was read and
    did, absent when the scenario has no sample or the sampler gave none."""
    out = {}
    for name, row in rows.items():
        if not isinstance(row, dict) or name == FILMED:
            continue
        if row.get("error") or row.get("not_applicable"):
            out[name] = {}
            continue
        out[name] = {key: row.get(key) for key in ("frames", "expected_frames", *GATED) if number(row.get(key)) is not None}
        carried = (row.get("hover_card") or {}).get("carried")
        if carried is not None:
            out[name]["hover_card"] = 1 if carried else 0
        sample = row.get("main_thread_sample")
        if isinstance(sample, dict) and (sample.get("failed") or not sample.get("error")):
            out[name]["sample_failed"] = 1 if sample.get("failed") else 0
        if path == "short":
            out[name]["input_app"] = 0
        elif path == "app" and (row.get("input") or {}).get("all_dispatched") is True:
            out[name]["input_app"] = 1
        elif path:
            out[name]["input_unknown"] = 1
        pool = row.get("spare_pool")
        if isinstance(pool, dict):
            out[name].update({"spare_stalls": pool.get("stalls"), "spare_ms": pool.get("ms")})
            if pool.get("scroll_s") is not None:
                out[name].update({"spare_during_scroll_stalls": pool["during_the_scroll"]["stalls"], "spare_during_scroll_ms": pool["during_the_scroll"]["ms"],
                                  "spare_before_scroll_ms_into_it": pool["before_the_scroll"]["ms_into_the_scroll"]})
    return out


def after_relaunch(arm, began) -> dict:
    """The flick right after the relaunched app lists the session: the first scroll of a person's morning."""
    to_top(arm)
    row = measured(arm, "launch_flick", lambda times, delivered: flick(times, delivered, arm, rounds=1))
    row["seconds_after_launch_began"] = round(time.monotonic() - began, 1)
    row.pop("per_frame", None)
    proof = to_top(arm, prove=True)  # after the window: the relaunched app's path, by the three events that take the list back
    out = {"scenarios": {"launch_flick": row}, "input": dict(proof, proved_by="the three events that take the list back to its top, after the window")}
    own_stalls(arm, out)
    out["summary"] = summary(out["scenarios"], proof.get("path"))
    return out


def median_of(values):
    values = [v for v in values if number(v) is not None]
    return statistics.median(values) if values else None
