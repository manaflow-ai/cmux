#!/usr/bin/env python3
"""The horizontal tab strip's geometry motion in a tagged cmux NEXT app, frame by frame: a tab's close (Cmd-W) and
reopen (Cmd-Shift-T), a new tab (Cmd-T), and two to six of them in a row. One film and one frame trace per case,
and a check of every frame of each.

Aziz 2026-12-07: "when closing horizontal tabs the animation basically gets rid of the text and then animatedly
shrinks the width of the tab from the edge which has the icon ... just make sure it's done like chrome", and of a
burst of Cmd-T: "they see a [+] icon travelling leftwards weirdly". The films are what a person lays beside a
recording of Chrome; the check is the regression guard in an optimized build (`reload.sh --config bench`: Release
with the debug socket).

The app is launched with the bench launcher (bench_launch.BenchApp: a GUI session of this account on the console is
needed). Each case gets a workspace of its own with one pane of terminal tabs, each renamed so its title is long
enough to clip. Inside one recording of the app's own recorder (`debug.motion` record_*: ScreenCaptureKit, every
composited frame of the app's windows, no Screen Recording grant) and one frame trace (`debug.motion` trace_*: on
each tick of the window's display link every tab cell's shown x, width and opacity, what it draws of its icon and
its title, and the + button's x), the case sends its key presses (`debug.key`: real key events on the app's own
queue) one act after the other, each act's presses a fixed time apart, and holds after each act.

Cases (--cases, default all; --list names them):
  few-*, many-*, crowded-*   one close and its reopen: 4 tabs at their full width, 9 that share the strip under it
                             (Chrome's "many tabs", the case of the reference recording), 30 at the least width in a
                             strip that scrolls; `selected-last`, `selected-middle`, `background-middle` say which tab
                             closes (a background tab through the `closeTab` action aimed at it).
  close-row-N                Cmd-W N times in a row on the last of 9 tabs, then Cmd-Shift-T N times (N = 2..6).
  spare-open, many-open,     one Cmd-T and the Cmd-W that closes the new tab: in a pane of 2 tabs (room to spare), of 9
  crowded-open               (every tab gives width) and of 30 (a strip that scrolls). The new tab's widths are read
                             across its change of id (it opens as a stand-in and becomes the daemon's tab mid-way).
  open-burst-N               Cmd-T N times in a row in a pane of 2 tabs, then Cmd-W N times.
  mixed-burst                Cmd-T, Cmd-T, Cmd-W, Cmd-T, Cmd-W, Cmd-W in a pane of 4 tabs.
  overflow-burst             Cmd-T 4 times, then Cmd-W 4 times, in a strip of 30 tabs that scrolls.
`--socket PATH` instead of `--app` drives an app that already runs (a stamped copy with a session of its own): the
script launches, configures and quits nothing, and `--movies DIR --movie-name NAME` (`{case}` in NAME) put the films
where that app's keeper wants them. Each case still makes a workspace of its own and leaves it.
`--gap-ms` is the time between two presses of an act (default 120; the report was of presses 90 to 150 ms apart).
`--reduce-motion` runs the cases with Reduce Motion on (`debug.motion` reduce): then nothing may move (the strip
shows each change in one frame). `--sync-notes` also records what each strip sync decided (`debug.motion` start:
which tabs it added and removed, animated or not), for telling why something moved; it adds a per-frame sample
to the strip, so leave it off for a timing.

Out (--out DIR): for each case `<case>.mov`, `<case>.mov.frames.json` (the recorder's list of frames),
`<case>.trace.json` (the frame trace), and `result.json`: per case and per act the presses (host seconds on the
trace's clock), the ticks on which the strip's shown geometry changed (`frames`), their span (`ms`), the largest gap
between two ticks of the display link in that span (`max_tick_gap_ms`: a missed tick is a main-thread stall), the
composited frames the recorder got in it and its largest gap between two (`max_frame_gap_ms`: a dropped frame), how
far a one-press act's first shown frame is into its tween (`first_frame_progress`: 0 its start, 1 its end), how often
its tab's tween started over on the way (`restarts`), the tween fitted to a one-press act's widths, and `problems`:
every tick that breaks a frame rule:
  edge       two neighbours not edge to edge: a gap that is no tab's own width, or one tab over another
  plus       the + not at its distance from the last tab's shown right edge
  narrow     a tab that stays, narrower than both its width before the act and after it
  title      a tab with room for its title that draws none (it drew one before the act or does after it)
  icon       the same of its icon
With --check the exit is 1 when a case has a problem or fails a bound: a one-press act moves for its tween's
length, its first shown frame is the tween's first step (no further in than a frame and a half of it), its widths
fit the tween (1-(1-t)^2) within one display frame of the token's length, no tick gap and no frame gap is over 1.5
display frames, and an act of several presses ends within the tween's length of its last press. Exit 3 when it
cannot launch or record.

`--again DIR [--check]` judges a finished run again with no app: DIR holds `result.json` and, by the base name of each
case's `trace` and `movie`, `<case>.trace.json` (the reply of `debug.motion` trace_stop as it came) and, when there
is a film, `<case>.mov.frames.json`. Another tool may write the folder itself. `result.json` then needs
`{"cases": [...]}` (and `"reduce_motion": true` for a Reduce Motion run), each case with: `case` (its name), `tabs`
(the ids of its own strip's tabs before the first act: every other cell on the first tick counts as another
strip's), `trace` (the file), `events`: one per act with `name` (close, open, reopen or mixed), `keys` (the host
second of each press on CACurrentMediaTime's clock, the trace's `t0_s`), `tabs_before` and `tabs_after` (the pane's
tab ids around the act); and optionally `movie`, `closing` (the tab a one-press close closes) and `foreign`. Exit 0:
judged and clean (or no --check); 1: judged, a case has a problem or fails a bound; 3: the folder cannot be read.
"""
from __future__ import annotations

import argparse
import json
import os
import socket
import sys
import time

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "cmux-next"))

TWEEN_S = 0.2  # design-tokens.json motion.tweens tabClose / tabOpen / tabMove (Chrome's 200 ms)
HOLD_S = 0.9  # after each act, so its motion ends in the film and the trace
WINDOW = (40, 40, 1100, 760)
KEYS = {"w": ("w", ["command"]), "t": ("t", ["command"]), "T": ("t", ["command", "shift"])}
ACT_NAMES = {"w": "close", "t": "open", "T": "reopen"}


def one(tabs, closes, selected):
    """One close and its reopen: `closes` and `selected` index the tabs (from the end when negative)."""
    return {"tabs": tabs, "selected": selected, "closes": closes, "acts": ["w", "T"]}


def burst(tabs, *acts):
    return {"tabs": tabs, "selected": -1, "closes": -1, "acts": list(acts)}


# name: the tabs it starts with, the selected one, and its acts: each a string of presses (w Cmd-W, t Cmd-T,
# T Cmd-Shift-T) sent `--gap-ms` apart.
CASES = {
    "few-selected-last": one(4, -1, -1),
    "few-selected-middle": one(4, 1, 1),
    "few-background-middle": one(4, 2, 0),
    "many-selected-last": one(9, -1, -1),
    "many-selected-middle": one(9, 4, 4),
    "many-background-middle": one(9, 5, 1),
    "crowded-selected": one(30, 15, 15),
}
CASES.update({"spare-open": burst(2, "t", "w"), "many-open": burst(9, "t", "w"), "crowded-open": burst(30, "t", "w")})
CASES.update({f"close-row-{n}": burst(9, "w" * n, "T" * n) for n in range(2, 7)})
CASES.update({f"open-burst-{n}": burst(2, "t" * n, "w" * n) for n in range(2, 7)})
CASES["mixed-burst"] = burst(4, "ttwtww")
CASES["overflow-burst"] = burst(30, "tttt", "wwww")


def say(*words):
    print("TCM", *words, flush=True)


def until(check, seconds, step=0.05):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        value = check()
        if value:
            return value
        time.sleep(step)  # bench: polling a live app's socket, bounded
    return None


def uptime():
    """Host seconds on CACurrentMediaTime's clock (mach absolute time): the trace's `t0_s` and the recorder's frames."""
    return time.clock_gettime(time.CLOCK_UPTIME_RAW)


class Attached:
    """An app that already runs (`--socket`: a stamped copy, an app another tool launched): its control socket and
    nothing else. This script never launches, configures or quits it."""

    def __init__(self, path):
        self.socket = path

    def rpc(self, method, params=None, timeout=60):
        """One newline-JSON request; the result, or {"error": ...} (as bench_launch.rpc_at)."""
        try:
            conn = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            conn.settimeout(timeout)
            conn.connect(self.socket)
            conn.sendall((json.dumps({"id": 1, "method": method, "params": params or {}}) + "\n").encode())
            data = b""
            while not data.endswith(b"\n"):
                chunk = conn.recv(1 << 22)
                if not chunk:
                    break
                data += chunk
            conn.close()
            reply = json.loads(data)
        except (OSError, ValueError) as error:
            return {"error": str(error), "unreachable": True}
        return reply.get("result") if reply.get("ok") else {"error": reply.get("error")}

    def launch(self, timeout=180):
        reply = self.rpc("debug.windows", timeout=min(timeout, 30))
        if isinstance(reply, dict) and reply.get("error"):
            raise RuntimeError(f"no app answers on {self.socket}: {reply.get('error')}")

    def stop(self):
        """The app is not this script's: it stays."""


class Driver:
    def __init__(self, app):
        self.app = app

    def rpc(self, method, params=None, timeout=30):
        reply = self.app.rpc(method, params or {}, timeout=timeout)
        return reply if isinstance(reply, dict) else {"value": reply}

    def action(self, name, args=None, target=None, focus=True):
        params = {"action": name, "args": args or {}, "focus": focus, "origin": "script"}
        if target:
            params["target"] = target
        return self.rpc("action.run", params)

    def topology(self):
        return self.rpc("snapshot.get").get("topology") or {}

    def workspaces(self):
        return [w for w in self.topology().get("workspaces") or [] if w.get("id")]

    @staticmethod
    def panes(workspace):
        return [p for s in (workspace or {}).get("screens") or [] for p in s.get("panes") or [] if not p.get("dock")]

    def pane(self, workspace_id):
        workspace = next((w for w in self.workspaces() if w.get("id") == workspace_id), None)
        panes = self.panes(workspace)
        return panes[0] if panes else None

    def tabs(self, workspace_id):
        return (self.pane(workspace_id) or {}).get("tabs") or []

    def settled_tabs(self, workspace_id, count, seconds=30):
        """The pane's tabs once it has `count` and the daemon has each (none under a provisional id)."""
        def ready():
            tabs = self.tabs(workspace_id)
            return tabs if len(tabs) == count and not any(str(t.get("id", "")).startswith("pending_tab_") for t in tabs) else None
        return until(ready, seconds, 0.1)

    def new_workspace(self):
        before = {w["id"] for w in self.workspaces()}
        self.action("workspace.newAtBottom")
        made = until(lambda: next((w["id"] for w in self.workspaces() if w["id"] not in before), None), 30, 0.1)
        if made:
            self.action("goToWorkspace", {"workspace": made})
        return made

    def build(self, count):
        """A new workspace shown in the window, its one pane holding `count` renamed terminal tabs; its id and tabs."""
        workspace = self.new_workspace()
        if not workspace:
            raise RuntimeError("no new workspace appeared")
        tabs = self.settled_tabs(workspace, 1)
        if not tabs:
            raise RuntimeError(f"workspace {workspace} has no first tab: {self.tabs(workspace)}")
        for index in range(1, count):
            last = self.tabs(workspace)[-1]
            self.action("newSurface", target=f"tab:{last['id']}")
            if not self.settled_tabs(workspace, index + 1):
                raise RuntimeError(f"tab {index + 1} of {count} did not appear: {len(self.tabs(workspace))} tabs")
        tabs = self.tabs(workspace)
        for index, tab in enumerate(tabs):
            self.action("renameTab", {"name": f"Tab {index + 1} with a long title to clip"}, target=f"tab:{tab['id']}", focus=False)
        return workspace, tabs

    def selected(self, workspace_id):
        return (self.pane(workspace_id) or {}).get("selected_tab")

    def select(self, workspace_id, tab_id):
        self.action("tab.focus", target=f"tab:{tab_id}")
        return until(lambda: self.selected(workspace_id) == tab_id, 10)

    def key(self, key, modifiers):
        return self.rpc("debug.key", {"key": key, "modifiers": modifiers})


# ---- What a trace shows (no app needed: `scripts/tests/test_tab_close_motion.py` runs these on made-up traces) ----

class Cell:
    """One tab cell on one tick: `[id, x, width, opacity]`, and from an app that reports them
    `[..., iconOpacity, titleOpacity, titleX, titleEnd]`."""
    __slots__ = ("id", "x", "width", "opacity", "icon", "title", "title_x", "title_end")

    def __init__(self, row):
        self.id, self.x, self.width, self.opacity = row[0], float(row[1]), float(row[2]), float(row[3])
        more = len(row) >= 8
        self.icon = float(row[4]) if more else None
        self.title = float(row[5]) if more else None
        self.title_x = float(row[6]) if more else None
        self.title_end = float(row[7]) if more else None

    @property
    def end(self):
        return self.x + max(0.0, self.width)


def cells_of(sample, foreign=()):
    """The tick's cells by tab id, but those of `foreign`: the tabs of the window's other strips (the trace holds
    every strip of the window; a new tab's first id is one only its own strip knows)."""
    return {row[0]: Cell(row) for row in sample.get("tabs") or [] if row[0] not in foreign}


def changed(previous, now):
    """Whether a tab shows at another place, width or opacity than on the tick before, or one comes or goes at a
    width that shows (a closed tab's cell going at no width is no change)."""
    for tab, cell in now.items():
        was = previous.get(tab)
        if was is None:
            if cell.width > 0.5:
                return True
        elif abs(cell.x - was.x) > 0.02 or abs(cell.width - was.width) > 0.02 or abs(cell.opacity - was.opacity) > 0.005:
            return True
    return any(tab not in now and was.width > 0.5 for tab, was in previous.items())


def fit_tween(points, start, end):
    """The tween's begin and length from `points` (tick ms, width): on 1-(1-t)^2 the progress p of a width is reached
    at u = 1 - sqrt(1 - p) of the tween, so the ticks are a line over u. Least squares over the widths between 2% and
    90% of the way (the last tenth moves under a point per tick); None with fewer than 3 of them."""
    travel = end - start
    if not travel:
        return None
    line = []
    for t, width in points:
        progress = (width - start) / travel
        if 0.02 < progress < 0.9:
            line.append((1 - (1 - progress) ** 0.5, t))
    if len(line) < 3:
        return None
    mean_u = sum(u for u, _ in line) / len(line)
    mean_t = sum(t for _, t in line) / len(line)
    spread = sum((u - mean_u) ** 2 for u, _ in line)
    if not spread:
        return None
    length = sum((u - mean_u) * (t - mean_t) for u, t in line) / spread
    begin = mean_t - length * mean_u
    return {"begin_ms": round(begin, 2), "ms": round(length, 2), "n": len(line),
            "residual_ms": round(max(abs(t - (begin + length * u)) for u, t in line), 2)}


EDGE_PT = 0.75  # two device pixels at 2x and a rounding: neighbours and the + are placed on whole pixels
TITLE_ROOM_PT = 20.0  # a tab this much wider than its title's left edge has room for some of it (the insets after it)


def tick_problems(cells, plus, rest):
    """What one tick shows against the frame rules. `cells`: the strip's cells on it; `plus`: the +'s x or None;
    `rest`: per tab what it shows at rest around the act (`widths`: its settled widths before and after, `titled`
    and `iconed`: whether it draws them there), and `plus_gap`: the +'s distance from the last tab at rest."""
    problems = []
    # A cell at no width shows nothing: its neighbours are each other's.
    shown = sorted((c for c in cells.values() if c.opacity > 0.01 and c.width > 0.01), key=lambda c: (c.x, c.end))
    for left, right in zip(shown, shown[1:]):
        gap = right.x - left.end
        if abs(gap) > EDGE_PT:
            problems.append(("edge", f"{right.id} starts {gap:+.1f} pt from the end of {left.id}"))
    if plus is not None and shown and rest.get("plus_gap") is not None:
        gap = plus - max(c.end for c in shown)
        if abs(gap - rest["plus_gap"]) > EDGE_PT:
            problems.append(("plus", f"the + is {gap:.1f} pt after the last tab, {rest['plus_gap']:.1f} at rest"))
    for cell in shown:
        facts = rest.get("tabs", {}).get(cell.id) or {}
        widths = facts.get("widths") or []
        if len(widths) == 2 and cell.width < min(widths) - EDGE_PT:
            problems.append(("narrow", f"{cell.id} is {cell.width:.1f} pt wide, {widths[0]:.1f} before and {widths[1]:.1f} after"))
        if cell.title is None:
            continue
        if facts.get("iconed") and cell.icon < 0.99 and cell.width > cell.title_x:
            problems.append(("icon", f"{cell.id}, {cell.width:.1f} pt wide, draws no icon (opacity {cell.icon:.2f})"))
        if facts.get("titled") and cell.width - cell.title_x > TITLE_ROOM_PT and (cell.title < 0.99 or cell.title_end - cell.title_x < 1):
            problems.append(("title", f"{cell.id}, {cell.width:.1f} pt wide, draws no title (opacity {cell.title:.2f}, "
                                      f"{cell.title_end - cell.title_x:.1f} pt of it)"))
    return problems


def rest_facts(before, after, plus_before, plus_after):
    """`tick_problems`' `rest` from the settled tick before an act and the one after it (each: cells by id)."""
    tabs = {}
    for tab in set(before) | set(after):
        sides = [side[tab] for side in (before, after) if tab in side]
        # Drawn at each rest it has: a tab that shows no title after the act (a narrow selected tab's x) may lose it on the way.
        facts = {"titled": all(c.title is not None and c.title > 0.99 and c.title_end - c.title_x >= 1 for c in sides),
                 "iconed": all(c.icon is not None and c.icon > 0.99 for c in sides)}
        if len(sides) == 2:
            facts["widths"] = [sides[0].width, sides[1].width]
        tabs[tab] = facts
    gaps = []
    for cells, plus in ((before, plus_before), (after, plus_after)):
        shown = [c for c in cells.values() if c.opacity > 0.01 and c.width > 0.01]
        if plus is not None and shown:
            gaps.append(plus - max(c.end for c in shown))
    # The + keeps one distance from the last tab; a strip that fills its row holds the + at the row's end both times.
    return {"tabs": tabs, "plus_gap": gaps[0] if gaps and max(gaps) - min(gaps) <= EDGE_PT else None}


def plus_of(sample):
    values = sample.get("plus") or []
    return float(values[0]) if len(values) == 1 else None


def width_of(cells, watched):
    """The width the watched tab shows in `cells`: its cell's, under whichever of its ids is there (the widest when
    an app shows two cells for it); 0 with none (the closed tab went, the opening one is not there yet)."""
    return max((cells[tab].width for tab in watched if tab in cells), default=0.0)


def restarts_of(points, refresh_ms):
    """How often the tab's tween started over on the way; `points`: (tick ms, width). On 1-(1-t)^2 each step between
    two ticks is smaller than the one before by the same amount; a tween that starts over from where the tab is drops
    the step at once (to the same target it is slower from there: less way left on a fresh curve) or raises it (a
    farther target), and the steps stay there. Steps are per display frame, so a missed tick is one long step of the
    usual speed; a tick that ran late reads one step long and the next short, then back: neither is counted."""
    steps = [abs(w1 - w0) * refresh_ms / (t1 - t0) for (t0, w0), (t1, w1) in zip(points, points[1:]) if t1 > t0]
    drops = sorted(a - b for a, b in zip(steps, steps[1:]))
    usual = max(0.0, drops[len(drops) // 2]) if drops else 0.0
    count, last = 0, -9
    for index in range(2, len(steps) - 1):
        before, here, after = steps[index - 1], steps[index], steps[index + 1]
        slower = before - here > max(3 * usual, 1.5) and here > 0.5 and after <= here + 0.5
        faster = here > max(before, steps[index - 2]) * 1.25 + 1.0 and after > before
        if slower or faster:
            count += index - last > 1  # a restart between two ticks changes two steps: one restart
            last = index
    return count


def judge(act, samples, frames, first_tick_s, refresh_ms, foreign=(), watched=None):
    """One act's numbers and problems. `samples`: the trace's ticks (`t` ms from the first, at host second
    `first_tick_s`); `frames`: the recorder's list (host seconds); `act`: its `keys` (host seconds) and `name`;
    `foreign`: the tabs of other strips; `watched`: the tab a one-press act closes or opens (its widths are fitted),
    one id or several (an opening tab's cells that are new in the act are added: its first id is a stand-in's)."""
    keys_ms = [(k - first_tick_s) * 1000 for k in act["keys"]]
    start_ms, end_ms = keys_ms[0], keys_ms[-1] + HOLD_S * 1000
    out = {"act": act["name"], "presses": len(keys_ms), "key_ms": [round(k, 1) for k in keys_ms], "frames": 0, "ms": 0.0, "problems": []}
    inside = [s for s in samples if start_ms - refresh_ms <= s["t"] <= end_ms]
    before = next((s for s in reversed(samples) if s["t"] < start_ms - refresh_ms), samples[0])
    after = inside[-1] if inside else samples[-1]
    rest = rest_facts(cells_of(before, foreign), cells_of(after, foreign), plus_of(before), plus_of(after))
    if act["name"] == "mixed":
        # Tabs come and go inside the act: a tab that stays may rightly be narrower on the way than at both ends.
        for facts in rest["tabs"].values():
            facts.pop("widths", None)
    moved, previous = [], cells_of(before, foreign)
    for sample in inside:
        now = cells_of(sample, foreign)
        if changed(previous, now):
            moved.append(sample["t"])
        previous = now
        for kind, text in tick_problems(now, plus_of(sample), rest):
            out["problems"].append({"t_ms": round(sample["t"] - start_ms, 1), "kind": kind, "what": text})
    out["problem_ticks"] = len({p["t_ms"] for p in out["problems"]})
    out["problem_kinds"] = sorted({p["kind"] for p in out["problems"]})
    if not moved:
        return out
    first, last = moved[0], moved[-1]
    ticks = [s["t"] for s in samples if first - refresh_ms * 1.5 <= s["t"] <= last]
    # `frames`: the ticks that show the motion, its first to its last. `ms`: from the first to the one that shows its end.
    out.update({"key_to_first_frame_ms": round(first - start_ms, 1), "frames": sum(1 for t in ticks if t >= first), "changed_ticks": len(moved),
                "ms": round(last - first, 1), "last_key_to_end_ms": round(last - keys_ms[-1], 1),
                "max_tick_gap_ms": round(max((b - a for a, b in zip(ticks, ticks[1:])), default=0.0), 2)})
    shown = sorted(f[0] for f in frames if f[1] == "complete")
    composited = [t for t in shown if first_tick_s + (first - refresh_ms) / 1000 <= t <= first_tick_s + (last + refresh_ms) / 1000]
    if shown:
        out["composited_frames"] = len(composited)
        out["max_frame_gap_ms"] = round(max(((b - a) * 1000 for a, b in zip(composited, composited[1:])), default=0.0), 2)
    if watched is not None and len(keys_ms) == 1:
        watched = [watched] if isinstance(watched, str) else list(watched)
        if act["name"] in ("open", "reopen"):
            there = set(cells_of(before, foreign))
            watched += sorted({tab for sample in inside for tab in cells_of(sample, foreign) if tab not in there} - set(watched))
        start, end = width_of(cells_of(before, foreign), watched), width_of(cells_of(after, foreign), watched)
        points = [(sample["t"], width_of(cells_of(sample, foreign), watched)) for sample in samples
                  if first - refresh_ms * 1.5 <= sample["t"] <= last + refresh_ms]
        out["tab"] = watched[0] if len(watched) == 1 else watched
        out["restarts"] = restarts_of([point for point in points if point[0] >= first - refresh_ms], refresh_ms)
        out["widths"] = [[round(t - first, 1), round(width, 2)] for t, width in points]
        out["width_from"], out["width_to"] = round(start, 2), round(end, 2)
        at_first = next((width for t, width in points if t >= first), start)
        if end != start:
            # How far the first frame that shows the act is into its tween: 0 is its start, 1 its end.
            out["first_frame_progress"] = round((at_first - start) / (end - start), 3)
        fit = fit_tween(points, start, end)
        if fit:
            out["tween"] = dict(fit, begin_ms=round(fit["begin_ms"] - first, 2))
    return out


def bounds(act, refresh_ms, reduce):
    """Why `act` fails its bounds, or an empty list."""
    why = [f"{len(act['problems'])} frame-rule problems on {act['problem_ticks']} ticks ({', '.join(act['problem_kinds'])}): "
           f"first at {act['problems'][0]['t_ms']} ms, {act['problems'][0]['what']}"] if act["problems"] else []
    if reduce:
        if act.get("changed_ticks", 0) > act["presses"]:
            why.append(f"Reduce Motion: the strip changed on {act['changed_ticks']} ticks for {act['presses']} presses")
        return why
    if not act["frames"]:
        return why + ["nothing moved"]
    tween_ms = TWEEN_S * 1000
    # The ticks that show a one-press act span its tween less its first tick (the change shows a tick after it began)
    # and its last (under half a point of travel shows no change); the fitted tween below is the exact length.
    if act["presses"] == 1 and not tween_ms - refresh_ms * 2.5 <= act["ms"] <= tween_ms + refresh_ms * 1.5:
        why.append(f"moved for {act['ms']} ms, not the tween's {tween_ms:.0f} ms (frame {refresh_ms:.2f} ms)")
    # The first frame that shows a one-press act is the tween's first step: a tick reads it up to a frame after it
    # began, and half a frame for a tick that ran late.
    step = 1 - (1 - min(1.0, refresh_ms * 1.5 / tween_ms)) ** 2
    if act["presses"] == 1 and act.get("first_frame_progress", 0) > step + 0.005:
        why.append(f"its first shown frame is {act['first_frame_progress']:.2f} into the tween, over its first step ({step:.2f})")
    if act["presses"] > 1 and act["last_key_to_end_ms"] > tween_ms + refresh_ms * 3:
        why.append(f"ended {act['last_key_to_end_ms']} ms after its last press, over the tween's {tween_ms:.0f} ms and three frames")
    if act.get("max_tick_gap_ms", 0) > refresh_ms * 1.5:
        why.append(f"a display-link tick was missed (gap {act['max_tick_gap_ms']} ms, frame {refresh_ms:.2f} ms)")
    if act.get("max_frame_gap_ms", 0) > refresh_ms * 1.5:
        why.append(f"a composited frame was dropped (gap {act['max_frame_gap_ms']} ms, frame {refresh_ms:.2f} ms)")
    tween = act.get("tween")
    if tween and abs(tween["ms"] - tween_ms) > refresh_ms:
        why.append(f"the widths fit a tween of {tween['ms']} ms, not {tween_ms:.0f} ms within one frame")
    if tween and tween["residual_ms"] > refresh_ms:
        why.append(f"the widths leave 1-(1-t)^2 by {tween['residual_ms']} ms")
    return why


def analyse(case, reduce):
    """Adds each act's numbers to `case` from its trace and frame list; returns the reasons its bounds fail."""
    with open(case["trace"]) as handle:
        trace = json.load(handle)
    samples = trace.get("samples") or []
    refresh_ms = trace.get("refresh_ms") or 1000 / 60
    first_tick_s = trace.get("t0_s") or 0
    frames = []
    if case.get("movie") and os.path.exists(case["movie"] + ".frames.json"):
        with open(case["movie"] + ".frames.json") as handle:
            listed = json.load(handle)
        frames = listed.get("frames") if isinstance(listed, dict) else listed
    case["refresh_ms"] = round(refresh_ms, 3)
    case["ticks"] = len(samples)
    case["acts"] = []
    if not samples:
        return [f"{case['case']}: the trace has no samples"]
    # Other strips of the window are in the trace too (another workspace's tabs, the screens' strip): every cell the
    # first tick shows that is no tab of this pane is one of theirs. Not an allow-list: a new tab's first id is one
    # only its own strip knows.
    own = set(case.get("tabs") or [])
    foreign = set(case.get("foreign") or []) | {row[0] for row in samples[0].get("tabs") or [] if row[0] not in own}
    failures = []
    for event in case["events"]:
        watched = None
        if len(event["keys"]) == 1:
            was, now = event.get("tabs_before") or [], event.get("tabs_after") or []
            came, went = [t for t in now if t not in was], [t for t in was if t not in now]
            # A close: the tab that went (Cmd-W closes the selected one), else the one the case names.
            watched = came or (went[:1] or [t for t in [case.get("closing")] if t] if event["name"] == "close" else []) or None
        act = judge(event, samples, frames or [], first_tick_s, refresh_ms, foreign, watched)
        act["fails"] = bounds(act, refresh_ms, reduce)
        failures += [f"{case['case']} {event['name']}: {reason}" for reason in act["fails"]]
        # The report keeps the first problems of each kind; `problem_ticks` counts them all.
        kept, seen = [], {}
        for problem in act["problems"]:
            seen[problem["kind"]] = seen.get(problem["kind"], 0) + 1
            if seen[problem["kind"]] <= 6:
                kept.append(problem)
        act["problem_counts"], act["problems"] = seen, kept
        case["acts"].append(act)
    return failures


# ---- Driving the app ----

def run_case(driver, name, out, gap_s, notes, movie=None):
    plan = CASES[name]
    workspace, tabs = driver.build(plan["tabs"])
    ids = [t["id"] for t in tabs]
    foreign = sorted({t["id"] for w in driver.workspaces() if w.get("id") != workspace for p in driver.panes(w) for t in p.get("tabs") or [] if t.get("id")})
    closing, chosen = ids[plan["closes"]], ids[plan["selected"]]
    if not driver.select(workspace, chosen):
        raise RuntimeError(f"tab {chosen} never became selected")
    time.sleep(1.5)  # bench: the new tabs' own motion and the titles settle before the film
    movie = movie or os.path.join(out, f"{name}.mov")
    started = driver.rpc("debug.motion", {"action": "record_start", "path": movie, "seconds": 30, "filter": "display"})
    if "error" in started or not until(lambda: driver.rpc("debug.motion", {"action": "record_read"}).get("capturing"), 10):
        raise RuntimeError(f"record_start: {started}")
    notes_from = None
    if notes:
        notes_from = uptime()
        driver.rpc("debug.motion", {"action": "start"})
    traced = driver.rpc("debug.motion", {"action": "trace_start", "targets": ["tabs"]})
    if "error" in traced:
        raise RuntimeError(f"trace_start: {traced}")
    time.sleep(0.5)  # bench: frames before the first act
    events = []
    for presses in plan["acts"]:
        event = {"name": ACT_NAMES[presses[0]] if len(set(presses)) == 1 else "mixed", "presses": presses, "keys": [], "replies": [],
                 "tabs_before": [t.get("id") for t in driver.tabs(workspace)]}
        first = time.monotonic()
        for index, press in enumerate(presses):
            wait = first + index * gap_s - time.monotonic()
            if wait > 0:
                time.sleep(wait)  # bench: the presses of an act come a fixed time apart
            sent = uptime()
            if press == "w" and len(presses) == 1 and closing != chosen:
                reply = driver.action("closeTab", target=f"tab:{closing}", focus=False)
            else:
                reply = driver.key(*KEYS[press])
            event["keys"].append(sent)
            event["replies"].append({"ms": round((uptime() - sent) * 1000, 1),
                                     **{k: reply.get(k) for k in ("handled_by", "action", "error") if reply.get(k)}})
        time.sleep(HOLD_S)  # bench: the act's motion ends in the film and the trace
        event["tabs_after"] = [t.get("id") for t in driver.tabs(workspace)]
        event["selected_after"] = driver.selected(workspace)
        events.append(event)
    trace_path = os.path.join(out, f"{name}.trace.json")
    trace = driver.rpc("debug.motion", {"action": "trace_stop"})
    sync_notes = None
    if notes:
        report = driver.rpc("debug.motion", {"action": "stop"})
        sync_notes = {"started_host_s": notes_from, "notes": report.get("notes"), "commit_work": (report.get("work") or {}).get("ca.commit")}
    driver.rpc("debug.motion", {"action": "record_stop"})
    record = until(lambda: (lambda s: s if s.get("written") or s.get("error") else None)(driver.rpc("debug.motion", {"action": "record_read"})), 30, 0.2) or {}
    with open(trace_path, "w") as handle:
        json.dump(trace, handle)
    case = {"case": name, "workspace": workspace, "tabs": ids, "foreign": foreign, "closing": closing, "selected_before": chosen, "gap_ms": round(gap_s * 1000),
            "events": events, "record": {k: record.get(k) for k in ("frames", "complete", "idle", "written", "error", "write_error", "movie_status") if k in record},
            "movie": movie if os.path.exists(movie) else None, "trace": trace_path}
    if sync_notes:
        case["sync_notes"] = sync_notes
    return case


def again(folder, check):
    """Judges the run in `folder` again (its traces and frame lists, wherever the folder now is). 3 when the folder
    cannot be read (no result.json, a case without its trace, a field missing)."""
    try:
        with open(os.path.join(folder, "result.json")) as handle:
            result = json.load(handle)
        result["failures"] = []
        for case in result["cases"]:
            if "events" not in case:
                result["failures"].append(f"{case['case']}: {case.get('error')}")
                continue
            for key in ("trace", "movie"):
                if case.get(key):
                    case[key] = os.path.join(folder, os.path.basename(case[key]))
            result["failures"] += analyse(case, result.get("reduce_motion", False))
    except (OSError, ValueError, KeyError, TypeError, IndexError) as error:
        say("CANNOT read", folder, f"{type(error).__name__}: {error}")
        return 3
    with open(os.path.join(folder, "result.json"), "w") as handle:
        json.dump(result, handle, indent=1)
    say("AGAIN", len(result["cases"]), "cases;", len(result["failures"]), "failures")
    for failure in result["failures"]:
        say("FAIL", failure)
    return 1 if check and result["failures"] else 0


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--app")
    parser.add_argument("--socket", help="drive an app that already runs on this control socket; it is not launched, configured or quit")
    parser.add_argument("--movies", default="", help="the folder the films are written to (default: --out)")
    parser.add_argument("--movie-name", default="{case}", help="a film's base name, {case} its case (default: {case})")
    parser.add_argument("--out")
    parser.add_argument("--cases", default="all", help="comma-separated case names, or all (--list names them)")
    parser.add_argument("--list", action="store_true", help="print the case names and exit")
    parser.add_argument("--gap-ms", type=float, default=120, help="the time between two presses of an act")
    parser.add_argument("--appearance", default="", help="dark or light (default: the app's own)")
    parser.add_argument("--reduce-motion", action="store_true")
    parser.add_argument("--sync-notes", action="store_true", help="also record what each strip sync decided")
    parser.add_argument("--check", action="store_true", help="exit 1 when a case has a problem or fails a bound")
    parser.add_argument("--ref", default="")
    parser.add_argument("--again", metavar="DIR", help="judge a finished run again from its result.json and traces (no app)")
    args = parser.parse_args(argv)
    if args.list:
        print("\n".join(CASES))
        return 0
    if args.again:
        return again(args.again, args.check)
    if not args.out or bool(args.app) == bool(args.socket):
        parser.error("--out and one of --app, --socket are required")
    names = list(CASES) if args.cases == "all" else [n for n in args.cases.split(",") if n]
    unknown = [n for n in names if n not in CASES]
    if unknown:
        parser.error(f"unknown cases: {unknown}")
    os.makedirs(args.out, exist_ok=True)
    result: dict = {"ref": args.ref, "app": args.app or args.socket, "appearance": args.appearance or "default", "reduce_motion": args.reduce_motion,
                    "tween_s": TWEEN_S, "gap_ms": args.gap_ms, "cases": [], "failures": []}
    if args.socket:
        app, cannot_launch = Attached(args.socket), RuntimeError
    else:
        from bench_launch import BenchApp, LaunchError  # the launcher, only when this script launches the app

        app, cannot_launch = BenchApp(args.app, out=args.out, window=WINDOW, screen="0", config={"appearance": {"backgroundOpacity": 1}}), LaunchError
    driver = Driver(app)

    def write():
        with open(os.path.join(args.out, "result.json"), "w") as handle:
            json.dump(result, handle, indent=1)

    try:
        try:
            app.launch(timeout=180)
        except cannot_launch as error:
            result["error"] = f"launch: {error}"
            say("CANNOT launch", error)
            write()
            return 3
        if args.appearance:
            result["appearance_reply"] = driver.rpc("debug.appearance", {"appearance": args.appearance})
        if args.reduce_motion:
            driver.rpc("debug.motion", {"action": "reduce", "value": True})
        result["motion"] = {k: v for k, v in driver.rpc("debug.motion", {"action": "read"}).items()
                            if k in ("speed", "reduce_motion", "enabled_kinds", "animations_enabled", "disabled_categories")}
        for name in names:
            try:
                movie = os.path.join(args.movies or args.out, args.movie_name.replace("{case}", name) + ".mov")
                case = run_case(driver, name, args.out, args.gap_ms / 1000, args.sync_notes, movie)
            except RuntimeError as error:
                result["cases"].append({"case": name, "error": str(error)})
                result["failures"].append(f"{name}: {error}")
                say("CANNOT", name, error)
                continue
            result["failures"] += analyse(case, args.reduce_motion)
            result["cases"].append(case)
            say(name, json.dumps([{k: a.get(k) for k in ("act", "presses", "key_to_first_frame_ms", "first_frame_progress", "restarts", "frames", "ms",
                                                         "max_tick_gap_ms", "composited_frames", "max_frame_gap_ms", "tween", "problem_counts", "fails")}
                                  for a in case["acts"]]))
            write()
        write()
        say("DONE", len(result["cases"]), "cases;", len(result["failures"]), "failures")
        for failure in result["failures"]:
            say("FAIL", failure)
        if not any(c.get("movie") for c in result["cases"]):
            return 3
        return 1 if args.check and result["failures"] else 0
    finally:
        app.stop()


if __name__ == "__main__":
    sys.exit(main())
