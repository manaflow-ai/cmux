#!/usr/bin/env python3
"""The pure reductions the `input` and `motion` lanes of the large-session check share (no app, no I/O).

`debug.frames {"action": "stop", "raw": true}` answers the app's display-link ticks on its main thread: `first_frame_s`
(the first tick's vsync time, `CACurrentMediaTime`, the clock of key events and of `CLOCK_UPTIME_RAW`),
`intervals_ms` (each later tick's distance from the one before) and `refresh_ms`. `window` counts the ticks inside one
stretch of that clock (a key held down, one animation span): how many frames the app got, how many display frames it
did not get (an interval of two refresh periods is one missed frame), and the longest interval.

A number that could not be read is None, never 0: a recording with no tick in the stretch is not a stretch with no
missed frame.
"""

from __future__ import annotations

import json
import time


def uptime() -> float:
    """Seconds since boot on the clock of key events and of `CACurrentMediaTime` (`CLOCK_UPTIME_RAW`)."""
    return time.clock_gettime(time.CLOCK_UPTIME_RAW)


def number(value):
    return float(value) if isinstance(value, (int, float)) and not isinstance(value, bool) else None


def why(reply) -> str:
    """The app's own words for a reply that failed or refused, "" for one that did not (pure). A control error is
    `error` (a string, or a dict with `code` and `message`); an `action.run` that did not run says `ran: false`; a
    staged run the app refused says `refused: true`."""
    if not isinstance(reply, dict):
        return f"no reply ({type(reply).__name__})"
    error = reply.get("error")
    if error:
        if isinstance(error, dict):
            data = error.get("data") if isinstance(error.get("data"), dict) else {}
            return f"{error.get('code')}: {error.get('message') or data.get('reason') or json.dumps(error)}"[:400]
        return str(error)[:400]
    if reply.get("ran") is False or reply.get("refused") is True:
        return f"refused: {json.dumps(reply)[:300]}"
    return ""


def ticks(stats) -> list:
    """The vsync time in seconds of every tick a raw `debug.frames` reply holds, oldest first; [] when the reply has
    no first tick (the recording never got a frame, or it was not asked `raw`)."""
    if not isinstance(stats, dict):
        return []
    first = number(stats.get("first_frame_s"))
    if first is None or first <= 0:
        return []
    out, at = [first], first
    for interval in stats.get("intervals_ms") or []:
        if number(interval) is None:
            continue
        at += interval / 1000.0
        out.append(at)
    return out


def slots(interval_ms: float, refresh_ms: float) -> int:
    """How many display frames one tick interval spans (1: the tick came at the next vsync)."""
    return max(1, int(interval_ms / refresh_ms + 0.5))


def window(stats, start_s, end_s) -> dict:
    """The ticks of a raw `debug.frames` reply inside [start_s, end_s] of its clock:

    frames            ticks inside: the frames the app's main thread got in the stretch
    missed            display frames inside it the app did not get (each interval's frame slots, less one)
    longest_frame_ms  the longest interval between two ticks that ends inside it, and the gap from the stretch's start
                      to its first tick when that is longer (a stall that began before the first frame)
    first_frame_ms    from the stretch's start to its first tick

    Every value is None when the reply has no tick or no refresh period, and `frames` 0 with the rest None when no
    tick fell inside (the stretch was shorter than a frame, or the main thread was held for all of it)."""
    none = {"frames": None, "missed": None, "longest_frame_ms": None, "first_frame_ms": None}
    times = ticks(stats)
    refresh = number((stats or {}).get("refresh_ms")) if isinstance(stats, dict) else None
    if not times or not refresh or refresh <= 0 or number(start_s) is None or number(end_s) is None or end_s < start_s:
        return none
    inside = [index for index, at in enumerate(times) if start_s <= at <= end_s]
    if not inside:
        return dict(none, frames=0)
    missed, longest = 0, 0.0
    for index in inside:
        # The interval that ends at this tick; the first tick of the recording has none.
        before = times[index - 1] if index > 0 else None
        if before is None:
            continue
        interval = (times[index] - before) * 1000.0
        # Only the part of a long interval that lies inside the stretch is this stretch's.
        own = (times[index] - max(before, start_s)) * 1000.0
        missed += slots(own, refresh) - 1
        longest = max(longest, own if before < start_s else interval)
    first = (times[inside[0]] - start_s) * 1000.0
    return {"frames": len(inside), "missed": missed, "longest_frame_ms": round(max(longest, first), 2),
            "first_frame_ms": round(first, 2)}


def recording(stats) -> dict:
    """One raw `debug.frames` reply as a whole: {frames, missed, longest_frame_ms, refresh_ms, seconds}, None values
    when it holds no interval (pure)."""
    intervals = [v for v in (stats or {}).get("intervals_ms") or [] if number(v) is not None] if isinstance(stats, dict) else []
    refresh = number(stats.get("refresh_ms")) if isinstance(stats, dict) else None
    if not intervals or not refresh or refresh <= 0:
        return {"frames": None, "missed": None, "longest_frame_ms": None, "refresh_ms": refresh or None, "seconds": None}
    return {"frames": len(intervals), "missed": sum(slots(v, refresh) - 1 for v in intervals),
            "longest_frame_ms": round(max(intervals), 2), "refresh_ms": round(refresh, 3),
            "seconds": round(sum(intervals) / 1000.0, 2)}


def stalls(closed) -> dict:
    """The counts of a closed hang window (`Arm.hang_close`) without its records (pure)."""
    closed = closed if isinstance(closed, dict) else {}
    out = {key: closed.get(key) for key in ("stalls", "stall_ms", "max_ms", "over_100ms", "over_250ms", "max_gap_ms")}
    if closed.get("journal_error"):
        out["journal_error"] = str(closed["journal_error"])[:200]
    return out
