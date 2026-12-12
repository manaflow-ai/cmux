#!/usr/bin/env python3
"""The judge of the `frame_rules` lane of the large-session check: Aziz's four frame rules, counted on one filmed action
(pure: no app, no decoder, nothing read but the recorder's own files).

Aziz, 2026-12-07: labelling the wanted behaviour of every action by hand does not scale, so four rules stand in for it
and every performance-sensitive path is judged by them in every frame:

  R1  no gap, no emptiness        no frame of a transition leaves an irrational gap or an empty area
  R2  no incomprehensible state   no frame shows a state that is neither the before, nor the after, nor a designed
                                  in-between
  R3  always something rational   a browser page and a terminal need the live picture; everywhere else there is always
                                  something rational, at its final place and size, that does not move when the real
                                  thing arrives
  R4  the base UI never waits     where immediate feedback is expected the base UI is on screen in the next frame, and
                                  never after the daemon's reply

The film is `debug.motion record_*`'s (MotionScreenRecord.swift): ScreenCaptureKit's frames of the app's own windows as
the window server composited them. Two of its files are read here. `PATH.scan` holds, for every frame that changed, its
display time and the exact pixels of the rows and columns asked for at the start; `PATH.frames.json` holds every
callback, also the ones for a refresh in which nothing changed (`idle`). Both stamp ScreenCaptureKit's display time, in
host seconds: the clock of `CACurrentMediaTime`, of key events and of `CLOCK_UPTIME_RAW`, so a key's `sent_at`
(`debug.action_stages`) and a frame are on one clock.

What is judged. The window is cut into regions (the app's own geometry, `debug.pane_chrome`: a pane's content, its tab
strip, its address row, the sidebar) and every region into a grid of cells. A cell's picture in a frame is the pixels of
the kept rows and columns that cross it. Against the frame before the key (before), the last frame (after) and, for a
burst of keys, the rehearsed state after each key (between), a cell is in one of these states:

  B  the before picture            A  the after picture             M  a rehearsed in-between
  U  one flat colour that is neither (a black page, a flash of another background)
  E  it lost its ink against the after picture (wallpaper only: the empty-pane look)
  T  something else while the app itself says an animation of this region runs (a designed in-between; in chrome
     also a cell that is flat meanwhile, a page that goes blank meanwhile is still U)
  W  a page or pane with its content there but placed for another size: the after picture shifted and cut at the
     region's edge (`displaced`). The gap it leaves is not an empty page
  X  something else (a third picture)

and the rules count display refreshes (a picture that stayed three refreshes counts three):

  R1  refreshes in which a cell is U or E (`part`: of them, the ones in which other cells of the same region show
      structured content: a band or a gap in a page, not a page that is gone)
  R2  refreshes in which a cell is X or W, in which a cell went back to an earlier state after it had moved on (the
      distance to the after state rose again), in which chrome (strip, address row, sidebar) still shows the before
      state after something else already left it (stale chrome), or, where the app gave exact per-frame geometry, in
      which a rect left the path between its before and its after place (`path`)
  R3  for regions that are not live content, from the action's first changed frame on: refreshes in which a cell is U
      or E (`empty`); for the app's own content (a New Tab page, Settings: neither live nor chrome) also the ones in
      which it still shows what was there before (`previous`), only a part of what comes (`partial`) or its content
      placed for another size (`wrong_size`, with the shift in `shift_px`); and `moved`:
      refreshes in which what the region shows has another extent than it ends with (a stand-in that is not at its
      final place and size)
  R4  refreshes from the key to the frame in which the answer's base UI shows (every base-UI region left the before
      state and none is empty; an emptied page is no answer), and whether that frame came before the daemon's reply
      (`debug.action_stages`: `ack` after it, `local_in_turn` true). Printed beside it: the refreshes to the first
      change of anything and to the first base-UI change, which may not come earlier with a wrong picture

Bars: R1 0, R2 0, R3 0 and 0 moved, R4 at most NEXT_FRAME refresh and always before the reply. A number that could
not be read is None, never 0: a film with no frame before the key, or one that never came to rest, is `error`, not a
pass.
"""

from __future__ import annotations

import bisect
import json
import lzma
import struct
from collections import namedtuple

# Two pixels differ when a channel differs by more than about one bucket of `1 << shift` levels; a cell matches a
# reference when at most `share` of its sampled pixels differ.
Tolerance = namedtuple("Tolerance", "name shift share")
# The recorder's scan: exact pixels. A blinking caret or a spinner is under the share.
EXACT = Tolerance("exact", 2, 0.004)
# Frames that went through a video codec (the fixtures cut from screen recordings).
LOSSY = Tolerance("lossy", 4, 0.02)
TOLERANCES = {t.name: t for t in (EXACT, LOSSY)}

# One flat colour: the share of a cell's samples on its most common colour (tab_switch_judge.FLAT_SHARE), colours
# FLAT_SHIFT bits coarse.
FLAT_SHARE = 0.985
FLAT_SHIFT = 3
# Ink: the share of sample pairs two pixels apart along a kept line that differ (text, icons, borders; a photograph
# behind a pane has next to none at this distance). A cell has ink at INK_FLOOR and lost it at INK_LOST of the after
# picture's.
INK_SHIFT, INK_STEP = 4, 2
INK_FLOOR, INK_LOST = 0.004, 0.25
# A frame's display time and the key's come from one clock; a frame can land a little after a refresh boundary
# (tab_switch_judge.FRAME_SLACK_MS).
FRAME_SLACK_MS = 1.0
# No callback for longer than this many refreshes: the capture did not see the screen there (parity_appclock).
BLIND_REFRESHES = 1.5
# The film is at rest when its last REST_MS show the after picture in every judged cell.
REST_MS = 150.0
# "Next frame" on film: one refresh for the app's turn to commit, one for the window server to show it
# (action_stages.TARGET_FRAMES).
NEXT_FRAME = 1
# A content extent differs from the final one past this many device pixels.
MOVE_PX = 3
# A page placed for another size (`displaced`): the share of the ink that is not in place which one shift of the after
# picture explains, the share of the after picture's missing ink that this is, the least such ink worth asking about,
# and on how many of the kept lines every distance is tried first.
WRONG_SIZE_SCORE, WRONG_SIZE_SHARE, WRONG_SIZE_INK, WRONG_SIZE_LINES = 0.5, 0.15, 48, 24
# Fewer sampled pixels than this and a cell is not judged (it is listed as `unsampled`).
MIN_SAMPLES = 24
# A cell's edges are left out: a divider or a focus ring is not the cell's content.
INSET_PX = 3
GRID = (4, 4)
RANGES_KEPT = 24
RULES = ("R1", "R2", "R3", "R4")


# ----- pixels


def _tables(shift: int):
    half = (1 << shift) >> 1
    return bytes(v >> shift for v in range(256)), bytes(min(255, v + half) >> shift for v in range(256))


_TABLES = {shift: _tables(shift) for shift in (1, 2, 3, 4, 5)}
_MASKS: dict = {}


def _masks(n: int):
    """(a 1 in every byte, a 1 in the first byte of every 4) for `n` bytes."""
    hit = _MASKS.get(n)
    if hit is None:
        hit = _MASKS[n] = (int.from_bytes(b"\x01" * n, "little"), int.from_bytes(b"\x01\x00\x00\x00" * (n // 4), "little"))
    return hit


def _ones(value: int) -> int:
    return bin(value).count("1")


def _nonzero(x: int, ones: int) -> int:
    """A 1 in the low bit of every byte of `x` that is not 0."""
    return (x | x >> 1 | x >> 2 | x >> 3 | x >> 4 | x >> 5 | x >> 6 | x >> 7) & ones


def _differ_mask(a: bytes, b: bytes, shift: int) -> int:
    """A 1 in the lowest bit of every BGRA pixel (32 bits each) of two equally long runs that differs: a channel
    (never alpha) is off by more than about one bucket of `1 << shift` levels. Two bucketings half a bucket apart:
    values within half a bucket are equal in one of them, values a bucket or more apart differ in both. All of it runs
    on whole runs (no loop over pixels)."""
    n = len(a)
    ones, pixels = _masks(n)
    first, second = _TABLES[shift]
    x = int.from_bytes(a.translate(first), "little") ^ int.from_bytes(b.translate(first), "little")
    if not x:
        return 0
    y = int.from_bytes(a.translate(second), "little") ^ int.from_bytes(b.translate(second), "little")
    if not y:
        return 0
    d = _nonzero(x, ones) & _nonzero(y, ones)
    return (d | d >> 8 | d >> 16) & pixels


def differing(a: bytes, b: bytes, shift: int) -> int:
    """How many BGRA pixels of two runs differ (`_differ_mask`); runs of different lengths differ in every pixel."""
    if a == b:
        return 0
    n = len(a) - len(a) % 4
    if n == 0 or n != len(b) - len(b) % 4:
        return max(len(a), len(b)) // 4
    return _ones(_differ_mask(a[:n], b[:n], shift))


def diff_share(a: bytes, b: bytes, shift: int) -> float:
    """The share of the pixels of two runs that differ (1.0 when their lengths differ or there is none)."""
    n = len(a) // 4
    if n == 0 or len(a) != len(b):
        return 1.0
    return differing(a, b, shift) / n


def flat_share(a: bytes, shift: int = 0) -> float:
    """The share of a run's pixels on its most common colour: the least of its three channels' shares, each the best
    of the two bucketings (a flat colour that sits on a bucket's edge is still flat)."""
    n = len(a) // 4
    if n == 0:
        return 1.0
    shift = shift or FLAT_SHIFT
    least = 1.0
    for channel in range(3):
        plane = a[channel::4]
        best = 0
        for table in _TABLES[shift]:
            quantized = plane.translate(table)
            best = max(best, max(quantized.count(bytes([v])) for v in set(quantized[:: max(1, n // 96)])))
        least = min(least, best / n)
    return least


def ink(segments: list) -> float:
    """The share of sample pairs INK_STEP pixels apart along each kept line of a cell that differ (0.0 for none)."""
    pairs = edges = 0
    step = 4 * INK_STEP
    for segment in segments:
        if len(segment) <= step:
            continue
        pairs += (len(segment) - step) // 4
        edges += differing(segment[step:], segment[:-step], INK_SHIFT)
    return edges / pairs if pairs else 0.0


def extent(segments: list, starts: list, axes: list):
    """Where a cell's ink lies: [x0, x1, y0, y1] in device pixels over its kept lines, a bound None on an axis with no
    ink. `starts`: each segment's first pixel along its own axis; `axes`: 0 for a row (x), 1 for a column (y)."""
    out = [None, None, None, None]
    step = 4 * INK_STEP
    first, second = _TABLES[INK_SHIFT]
    for segment, start, axis in zip(segments, starts, axes):
        if len(segment) <= step:
            continue
        a, b = segment[step:], segment[:-step]
        if a == b:
            continue
        n = len(a) - len(a) % 4
        ones, pixels = _masks(n)
        x = int.from_bytes(a[:n].translate(first), "little") ^ int.from_bytes(b[:n].translate(first), "little")
        y = int.from_bytes(a[:n].translate(second), "little") ^ int.from_bytes(b[:n].translate(second), "little")
        d = _nonzero(x, ones) & _nonzero(y, ones)
        hit = (d | d >> 8 | d >> 16) & pixels
        if not hit:
            continue
        low = start + ((hit & -hit).bit_length() - 1) // 32
        high = start + (hit.bit_length() - 1) // 32 + INK_STEP
        k = 2 * axis
        out[k] = low if out[k] is None else min(out[k], low)
        out[k + 1] = high if out[k + 1] is None else max(out[k + 1], high)
    return out


_BITS = bytes(48 + (v & 1) for v in range(256))


def _edges(line: bytes) -> int:
    """A kept line's ink, one bit per pixel, the line's first pixel highest: pixel i + INK_STEP differs from pixel i.
    Shifting it right moves the ink towards the line's end."""
    step = 4 * INK_STEP
    a, b = line[step:], line[:-step]
    n = len(a) - len(a) % 4
    if n <= 0 or a == b:
        return 0
    ones, pixels = _masks(n)
    first, second = _TABLES[INK_SHIFT]
    x = int.from_bytes(a[:n].translate(first), "little") ^ int.from_bytes(b[:n].translate(first), "little")
    y = int.from_bytes(a[:n].translate(second), "little") ^ int.from_bytes(b[:n].translate(second), "little")
    d = _nonzero(x, ones) & _nonzero(y, ones)
    hit = (d | d >> 8 | d >> 16) & pixels
    return int(hit.to_bytes(n, "little")[::4].translate(_BITS), 2) if hit else 0


def _lines(blob: bytes, spans: list, axes: list) -> tuple:
    """A region's kept rows and its kept columns out of a frame."""
    return tuple([blob[a:b] for (a, b), which in zip(spans, axes) if which == axis] for axis in (0, 1))


def displaced(now: tuple, after: tuple):
    """Whether a region shows its after picture shifted: [dx, dy] in device pixels (one of them 0), or None.

    `now` and `after`: the region's (kept rows, kept columns) in this frame and in the after picture (`_lines`). Ink
    that is where the after picture has it is in place and left out. Of the rest, the ink that is here but not there
    (displaced) is held against the ink that is there but not here (missing), shifted along the line by every
    distance. It is the after picture at another place when one shift explains at least WRONG_SIZE_SCORE of the
    displaced ink and that is at least WRONG_SIZE_SHARE of the missing ink: content laid out for another size sits
    shifted and cut at the edge, and what is cut cannot be seen. An emptied page has no ink to explain; wallpaper and
    a third picture have ink no shift explains."""
    best = None
    for axis in (0, 1):
        pairs = []
        for a, b in zip(now[axis], after[axis]):
            here, there = _edges(a), _edges(b)
            pairs.append((here & ~there, there & ~here))
        displaced_ink = sum(_ones(here) for here, _ in pairs)
        missing = sum(_ones(there) for _, there in pairs)
        if not pairs or displaced_ink < WRONG_SIZE_INK or not missing:
            continue
        limit = max(len(line) for line in now[axis]) // 4 - 2 * INK_STEP
        # Every distance on a sample of the lines, then the best ones and their neighbours on every line.
        sample = [pair for pair in pairs[::max(1, -(-len(pairs) // WRONG_SIZE_LINES))] if pair[0] and pair[1]]
        rough = []
        for d in range(MOVE_PX + 1, limit):
            rough.append((sum(_ones(here & there >> d) for here, there in sample), d))
            rough.append((sum(_ones(here & there << d) for here, there in sample), -d))
        near = sorted({d + k for _, d in sorted(rough, reverse=True)[:8] for k in (-2, -1, 0, 1, 2) if abs(d + k) > MOVE_PX})
        for d in near:
            matched = sum(_ones(here & (there >> d if d > 0 else there << -d)) for here, there in pairs if here and there)
            if matched >= WRONG_SIZE_SCORE * displaced_ink and matched >= WRONG_SIZE_SHARE * missing:
                if best is None or matched > best[0]:
                    best = (matched, [d, 0] if axis == 0 else [0, d])
    return None if best is None else best[1]


# ----- the recorder's files


def read_scan(path: str):
    """(header, [(host seconds, the kept rows then columns as BGRA)]) of a recording's PATH.scan: complete frames only,
    oldest first (MotionScreenRecord.swift `writeScanlines`). A path that ends in .xz is read through lzma (the
    fixtures)."""
    opener = lzma.open if path.endswith(".xz") else open
    with opener(path, "rb") as handle:
        data = handle.read()
    newline = data.index(b"\n")
    head = json.loads(data[:newline])
    size = 8 + 4 * (len(head["rows"]) * head["width"] + len(head.get("columns") or []) * head["height"])
    frames, offset = [], newline + 1
    while offset + size <= len(data):
        frames.append((struct.unpack_from("<d", data, offset)[0], data[offset + 8:offset + size]))
        offset += size
    frames.sort(key=lambda frame: frame[0])
    return head, frames


def read_callbacks(path: str) -> list:
    """[(host seconds, status)] of every callback the capture gave, complete and idle, oldest first, from a recording's
    PATH.frames.json; [] when there is no such file or it holds no list."""
    try:
        with open(path) as handle:
            entries = json.load(handle).get("frames") or []
        return sorted((float(entry[0]), str(entry[1])) for entry in entries if float(entry[0]) > 0)
    except (OSError, ValueError, TypeError, IndexError, AttributeError):
        return []


class Film:
    """One recording: its complete frames, and a tick for every callback of the capture (the picture on screen at a
    tick is the last complete frame at or before it).

    head       the scan's header: width, height, rows, columns (device pixels), and for a fixture `scale`, `tolerance`
    frames     [(host seconds, pixels)]
    ticks      [(host seconds, index into frames)]
    refresh_ms the display's refresh period
    idle       whether the capture reported the refreshes in which nothing changed (then a silence is blindness)
    """

    def __init__(self, head: dict, frames: list, callbacks: list | None = None, refresh_ms: float | None = None):
        self.head, self.frames = head, frames
        times = [t for t, _ in frames]
        stamps = sorted({t for t, _ in callbacks or []} | set(times))
        self.idle = any(status == "idle" for _, status in callbacks or [])
        self.ticks = []
        for t in stamps:
            index = bisect.bisect_right(times, t + 1e-7) - 1
            if index >= 0:
                self.ticks.append((t, index))
        self.refresh_ms = float(refresh_ms or head.get("refresh_ms") or 0) or self._refresh()
        self.tolerance = TOLERANCES.get(str(head.get("tolerance")), EXACT)
        self.scale = float(head.get("scale") or 1.0)

    def _refresh(self):
        """The shortest common interval between ticks: the median of the intervals under 1.5 times the least."""
        gaps = sorted((b[0] - a[0]) * 1000.0 for a, b in zip(self.ticks, self.ticks[1:]) if b[0] - a[0] > 0.002)
        if not gaps:
            return None
        near = [g for g in gaps if g < gaps[0] * 1.5]
        return near[len(near) // 2]

    def slots(self, index: int) -> int:
        """Display refreshes the tick at `index` stayed on screen: to the next tick, at least one; one for the last."""
        if index + 1 >= len(self.ticks) or not self.refresh_ms:
            return 1
        gap = (self.ticks[index + 1][0] - self.ticks[index][0]) * 1000.0
        return max(1, int((gap - FRAME_SLACK_MS) / self.refresh_ms + 0.999))


def load_film(path: str, refresh_ms: float | None = None) -> Film:
    """The film at `path` (the movie's path, or its .scan / .scan.xz): the scan beside it, and its frames.json."""
    base = path
    for suffix in (".xz", ".scan"):
        if base.endswith(suffix):
            base = base[:-len(suffix)]
    scan = next((p for p in (base + ".scan", base + ".scan.xz") if _exists(p)), base + ".scan")
    head, frames = read_scan(scan)
    return Film(head, frames, read_callbacks(base + ".frames.json"), refresh_ms)


def _exists(path: str) -> bool:
    try:
        with open(path, "rb"):
            return True
    except OSError:
        return False


# ----- regions and cells


def lattice(width: int, height: int, step: int, rows: tuple = (), columns: tuple = (), budget: int = 0, seconds: float = 0.0,
            refresh_ms: float = 16.667) -> tuple:
    """The rows and columns to keep (device pixels) for a window of `width` by `height`: one every `step`, and the
    extra ones asked for (a row through a thin strip). With `budget` (bytes) and `seconds`, the step grows until that
    many seconds of frames that all changed fit the recorder's scan file."""
    width, height, step = int(width), int(height), max(2, int(step))
    while True:
        kept_rows = sorted({y for y in range(step // 2, height, step)} | {int(y) for y in rows if 0 <= int(y) < height})
        kept_columns = sorted({x for x in range(step // 2, width, step)} | {int(x) for x in columns if 0 <= int(x) < width})
        if not budget or not seconds:
            return kept_rows, kept_columns
        record = 8 + 4 * (len(kept_rows) * width + len(kept_columns) * height)
        if record * seconds * 1000.0 / refresh_ms <= budget or step >= min(width, height) // 4:
            return kept_rows, kept_columns
        step = int(step * 1.25) + 1


def cells_of(head: dict, rect: tuple, grid: tuple = GRID, inset: int = INSET_PX) -> list:
    """The cells of `rect` (x0, y0, x1, y1 in device pixels) cut `grid` (columns, rows): per cell
    {"rect", "spans" [(start, end) into a frame's bytes], "starts", "axes", "pixels"}. A kept row gives a cell the part
    of it inside the cell, a kept column likewise; a cell that no kept line crosses has no span."""
    width, height = int(head["width"]), int(head["height"])
    rows, columns = head["rows"], head.get("columns") or []
    column_base = 4 * len(rows) * width
    x0, y0, x1, y1 = (int(round(v)) for v in rect)
    x0, y0, x1, y1 = max(0, x0), max(0, y0), min(width, x1), min(height, y1)
    across, down = max(1, int(grid[0])), max(1, int(grid[1]))
    out = []
    for j in range(down):
        for i in range(across):
            cx0, cx1 = x0 + (x1 - x0) * i // across + inset, x0 + (x1 - x0) * (i + 1) // across - inset
            cy0, cy1 = y0 + (y1 - y0) * j // down + inset, y0 + (y1 - y0) * (j + 1) // down - inset
            spans, starts, axes = [], [], []
            if cx1 - cx0 >= 4 and cy1 - cy0 >= 4:
                for k, y in enumerate(rows):
                    if cy0 <= y < cy1:
                        spans.append((4 * (k * width + cx0), 4 * (k * width + cx1)))
                        starts.append(cx0)
                        axes.append(0)
                for k, x in enumerate(columns):
                    if cx0 <= x < cx1:
                        spans.append((column_base + 4 * (k * height + cy0), column_base + 4 * (k * height + cy1)))
                        starts.append(cy0)
                        axes.append(1)
            out.append({"rect": (cx0, cy0, cx1, cy1), "spans": spans, "starts": starts, "axes": axes,
                        "pixels": sum(end - start for start, end in spans) // 4})
    return out


def region_rect(region: dict, scale: float) -> tuple:
    """A region's rect in device pixels: `px` [x0, y0, x1, y1] as given, else `rect` [x, y, w, h] in window points from
    the top-left (`debug.pane_chrome`'s) times the film's scale."""
    if region.get("px"):
        return tuple(region["px"])
    x, y, w, h = region["rect"][:4]
    return (x * scale, y * scale, (x + w) * scale, (y + h) * scale)


class _Cell:
    """One cell of one region, with its pictures in the reference frames (before, the rehearsed in-betweens, after)."""

    __slots__ = ("region", "name", "index", "spans", "starts", "axes", "refs", "flat", "ink_after", "extent_after",
                 "share", "changes", "reached", "seen", "result")

    def segments(self, blob: bytes) -> list:
        return [blob[start:end] for start, end in self.spans]


def _classify(cell: _Cell, segments: list, picture: bytes, tolerance: Tolerance) -> tuple:
    """(places, kind) of a cell's picture: the references it matches (0 before, k the k-th in-between, last after),
    and when it matches none "U" (one flat colour), "E" (it lost its ink against the after picture) or "X"."""
    places, known = [], {}
    for place, reference in enumerate(cell.refs):
        same = known.get(id(reference))
        if same is None:
            same = known[id(reference)] = picture == reference or diff_share(picture, reference, tolerance.shift) <= cell.share
        if same:
            places.append(place)
    if places:
        return tuple(places), ""
    if flat_share(picture) >= FLAT_SHARE:
        return (), "U"
    if cell.ink_after >= INK_FLOOR and ink(segments) <= INK_LOST * cell.ink_after:
        return (), "E"
    return (), "X"


# ----- geometry


def off_path(samples: list, before: dict, after: dict, slack: float = 1.0) -> dict:
    """Per-frame rects from the app (`debug.motion trace_*`: `samples` [(host seconds, {id: [x, y, w, h]})], oldest
    first) against the rects each id had before the action and has after it: a frame is off the path when a coordinate
    of a rect lies outside the span between its before and its after value, or lies farther from its after value than
    it already was (springs here have damping 1: no overshoot, no way back). An id with no before rect (a new pane)
    may start anywhere inside the window and must only never move away from its after rect; an id with no after rect
    (a closed pane) is not judged. {"frames": [(seconds, id, coordinate, value)], "ids": [...], "worst": points}."""
    frames, ids, worst = [], set(), 0.0
    nearest: dict = {}
    for t, rects in samples:
        for name, rect in rects.items():
            final = after.get(name)
            if final is None:
                continue
            start = before.get(name)
            for k in range(4):
                value, end = float(rect[k]), float(final[k])
                distance = abs(value - end)
                off = 0.0
                if start is not None:
                    low, high = min(float(start[k]), end), max(float(start[k]), end)
                    off = max(low - value, value - high, 0.0)
                best = nearest.get((name, k))
                if best is not None and distance > best + slack:
                    off = max(off, distance - best)
                nearest[(name, k)] = distance if best is None else min(best, distance)
                if off > slack:
                    frames.append((t, name, "xywh"[k], round(value, 2)))
                    ids.add(name)
                    worst = max(worst, off)
    return {"frames": frames, "ids": sorted(ids), "worst": round(worst, 2)}


# ----- the rules


def _runs(text: str) -> str:
    """A string of states as runs: "BBB##A" is "B3 #2 A1"."""
    out, i = [], 0
    while i < len(text):
        j = i
        while j < len(text) and text[j] == text[i]:
            j += 1
        out.append(f"{text[i]}{j - i}")
        i = j
    return " ".join(out)


def _in_span(spans, name: str, t: float, slack: float) -> bool:
    for span in spans or ():
        names = span.get("regions")
        if names and not any(name == prefix or name.startswith(prefix) for prefix in names):
            continue
        if span["t0"] - slack <= t <= span["t1"] + slack:
            return True
    return False


def _ranges(ticks: list, at_ms, slots, refresh: float) -> list:
    """Flagged ticks as [[from ms, to ms]] after the key, neighbours joined, at most RANGES_KEPT."""
    out = []
    for i in sorted(ticks):
        start, end = at_ms[i], at_ms[i] + slots[i] * refresh
        if out and start - out[-1][1] < refresh / 2:
            out[-1][1] = round(end, 1)
        elif len(out) < RANGES_KEPT:
            out.append([round(start, 1), round(end, 1)])
    return out


def error(text: str) -> dict:
    """A film that could not be judged: every rule None, and why."""
    return {"error": text, "R1": None, "R2": None, "R3": None, "R4": None, "pass": None}


LETTER = {"U": "#", "E": "_", "W": "w", "X": "x", "R": "r", "T": "~", "M": "m", "A": "A", "B": "B", "P": "p"}


def judge(film: Film, regions: list, marks: list, between: tuple = (), spans: tuple = (), stages: tuple = (),
          noise: frozenset = frozenset(), geometry: dict | None = None, end_s: float | None = None,
          tolerance: Tolerance | None = None, input_path: str | None = None, after: bytes | None = None,
          rest_ms: float = REST_MS, previous: dict | None = None, next_frame: int = NEXT_FRAME) -> dict:
    """One filmed action against the four rules (module doc).

    film      the recording (`load_film`)
    regions   [{"id", "rect" [x, y, w, h] window points or "px" [x0, y0, x1, y1] device pixels, "live": bool (a
              browser page or a terminal grid), "chrome": bool (strip, address row, sidebar: it changes in one frame
              and never lags the rest), "base_ui": bool (R4 is timed on these; default every chrome region that
              changes), "grid": [columns, rows], "strict": bool (no differing pixel is forgiven: for a stand-in that
              must be the live picture to the pixel)}]: where things are before the action and after it (a pane that
              closes is a region too; regions may overlap, a refresh counts once). A region that is neither live nor
              chrome is static: the app's own content (a New Tab page, Settings), final from the action's first frame
    marks     host seconds of each key of the action, oldest first (one for a single action)
    between   for a burst: the frame's pixels of the rehearsed state after each key but the last, in order
    spans     [{"t0", "t1" host seconds, "regions": [id prefixes] or absent for all, "padded": bool}]: when the app
              itself says an animation runs (`debug.motion` spans): a third picture inside one is T, not X; with
              `padded` a flat cell inside it is T too (a held terminal picture beside its padding)
    stages    per key, `debug.action_stages`' reply with `sent_at` added: `input_wait_ms`, `stages_ms`, `local_in_turn`
    noise     {(region id, cell index)} that change by themselves (`still` on the control film): not judged, counted
              `masked`
    geometry  {region id: `off_path`'s result}: frames in which the app's own rects left the path are R2 as well
    end_s     judge up to here (default: the film's end)
    after     the after picture when the film's last frame is not it (a frame's pixels, as `between`)
    rest_ms   how long the film must show the after picture at its end to count as at rest
    previous  {region id: [[t0, t1] host seconds]}: when the app itself says the region still showed the leaving
              tab's content. Pixels cannot tell that for a region marked "replaced" (the action puts other content
              there) whose picture is the same before and after: without the app's word that is not readable
    next_frame  R4's bar in refreshes
    """
    tolerance = tolerance or film.tolerance
    refresh = film.refresh_ms
    if not film.ticks:
        return error("the film holds no frame")
    if not refresh or refresh <= 0:
        return error("the film's refresh period is not known")
    if not marks:
        return error("no key time was given")
    slack = FRAME_SLACK_MS / 1000.0
    times = [t for t, _ in film.ticks]
    first = bisect.bisect_right(times, marks[0] + slack) - 1
    if first < 0:
        return error("the film holds no frame from before the key")
    last = len(film.ticks) - 1 if end_s is None else bisect.bisect_right(times, end_s) - 1
    if last <= first:
        return error("the film holds no frame after the key")
    reference_blobs = [film.frames[film.ticks[first][1]][1], *between, after or film.frames[film.ticks[last][1]][1]]
    final = len(reference_blobs) - 1

    by_region, unsampled, masked = {}, {}, {}
    for region in regions:
        name = region["id"]
        for index, raw in enumerate(cells_of(film.head, region_rect(region, film.scale), tuple(region.get("grid") or GRID))):
            if raw["pixels"] < MIN_SAMPLES:
                unsampled[name] = unsampled.get(name, 0) + 1
                continue
            if (name, index) in noise:
                masked[name] = masked.get(name, 0) + 1
                continue
            cell = _Cell()
            cell.region, cell.name, cell.index = region, name, index
            cell.spans, cell.starts, cell.axes = raw["spans"], raw["starts"], raw["axes"]
            cell.refs = []
            for blob in reference_blobs:
                picture = b"".join(cell.segments(blob))
                same = next((r for r in cell.refs if r == picture), None)
                cell.refs.append(picture if same is None else same)
            after_segments = cell.segments(reference_blobs[-1])
            cell.ink_after = ink(after_segments)
            cell.extent_after = extent(after_segments, cell.starts, cell.axes)
            cell.share = 0.0 if region.get("strict") else tolerance.share
            cell.changes = cell.refs[0] is not cell.refs[-1] and diff_share(cell.refs[0], cell.refs[-1], tolerance.shift) > cell.share
            cell.flat = [flat_share(r) >= FLAT_SHARE for r in cell.refs]
            cell.reached, cell.seen, cell.result = 0, None, None
            by_region.setdefault(name, []).append(cell)
    order = [region["id"] for region in regions if region["id"] in by_region]
    if not order:
        return error("no region of the action is crossed by a kept row or column")
    info = {name: by_region[name][0].region for name in order}
    static = {name for name in order if not info[name].get("live") and not info[name].get("chrome")}

    # Every tick after the key: each cell's state, each region's summary.
    index_of = list(range(first + 1, last + 1))
    at_ms = {i: (film.ticks[i][0] - marks[0]) * 1000.0 for i in index_of}
    slots = {i: (film.slots(i) if i < last else 1) for i in index_of}
    blind = sum(slots[i] - 1 for i in index_of if film.idle and i < last
                and (film.ticks[i + 1][0] - film.ticks[i][0]) * 1000.0 > BLIND_REFRESHES * refresh)
    flagged = {name: {key: {} for key in ("R1", "R2", "R3")} | {key: set() for key in ("stale", "regress", "moved", "designed", "empty", "previous", "partial", "wrong_size", "empty_part")}
               for name in order}
    whole = {name: (lambda raw: (raw["spans"], raw["axes"]))(cells_of(film.head, region_rect(info[name], film.scale), (1, 1), 0)[0])
             for name in order if not info[name].get("chrome")}  # every kept line across a whole page or pane
    shifts, shift_of = {}, {}  # (region, its pixels) -> `displaced`'s word; region -> the last shift found
    left: dict = {}        # region -> the first tick in which it showed anything but its before picture
    states = {name: [] for name in order}     # per tick: each cell's state, one letter each
    content_at = {name: [] for name in order}  # per tick: a cell of the region shows structured content
    at_final = {name: [] for name in order}   # per tick: every cell shows its after picture
    places_at = {name: [] for name in order}  # per tick: each cell's matched places, for R4
    for i in index_of:
        t, frame = film.ticks[i]
        blob = film.frames[frame][1]
        for name in order:
            region = info[name]
            in_span = _in_span(spans, name, t, refresh / 1000.0)
            padded = in_span and _in_span([span for span in spans if span.get("padded")], name, t, refresh / 1000.0)
            found, cell_places, all_final = [], [], True
            for cell in by_region[name]:
                segments = cell.segments(blob)
                picture = b"".join(segments)
                if picture != cell.seen:
                    cell.seen, cell.result = picture, _classify(cell, segments, picture, tolerance)
                places, kind = cell.result
                cell_places.append(places)
                if places:
                    place = min((p for p in places if p >= cell.reached), default=max(places))
                    if place < cell.reached:
                        state = "R"  # it went back: the distance to the after state rose again
                    else:
                        # A reference that is one flat colour says little: a blank frame matches it too. Showing it
                        # is no step forward, so what comes after it is no step back.
                        if not cell.flat[place]:
                            cell.reached = place
                        state = "A" if place == final else "B" if place == 0 else "M"
                else:
                    # Inside an animation the app reports, a third picture is the designed in-between. In chrome a
                    # cell without ink is one too (a tab slides out of it): there the strip's own per-tick judge
                    # decides, not pixels. A page that goes blank while something animates is still blank.
                    state = "T" if in_span and (kind == "X" or padded or region.get("chrome")) else kind
                all_final = all_final and final in places
                found.append((cell, state, segments))
            # A page with its content there but placed for another size (the after picture, shifted and cut at the
            # region's edge) is neither empty nor a part of what comes: every cell that is not right is W.
            if name in whole and not in_span and any(state in "UE" for _, state, _ in found):
                key = (name, b"".join(blob[a:b] for a, b in whole[name][0]))
                if key not in shifts:
                    shifts[key] = displaced(_lines(blob, *whole[name]), _lines(reference_blobs[-1], *whole[name]))
                if shifts[key]:
                    shift_of[name] = shifts[key]
                    found = [(cell, "W" if state in "UEX" else state, segments) for cell, state, segments in found]
            letters, inked = [], False
            for n_cell, (cell, state, segments) in enumerate(found):
                letters.append(state)
                # Structured content: a third picture, or a reference that is not one flat colour.
                inked = inked or state in "XTWR" or (state in "ABM" and not all(cell.flat[p] for p in cell_places[n_cell]))
                if state in ("U", "E"):
                    flagged[name]["R1"].setdefault(i, []).append(cell.index)
                elif state in ("X", "R", "W"):
                    flagged[name]["R2"].setdefault(i, []).append(cell.index)
                    if state == "R":
                        flagged[name]["regress"].add(i)
                    elif state == "W":
                        flagged[name]["wrong_size"].add(i)
                elif state == "T":
                    flagged[name]["designed"].add(i)
                if state in ("X", "T") and not region.get("live") and not in_span:
                    now = extent(segments, cell.starts, cell.axes)
                    if any(a is not None and b is not None and abs(a - b) > MOVE_PX for a, b in zip(now, cell.extent_after)):
                        flagged[name]["moved"].add(i)
            if name not in left and any(state != "B" for state in letters):
                left[name] = i
            states[name].append("".join(letters))
            content_at[name].append(inked)
            at_final[name].append(all_final)
            places_at[name].append(cell_places)
        # Stale chrome: a chrome region that changes still shows its before picture while another region left its own.
        if any(i2 <= i for i2 in left.values()):
            for name in order:
                if (info[name].get("chrome") and name not in left and any(c.changes for c in by_region[name])
                        and not _in_span(spans, name, t, refresh / 1000.0)):
                    flagged[name]["stale"].add(i)
                    flagged[name]["R2"].setdefault(i, [])
    first_change = min(left.values()) if left else None

    # R3, from the action's first frame on. A region that is not live is never empty; a static one is final at once:
    # it shows neither what was there before (previous) nor a part of what comes (partial). A static region with the
    # same picture before and after (a New Tab page opened from a New Tab page) that is emptied on the way was replaced:
    # what it showed until then was the previous content, which no pixel could tell from the new.
    timeline = {name: [] for name in order}
    told, source, undecided = previous or {}, {}, []
    for name in order:
        cells = by_region[name]
        changing = any(c.changes for c in cells)
        replaced = name in static and not changing and name in left and left[name] in flagged[name]["R1"]
        if name in static:
            source[name] = "app" if name in told else "pixels" if changing else "the blank that follows" if replaced else None
            if source[name] is None and info[name].get("replaced"):
                undecided.append(name)
        for n, i in enumerate(index_of):
            found = set(states[name][n])
            blank = [cells[k].index for k, state in enumerate(states[name][n]) if state in "UE"]
            if at_final[name][n]:
                letter = "A"
            else:
                letter = next((s for s in "UEWXRTM" if s in found), "B" if found <= {"B"} else "P")
            timeline[name].append(LETTER[letter] * slots[i])
            if blank and content_at[name][n]:
                flagged[name]["empty_part"].add(i)
            if info[name].get("live") or first_change is None or i < first_change:
                continue
            if "W" in found:
                flagged[name]["R3"][i] = [cells[k].index for k, state in enumerate(states[name][n]) if state == "W"]
            elif blank:
                flagged[name]["empty"].add(i)
                flagged[name]["R3"][i] = blank
            elif name in told:
                if any(t0 - slack <= film.ticks[i][0] <= t1 + slack for t0, t1 in told[name]):
                    flagged[name]["previous"].add(i)
                    flagged[name]["R3"][i] = []
            elif replaced and i < left[name]:
                flagged[name]["previous"].add(i)
                flagged[name]["R3"][i] = []
            elif name in static and changing and not at_final[name][n]:
                if found <= {"B"}:
                    flagged[name]["previous"].add(i)
                    flagged[name]["R3"][i] = []
                elif found - {"A", "M", "T"}:
                    flagged[name]["partial"].add(i)
                    flagged[name]["R3"][i] = [cells[k].index for k, state in enumerate(states[name][n]) if state not in "AMT"]

    # The app's own rects (where it gave them): the frames in which one left its path, on the tick that showed them.
    path = {}
    for name, result in (geometry or {}).items():
        ticks = set()
        for sample in result.get("frames") or []:
            i = bisect.bisect_right(times, sample[0] + slack) - 1
            if first < i <= last:
                ticks.add(i)
        path[name] = ticks
        if name in flagged:
            for i in ticks:
                flagged[name]["R2"].setdefault(i, [])

    def spent(ticks) -> int:
        return sum(slots[i] for i in ticks)

    def across(key: str) -> set:
        return set().union(*(set(flagged[name][key]) for name in order))

    def total(rule: str) -> dict:
        ticks = across(rule) | (set().union(*path.values()) if rule == "R2" and path else set())
        cells = {name: sorted({c for found in flagged[name][rule].values() for c in found}) for name in order if flagged[name][rule]}
        return {"frames": spent(ticks), "ms": round(spent(ticks) * refresh, 1), "stored": len({film.ticks[i][1] for i in ticks}),
                "regions": list(cells), "ranges_ms": _ranges(ticks, at_ms, slots, refresh), "cells": cells}

    out = {rule: total(rule) for rule in ("R1", "R2", "R3")}
    out["R2"].update({key: spent(across(key)) for key in ("regress", "stale", "designed")})
    out["R2"]["off_path"] = spent(set().union(*path.values())) if path else 0
    out["R1"]["part"] = spent(across("empty_part"))
    out["R3"].update({key: spent(across(key)) for key in ("empty", "previous", "partial", "wrong_size", "moved")})
    out["R3"]["moved_regions"] = [name for name in order if flagged[name]["moved"]]

    # At rest: every judged cell shows its after picture from some tick on, and for a region that showed anything else
    # that tick is `rest_ms` before the end.
    final_at, unsettled = {}, []
    rest_from = film.ticks[last][0] - rest_ms / 1000.0
    for name in order:
        k = len(index_of)
        while k > 0 and at_final[name][k - 1]:
            k -= 1
        final_at[name] = index_of[k] if k < len(index_of) else None
        if final_at[name] is None or ((k > 0 or name in left) and film.ticks[final_at[name]][0] > rest_from + slack):
            unsettled.append(name)

    timed = len(marks) if final == len(marks) else 1
    out["R3"]["undecided"] = undecided
    r4 = out["R4"] = base_ui(film, marks, stages, by_region, order, index_of, places_at, states, left, final, input_path, next_frame)
    # A change that comes before the answer may not be a wrong picture: those refreshes, already under R1 and R2.
    answer = r4.pop("answer_index")
    r4["wrong_before_answer"] = None if answer is None else spent(i for i in across("R1") | across("R2") if i < answer)
    out["regions"] = {}
    for name in order:
        cells = by_region[name]
        keys = []
        for k in range(1, timed + 1):
            steps = [n for n, c in enumerate(cells) if c.refs[k - 1] is not c.refs[k]]
            row = {"key": k, "first_ms": None, "final_ms": None, "frames_to_first": None, "frames_to_final": None}
            for n, i in enumerate(index_of):
                if not steps or film.ticks[i][0] <= marks[k - 1] + slack:
                    continue
                shown = [bool(places_at[name][n][c]) and max(places_at[name][n][c]) >= k for c in steps]
                since = (film.ticks[i][0] - marks[k - 1]) * 1000.0
                if row["first_ms"] is None and (any(shown) if k > 1 else left.get(name, last + 1) <= i):
                    row["first_ms"], row["frames_to_first"] = round(since, 1), max(1, int((since - FRAME_SLACK_MS) / refresh + 0.999))
                if all(shown):
                    row["final_ms"], row["frames_to_final"] = round(since, 1), max(1, int((since - FRAME_SLACK_MS) / refresh + 0.999))
                    break
            keys.append(row)
        out["regions"][name] = {
            "kind": "live" if info[name].get("live") else "chrome" if info[name].get("chrome") else "static",
            "previous_from": source.get(name),
            "method": "geometry+pixels" if name in path else "pixels", "cells": len(cells),
            "changing": sum(1 for c in cells if c.changes), "masked": masked.get(name, 0), "unsampled": unsampled.get(name, 0),
            "first_change_ms": None if name not in left else round(at_ms[left[name]], 1),
            # Refreshes behind the action's first changed frame: 0 is "in the same frame as the first thing that changed".
            "lag_first": None if name not in left else spent(i for i in index_of if first_change <= i < left[name]),
            "lag_final": None if final_at[name] is None or first_change is None
            else spent(i for i in index_of if first_change <= i < final_at[name]),
            "final_ms": None if final_at[name] is None else round(at_ms[final_at[name]], 1) if final_at[name] > first + 1 or name in left else 0.0,
            "R1": spent(flagged[name]["R1"]), "R2": spent(flagged[name]["R2"]), "R3": spent(flagged[name]["R3"]),
            **{key: spent(flagged[name][key]) for key in ("empty", "empty_part", "previous", "partial", "wrong_size", "moved",
                                                          "stale", "regress", "designed")},
            "shift_px": shift_of.get(name),
            "off_path": None if name not in path else spent(path[name]), "per_key": keys,
            "timeline": _runs("".join(timeline[name]))}
    for region in regions:
        if region["id"] not in by_region:
            out["regions"][region["id"]] = {"method": "none", "cells": 0, "masked": masked.get(region["id"], 0),
                                            "unsampled": unsampled.get(region["id"], 0)}
    out["film"] = {"refreshes": sum(slots.values()), "ticks": len(index_of),
                   "stored": len({film.ticks[i][1] for i in index_of}), "refresh_ms": round(refresh, 3),
                   "seconds": round(film.ticks[last][0] - film.ticks[first][0], 3), "idle_reported": film.idle,
                   "blind_frames": blind, "tolerance": tolerance.name, "settled": not unsettled, "unsettled": unsettled,
                   "first_change_ms": None if first_change is None else round(at_ms[first_change], 1)}
    if unsettled:
        out["error"] = f"the film did not come to rest: {', '.join(unsettled)} not at the after picture through its last {rest_ms:.0f} ms"
    elif undecided:
        out["error"] = (f"previous not decidable from pixels: {', '.join(undecided)} shows the same picture before and after, "
                        "and the app did not say what it showed")
    out["pass"] = passes(out)
    return out


def base_ui(film: Film, marks: list, stages, by_region: dict, order: list, index_of: list, places_at: dict, states: dict,
            left: dict, final: int, input_path, next_frame: int = NEXT_FRAME) -> dict:
    """R4. Per key, three counts of display refreshes from the key, and whether the answer came before the daemon's
    reply. The base UI is every region marked `base_ui`, else every chrome region and every region of the app's own
    content (neither live nor chrome) that changes, else every region that changes.

    frames_to_first_change   the first change of anything judged, base UI or not
    frames_to_first_chrome   the first base-UI region left the state before the key
    frames_to_base_ui        the answer's base UI shows: every base-UI region left that state and no content among
                             them is empty (U or E). For a close that is the frame in which the closing thing is gone,
                             or its exit began, in its chrome and its content together. An emptied page is no answer
                             (it is R1), and a tab that stays while its page is gone holds this number back.

    The bar is on the third (`next_frame`: at most `next_frame` refreshes, NEXT_FRAME unless given). For the first key
    "left" is any picture but the before one; for a later key of a burst it is the rehearsed state after that key, or
    a later one. The other conditions of the bar are printed apart: `local_in_turn` and `chrome_before_ack` (the app's
    own stage row), and `before_reply`, the film's own word: the answer's frame was displayed before the reply.
    `one_frame` and `two_frames` count the keys answered within one and two refreshes. `offset_ms` is the display time
    of the first base-UI change less the app's own `chrome` time: how far the film runs behind the app's clock."""
    refresh, slack = film.refresh_ms, FRAME_SLACK_MS / 1000.0
    changing = [name for name in order if any(c.changes for c in by_region[name])]
    marked = [name for name in order if by_region[name][0].region.get("base_ui")]
    own = [name for name in changing if not by_region[name][0].region.get("live")]
    base = marked or own or changing
    out = {"frames_to_base_ui": None, "ms_to_base_ui": None, "frames_to_first_chrome": None, "frames_to_first_change": None,
           "next_frame": None, "bar_frames": next_frame, "one_frame": None, "two_frames": None, "before_reply": None,
           "local_in_turn": None, "chrome_before_ack": None, "offset_ms": None, "regions": base, "input_path": input_path,
           "keys": len(marks), "per_key": [], "answer_index": None}

    def frames(t: float, mark: float) -> int:
        return max(1, int(((t - mark) * 1000.0 - FRAME_SLACK_MS) / refresh + 0.999))

    if left:
        out["frames_to_first_change"] = frames(film.ticks[min(left.values())][0], marks[0])
    if not base:
        out["error"] = "no region of the action changes: there is no base UI to time"
        return out
    timed = len(marks) if final == len(marks) else 1  # without a rehearsal only the first key of a burst is timed
    for k in range(1, timed + 1):
        mark = marks[k - 1]
        row = {"key": k, "frames": None, "ms": None, "frames_first": None, "next_frame": None, "before_reply": None,
               "local_in_turn": None, "chrome_before_ack": None, "offset_ms": None}
        firsts, answers, waiting = [], [], []
        for name in base:
            cells = by_region[name]
            steps = [n for n, c in enumerate(cells) if c.refs[k - 1] is not c.refs[k]] if k > 1 else list(range(len(cells)))
            if not steps:
                continue
            first = answer = None
            for n, i in enumerate(index_of):
                if film.ticks[i][0] <= mark + slack:
                    continue
                if k == 1:
                    moved = any(state != "B" for state in states[name][n])
                else:
                    moved = any(places_at[name][n][c] and min(places_at[name][n][c]) >= k for c in steps)
                if not moved:
                    continue
                if first is None:
                    first = i
                # In chrome a cell is flat while a tab slides out of it; a page or a pane that is empty has not answered.
                if cells[0].region.get("chrome") or not set(states[name][n]) & {"U", "E", "W"}:
                    answer = i
                    break
            if first is not None:
                firsts.append(film.ticks[first][0])
            if answer is None:
                waiting.append(name)
            else:
                answers.append((film.ticks[answer][0], answer))
        if firsts:
            row["frames_first"] = frames(min(firsts), mark)
        if waiting or not answers:
            row["error"] = "the base UI never answered this key: " + ", ".join(waiting or base)
            out["per_key"].append(row)
            continue
        at, index = max(answers)
        out["answer_index"] = index
        row["frames"], row["ms"] = frames(at, mark), round((at - mark) * 1000.0, 1)
        row["next_frame"] = row["frames"] <= next_frame
        stage = stages[k - 1] if k - 1 < len(stages or ()) and isinstance(stages[k - 1], dict) else None
        if stage is not None:
            ms = stage.get("stages_ms") or {}
            sent, waited = _number(stage.get("sent_at")), _number(stage.get("input_wait_ms"))
            ack, chrome_ms = _number(ms.get("ack")), _number(ms.get("chrome"))
            row["local_in_turn"] = stage.get("local_in_turn") if isinstance(stage.get("local_in_turn"), bool) else None
            row["input_wait_ms"], row["chrome_ms"], row["ack_ms"] = waited, chrome_ms, ack
            if chrome_ms is not None and ack is not None:
                row["chrome_before_ack"] = chrome_ms <= ack
            if sent is not None and waited is not None:
                start = sent + waited / 1000.0
                if chrome_ms is not None:
                    row["offset_ms"] = round((min(firsts) - (start + chrome_ms / 1000.0)) * 1000.0, 1)
                if ack is not None:
                    row["reply_ms"] = round((start + ack / 1000.0 - mark) * 1000.0, 1)
                    row["before_reply"] = at < start + ack / 1000.0
        out["per_key"].append(row)
    rows = out["per_key"]
    firsts = [row["frames_first"] for row in rows if row["frames_first"] is not None]
    out["frames_to_first_chrome"] = max(firsts) if len(firsts) == len(rows) else None
    if any(row["frames"] is None for row in rows):
        out["error"] = next(row["error"] for row in rows if row.get("error"))
        out["answer_index"] = None
        return out
    worst = max(rows, key=lambda row: row["frames"])
    out["frames_to_base_ui"], out["ms_to_base_ui"] = worst["frames"], worst["ms"]
    out["next_frame"] = all(row["next_frame"] for row in rows)
    out["one_frame"] = sum(1 for row in rows if row["frames"] == 1)
    out["two_frames"] = sum(1 for row in rows if row["frames"] <= 2)
    for key in ("before_reply", "local_in_turn", "chrome_before_ack"):
        values = [row[key] for row in rows]
        out[key] = None if any(v is None for v in values) else all(values)
    offsets = sorted(row["offset_ms"] for row in rows if row["offset_ms"] is not None)
    out["offset_ms"] = offsets[len(offsets) // 2] if offsets else None
    if timed < len(marks):
        out["note"] = f"{len(marks)} keys, the first timed: no rehearsed in-between states were given"
    return out


def _number(value):
    return float(value) if isinstance(value, (int, float)) and not isinstance(value, bool) else None


def bar(r4: dict):
    """R4's bar, as the coordinator set it (2026-12-07): at most NEXT_FRAME refresh on film from the key (`sent_at`) to
    the frame in which the answer's base UI shows, AND `local_in_turn`, AND `chrome` before `ack`, and that frame is on
    screen before the reply. True, False, or None when one of them could not be read and none is False."""
    parts = [r4.get("next_frame"), r4.get("local_in_turn"), r4.get("chrome_before_ack"), r4.get("before_reply")]
    if any(part is False for part in parts):
        return False
    return None if any(part is None for part in parts) else True


def passes(result: dict):
    """Whether a judged action meets all four bars: False when a count is over its bar, None when nothing is over but
    something could not be read (the film did not settle, the capture had holes, a stage row is missing), else True."""
    if any(result.get(rule) is None for rule in RULES):
        return None
    over = (result["R1"]["frames"] or result["R2"]["frames"] or result["R3"]["frames"] or result["R3"].get("moved")
            or bar(result["R4"]) is False)
    if over:
        return False
    if result.get("error") or result["film"]["blind_frames"] or bar(result["R4"]) is None:
        return None
    return True


def still(film: Film, regions: list, start_s: float | None = None, end_s: float | None = None,
          tolerance: Tolerance | None = None) -> dict:
    """A film in which nothing was done (the control). `noise`: the cells that changed by themselves, to leave out of
    the action films taken beside it. And the counts the same stretch gets from `judge` with nothing left out, its
    first frame as before and its last as after: a still app gives 0, 0, 0 and no change.
    {"noise": {(region id, cell index)}, "cells", "changed": {region: cells}, "R1", "R2", "R3", "first_change_ms"}"""
    tolerance = tolerance or film.tolerance
    if len(film.ticks) < 2:
        return {"error": "the control film holds fewer than two frames", "noise": frozenset(), "R1": None, "R2": None, "R3": None}
    times = [t for t, _ in film.ticks]
    first = 0 if start_s is None else max(0, bisect.bisect_right(times, start_s) - 1)
    last = len(times) - 1 if end_s is None else max(first, bisect.bisect_right(times, end_s) - 1)
    reference = film.frames[film.ticks[first][1]][1]
    later = [film.frames[frame][1] for frame in sorted({film.ticks[i][1] for i in range(first + 1, last + 1)} - {film.ticks[first][1]})]
    noise, changed, total = set(), {}, 0
    for region in regions:
        for index, raw in enumerate(cells_of(film.head, region_rect(region, film.scale), tuple(region.get("grid") or GRID))):
            if raw["pixels"] < MIN_SAMPLES:
                continue
            total += 1
            picture = b"".join(reference[a:b] for a, b in raw["spans"])
            for blob in later:
                now = b"".join(blob[a:b] for a, b in raw["spans"])
                if now != picture and diff_share(now, picture, tolerance.shift) > tolerance.share:
                    noise.add((region["id"], index))
                    changed[region["id"]] = changed.get(region["id"], 0) + 1
                    break
    judged = judge(film, regions, [film.ticks[first][0]], end_s=end_s, tolerance=tolerance)
    return {"noise": frozenset(noise), "cells": total, "changed": changed, "error": judged.get("error"),
            "R1": (judged.get("R1") or {}).get("frames"), "R2": (judged.get("R2") or {}).get("frames"),
            "R3": (judged.get("R3") or {}).get("frames"),
            "first_change_ms": (judged.get("film") or {}).get("first_change_ms")}


def verdict(result: dict) -> str:
    """One line for a judged action: "R1 7 (117 ms) content | R2 0 | R3 0, 0 moved | R4 2 frames, before the reply"."""
    if result.get("R1") is None:
        return f"not judged: {result.get('error')}"
    r1, r2, r3, r4 = (result[rule] for rule in RULES)
    reply = {True: "before the reply", False: "AFTER the reply", None: "reply not read"}[r4.get("before_reply")]
    frames = r4.get("frames_to_base_ui")
    tail = f"R4 {frames} frames, {reply}" if frames is not None else f"R4 not read ({r4.get('error')})"
    line = (f"R1 {r1['frames']} ({r1['ms']:.0f} ms) {' '.join(r1['regions'])}".rstrip()
            + f" | R2 {r2['frames']} ({r2['ms']:.0f} ms) {' '.join(r2['regions'])}".rstrip()
            + f" | R3 {r3['frames']}, {r3.get('moved', 0)} moved | {tail}")
    return line + (f" | {result['error']}" if result.get("error") else "")


# ----- one finished recording, one named case


CASE_KEYS = ("regions", "marks", "end_s", "rest_ms", "after_s", "between_s", "spans", "stages", "noise", "geometry",
             "input_path", "tolerance", "refresh_ms", "still", "start_s", "cut", "film", "expect", "title", "source",
             "previous", "next_frame", "extra")


def frame_at(film: Film, seconds: float) -> bytes:
    """The pixels on screen at `seconds`: the last frame displayed at or before it."""
    i = bisect.bisect_right([t for t, _ in film.ticks], seconds + FRAME_SLACK_MS / 1000.0) - 1
    if i < 0:
        raise ValueError(f"the film holds no frame at {seconds}")
    return film.frames[film.ticks[i][1]][1]


def load_cases(film_path: str, cases_path: str | None = None) -> tuple:
    """(cases, where): the cases file of a film. `cases_path` when given; else the film's own (`PATH.cases.json` beside
    `PATH.scan`, as the lane's runner writes it); else `cases.json` in the film's folder."""
    import os
    stem = film_path
    for suffix in (".xz", ".scan", ".mp4", ".mov"):
        if stem.endswith(suffix):
            stem = stem[: -len(suffix)]
    tried = [cases_path] if cases_path else [stem + ".cases.json", os.path.join(os.path.dirname(film_path) or ".", "cases.json")]
    for path in tried:
        if os.path.exists(path):
            with open(path, encoding="utf-8") as handle:
                return json.load(handle), path
    raise FileNotFoundError(f"no cases file: {', '.join(tried)}")


def judge_case(film: Film, case: dict, folder: str = ".") -> dict:
    """`judge` (or, for a case with "still": true, `still`) with a case's own words (a JSON object):

    regions, marks, spans, stages, geometry, input_path, rest_ms, end_s, previous, next_frame   as `judge` takes them
    extra        anything the film's maker wants in the row: copied into the result, not judged
    after_s      the time of the frame that is the after picture, when the film's last frame is not
    between_s    for a burst, the rehearsed state after each key but the last: a time in this film, or [film, time] for
                 a frame of another film cut the same way (a path is taken from the cases file's folder)
    noise        [[region id, cell index]] from the control film
    tolerance    "exact" or "lossy" (default: the film's own)
    still        true: the control. `start_s`, `end_s`; the reply is `still`'s, its noise as a sorted list
    """
    import os
    unknown = sorted(set(case) - set(CASE_KEYS))
    if unknown:
        return error(f"the case holds words the judge does not know: {', '.join(unknown)}")
    tolerance = TOLERANCES[case["tolerance"]] if case.get("tolerance") else None
    regions = case.get("regions") or []
    if case.get("still"):
        out = still(film, regions, case.get("start_s"), case.get("end_s"), tolerance)
        out["noise"] = sorted([name, index] for name, index in out["noise"])
        moved = bool(out["R1"] or out["R2"] or out["R3"] or out["noise"])
        out["pass"] = False if moved else None if out.get("error") else True
        return out
    try:
        between = []
        for entry in case.get("between_s") or []:
            if isinstance(entry, (int, float)):
                between.append(frame_at(film, entry))
                continue
            other = load_film(entry[0] if os.path.isabs(entry[0]) else os.path.join(folder, entry[0]))
            if (other.head.get("rows"), other.head.get("columns")) != (film.head.get("rows"), film.head.get("columns")):
                return error(f"{entry[0]} keeps other rows and columns than the film")
            between.append(frame_at(other, entry[1]))
        after = frame_at(film, case["after_s"]) if case.get("after_s") is not None else None
    except (OSError, ValueError) as problem:
        return error(str(problem))
    out = judge(film, regions, case.get("marks") or [], between=tuple(between), spans=tuple(case.get("spans") or ()),
                stages=tuple(case.get("stages") or ()), noise=frozenset((name, index) for name, index in case.get("noise") or ()),
                geometry=case.get("geometry"), end_s=case.get("end_s"), tolerance=tolerance,
                input_path=case.get("input_path"), after=after, rest_ms=case.get("rest_ms", REST_MS),
                previous=case.get("previous"), next_frame=case.get("next_frame", NEXT_FRAME))
    if case.get("extra") is not None:
        out["extra"] = case["extra"]
    return out


def expected(result: dict, expect: dict) -> list:
    """A case's `expect` against its result: {"R1.frames": 7, "regions.content.final_ms": [100, 150], "pass": false}.
    A dotted path into the result; a value it must equal, or [low, high] it must lie in. Returns what does not hold."""
    problems = []
    for path, want in (expect or {}).items():
        found = result
        for part in path.split("."):
            found = found.get(part) if isinstance(found, dict) else None
        low_high = isinstance(want, list) and len(want) == 2 and all(isinstance(v, (int, float)) for v in want)
        if low_high and not isinstance(found, list):
            holds = isinstance(found, (int, float)) and not isinstance(found, bool) and want[0] <= found <= want[1]
        else:
            holds = found == want and type(found) is type(want) or (
                isinstance(found, (int, float)) and isinstance(want, (int, float))
                and not isinstance(found, bool) and not isinstance(want, bool) and found == want)
        if not holds:
            problems.append(f"{path}: expected {want}, found {found}")
    return problems


def main(argv: list | None = None) -> int:
    """judge FILM --case NAME: one finished recording against the four rules, by anybody.

    FILM is the recorder's PATH.scan (PATH.frames.json beside it is read when it is there), a fixture .scan.xz, or a
    movie (.mp4, .mov), which is first cut to a scan with ffmpeg as the case's "cut" says ({"from", "to", "crop"
    [x, y, w, h], "width", "step"}; movie pixels are lossy, so are the counts' tolerances). NAME is a case of the film's
    cases file (`load_cases`; `judge_case` for its words). Prints the result as JSON, the verdict line on stderr.
    Exit 0: all four bars met (with --check: the case's `expect` holds). 1: over a bar (or `expect` does not hold).
    2: not judged, or something could not be read, so it is not a pass."""
    import argparse
    import os
    import sys
    import tempfile
    parser = argparse.ArgumentParser(prog="judge", description="Aziz's four frame rules on one finished recording.")
    parser.add_argument("film")
    parser.add_argument("--case", required=True, help="the case's name in the cases file")
    parser.add_argument("--cases", help="the cases file (default: FILM's own .cases.json, else cases.json beside it)")
    parser.add_argument("--out", help="write the result here as well")
    parser.add_argument("--check", action="store_true", help="exit by the case's `expect`, not by the bars")
    args = parser.parse_args(argv)
    try:
        cases, where = load_cases(args.film, args.cases)
    except (OSError, ValueError) as problem:
        print(f"judge: {problem}", file=sys.stderr)
        return 2
    case = cases.get(args.case)
    if not isinstance(case, dict):
        print(f"judge: {where} holds no case {args.case!r}; it holds: {', '.join(sorted(cases))}", file=sys.stderr)
        return 2
    path, scratch = args.film, None
    try:
        if path.endswith((".mp4", ".mov")):
            import frame_rules_fixture
            cut = case.get("cut")
            if not cut:
                print("judge: a movie needs the case's \"cut\"", file=sys.stderr)
                return 2
            scratch = tempfile.mkdtemp(prefix="frame-rules-")
            path = os.path.join(scratch, "film.scan")
            frame_rules_fixture.cut(args.film, path, cut["from"], cut["to"], tuple(cut["crop"]), cut["width"], cut["step"],
                                    tuple(cut.get("rows") or ()), tuple(cut.get("columns") or ()),
                                    case.get("refresh_ms") or 1000.0 / 60.0, os.path.basename(args.film))
        result = judge_case(load_film(path, case.get("refresh_ms")), case, os.path.dirname(where) or ".")
    except (OSError, ValueError, KeyError, struct.error, lzma.LZMAError) as problem:
        result = error(f"{type(problem).__name__}: {problem}")
    finally:
        if scratch:
            import shutil
            shutil.rmtree(scratch, ignore_errors=True)
    result["case"] = args.case
    if case.get("expect") is not None:
        result["expect"] = expected(result, case["expect"])
    text = json.dumps(result, indent=1, sort_keys=True)
    if args.out:
        with open(args.out, "w", encoding="utf-8") as handle:
            handle.write(text + "\n")
    print(text)
    if case.get("still"):
        line = result.get("error") or f"control: R1 {result['R1']} R2 {result['R2']} R3 {result['R3']}, {len(result['noise'])} cells change by themselves"
    else:
        line = verdict(result)
    print(f"{args.case}: {line}", file=sys.stderr)
    for problem in result.get("expect") or []:
        print(f"{args.case}: {problem}", file=sys.stderr)
    if args.check:
        return 2 if case.get("expect") is None else 1 if result["expect"] else 0
    return {True: 0, False: 1}.get(result.get("pass"), 2)


if __name__ == "__main__":
    raise SystemExit(main())
