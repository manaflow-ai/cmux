#!/usr/bin/env python3
"""The large-session check's `create_burst` lane: a burst of create keys, press by press, through the real key path.

Aziz, 2026-12-07 (his own session, about 1,400 workspaces, agents working): "Terminal tab creation persists a few secs
after I remove my fingers from spamming ctrl+`". The recording showed about 22 terminal tabs arriving over 4.1 s, one
every 125 to 250 ms, and still arriving after the keys had stopped. The rows of the `stages` lane run one action at a
time through the registry, so they never saw it: a press made while an earlier create still waits for the daemon takes
another path (the window's creation key hold). This lane plays the burst itself.

Each row is one key sequence in the bench workspace's focused pane, with the session quiet and again while the mock
chats stream:

  presses at 8, 10 and 12 a second   20 separate presses (key down, key up) of the command's shortcut
  held_fastest                       one key-down and its auto-repeats for 2 s, at the fastest settings System
                                     Settings offers (the first repeat after 225 ms, then one every 30 ms)
  held_default                       the same at the system's default settings (375 ms, then one every 90 ms)

for New Terminal Tab (Ctrl-`) first and then the other create commands (COMMANDS).

The keys go through `debug.key {"sequence"}`: real CGEvents posted to the app's own event queue at their gaps, each
stamped with its intended press time, so they take `nextEvent`, `CmuxApplication.sendEvent`, the key router and the
creation hold as a person's keys do, and a key that waits behind a busy main thread carries that wait. The app is
never activated: the events are addressed to the shell window.

What is read, per press, from the app's own signposts (`log stream`, the clock of the key events):

  queue_wait_ms     the key event's age when `sendEvent` first got it (`key.frame`'s `age_ms`): its wait in the event
                    queue behind the main thread
  held_ms           from that first dispatch to the dispatch that ran its action: the time a key hold kept it (0 when
                    the action ran in the key's own dispatch)
  turn_ms           the main-thread turn that ran its action, from its dispatch to the end of that turn's Core
                    Animation commit (`key.frame` of the dispatch that ran it): the press's own turn
  handler_ms        the action's synchronous handler inside that turn (`action.perform`)
  key_to_commit_ms  from the key's press time to the end of the commit of the turn that ran its action: the new tab
                    (pane, workspace) is in the window's layer tree then, and on the glass at the next refresh
  frames            that time in display refreshes, rounded up

and per row: how many key-downs ran their action and how many things they made, the order the actions ran in,
`last_key_to_last_ms` (from the LAST key-down to the commit of the last thing made), `key_up_to_last_ms` (from the
key's release to that commit: what a person sees after the fingers leave), `runs_after_key_up` (the actions that
started later than 2 refreshes after the release), the spread of each column, and `turn_per_made_ms`, the
least-squares slope of `turn_ms` over the press index (the cost of the tabs already in the pane).

The bars (Aziz, 2026-12-07: "tab creations in successive fashion should be instant and that happens by making sure
you dont block further tab creations due to extraneous work on the previous one"; no repeat of a held create key is
dropped): every key-down, a separate press or a repeat of a held key, runs its action once, in the order of the
keys, and makes exactly one; each is committed within 2 refreshes of its own key-down; a press's own turn takes at
most one refresh and does not grow with what the burst made; the last one is committed within 2 refreshes of the
last key-down and of the key's release, and no action starts after that.

`slow_daemon` rows (quiet only) hold each create's daemon reply with the app's own test seam (`debug.creation.hold`)
and let one reply go every 660 ms or 2 s, in the order of the creates, from the end of the keys on: a daemon that
takes that long for each create. The bars are the same: what the keys make must not wait for a reply. After 25 s
the rest of the replies go at once (the seam frees a held reply by itself after 30 s).

Two counters tell the two changes apart on any two builds. `kept_by_hold`, each row: the presses a key hold kept, which
ran on a later dispatch than their first (a maker key that runs in its own turn is never one). `while_replies_held`,
the slow rows, read half a reply delay after the keys, before the first reply goes: `daemon_made`, the tabs the daemon
made by then, and `stand_ins`, the app's own still waiting (requests that wait for the reply before them make one).

The lane is opt-in (`DEFAULT = False`): `--only-lanes create_burst`. Standalone, on an app this script launches with
the repository's bench launcher (an empty session):

  large_session_lane_create_burst.py --app "cmux DEV <tag>.app" --out DIR [--commands terminal_tab,...] [--rates 10]
      [--held fastest,default] [--slow-daemon-ms 660,2000] [--film]
  large_session_lane_create_burst.py --self-test
"""

from __future__ import annotations

import argparse
import importlib.util
import json
import math
import os
import subprocess
import sys
import threading
import time
import uuid

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

# Opt-in: the bench runs this lane only when it is named (`--only-lanes create_burst` or `--lanes ...,create_burst`).
DEFAULT = False

SUBSYSTEM = "com.cmuxterm.app.next"
# The signposts read: a press's own records (`action`, `key`), and the app's named main-thread work beside them
# (`create`: a tab's, pane's or surface's making; `stall`: the spans the stall bench names), which is what a later key
# of the burst can wait behind.
CATEGORIES = ("action", "key", "create", "stall")
KEY = {"ctrl": 59, "cmd": 55, "shift": 56, "option": 58, "`": 50, "t": 17, "d": 2, "n": 45, "l": 37}
# The create commands: the action a press runs, its default shortcut, and what one press makes.
COMMANDS = {
    "terminal_tab": {"action": "newSurface", "mods": ("ctrl",), "key": "`", "unit": "tabs"},
    "new_tab": {"action": "newTab.default", "mods": ("cmd",), "key": "t", "unit": "tabs"},
    "browser_tab": {"action": "openBrowser", "mods": ("cmd", "shift"), "key": "l", "unit": "tabs"},
    "split_right": {"action": "splitRight", "mods": ("cmd",), "key": "d", "unit": "panes"},
    "split_down": {"action": "splitDown", "mods": ("cmd", "shift"), "key": "d", "unit": "panes"},
    "new_workspace": {"action": "newWorkspace", "mods": ("cmd",), "key": "n", "unit": "workspaces"},
}
PRESSES = 20
RATES = (8, 10, 12)
# A held key: at the fastest settings System Settings offers, the first repeat after 225 ms (InitialKeyRepeat 15), then
# one every 30 ms (KeyRepeat 2, 33 a second); at the system's defaults, 375 ms (25) and one every 90 ms (6).
HELD_SPEEDS = {"fastest": {"delay_ms": 225.0, "interval_ms": 30.0, "seconds": 2.0},
               "default": {"delay_ms": 375.0, "interval_ms": 90.0, "seconds": 2.0}}
HELD = HELD_SPEEDS["fastest"]
# The rows with a slow daemon: 10 presses at 10 a second, and a key held for 1 s at the fastest settings.
SLOW_PRESSES = 10
SLOW_HELD = dict(HELD, seconds=1.0)
SLOW_RELEASE_S = 25.0
# Splits and workspaces are bounded by the window: fewer presses, so the row measures presses, not a refused layout.
PRESSES_OF = {"split_right": 6, "split_down": 6, "new_workspace": 10}
TARGET_TURN_MS = 1000.0 / 60
# Each one is shown within this many refreshes of its own key-down, and the last one within as many of the key's release.
TARGET_FRAMES = 2


# ---------------------------------------------------------------- pure parts

def sequence(mods, key, presses: int, gap_ms: float | None = None, held: dict | None = None):
    """The `debug.key` steps of `presses` key-downs of `key` with `mods` held throughout, each key-down's offset (ms
    from the sequence's start) and the offset of the key's last release. `gap_ms`: separate presses that far apart
    (down, up 8 ms later). `held`: one press and its auto-repeats ({"delay_ms", "interval_ms"}), as macOS repeats a
    held key."""
    steps, offsets, at = [], [], 0.0

    def step(code, down, after, **extra):
        nonlocal at
        at += after
        steps.append({"key_code": code, "down": down, "after_ms": after, **extra})

    for index, mod in enumerate(mods):
        step(KEY[mod], True, 0 if index == 0 else 2)
    code = KEY[key]
    if held:
        step(code, True, 10)
        offsets.append(at)
        for index in range(1, presses):
            step(code, True, held["delay_ms"] if index == 1 else held["interval_ms"], repeat=True)
            offsets.append(at)
        step(code, False, 8)
    else:
        gap = float(gap_ms or 100)
        for index in range(presses):
            step(code, True, 10 if index == 0 else max(gap - 8, 1))
            offsets.append(at)
            step(code, False, min(8, gap / 2))
    up = at
    for mod in reversed(mods):
        step(KEY[mod], False, 2)
    return steps, offsets, up


def held_presses(held: dict) -> int:
    """How many key-downs a key held for `held["seconds"]` sends: the press and its repeats."""
    after_first = held["seconds"] * 1000 - held["delay_ms"]
    return 1 + (1 + int(after_first // held["interval_ms"]) if after_first >= 0 else 0)


def pct(values, q):
    values = sorted(v for v in values if isinstance(v, (int, float)))
    return round(values[min(len(values) - 1, int(round(q * (len(values) - 1))))], 2) if values else None


def spread(values) -> dict | None:
    values = [v for v in values if isinstance(v, (int, float))]
    return {"p50": pct(values, .5), "p95": pct(values, .95), "max": pct(values, 1), "n": len(values)} if values else None


def slope(values) -> float | None:
    """The least-squares slope of `values` over their index (per step), None with fewer than three numbers."""
    points = [(i, v) for i, v in enumerate(values) if isinstance(v, (int, float))]
    if len(points) < 3:
        return None
    n = len(points)
    mx, my = sum(p[0] for p in points) / n, sum(p[1] for p in points) / n
    den = sum((p[0] - mx) ** 2 for p in points)
    return round(sum((p[0] - mx) * (p[1] - my) for p in points) / den, 3) if den else None


def nearest(times, at, bound):
    """The index of the press nearest `at` (s) within `bound`, or None."""
    if not isinstance(at, (int, float)) or not times:
        return None
    index = min(range(len(times)), key=lambda i: abs(times[i] - at))
    return index if abs(times[index] - at) <= bound else None


def per_press(times, intervals, action: str, refresh_ms: float = TARGET_TURN_MS) -> dict:
    """Each press's row from the signpost intervals of its burst (pure).

    `times`: the press times (s, the key events' timestamps); `intervals`: perf-signposts' parsed intervals
    ({name, ms, at_s, fields}). A record is matched to the press whose time is nearest its key event's time (its begin
    minus the age it carries), within half the smallest gap between presses, so it is never given to a neighbour."""
    gaps = [b - a for a, b in zip(times, times[1:])]
    bound = min(gaps) / 2 if gaps else float("inf")
    dispatches = [[] for _ in times]
    performs = [[] for _ in times]
    commits = [[] for _ in times]
    stray = 0
    for interval in intervals:
        name, fields = interval.get("name"), interval.get("fields") or {}
        if name == "key.frame":
            age = float(fields.get("age_ms", "-1"))
            if age < 0:
                continue
            index = nearest(times, interval["at_s"] - age / 1000, bound)
            if index is not None:
                dispatches[index].append(interval)
        elif name in ("action.perform", "action.commit") and fields.get("id") == action and fields.get("origin") == "user":
            age = float(fields.get("input_age_ms", "-1"))
            index = nearest(times, interval["at_s"] - age / 1000, bound) if age >= 0 else None
            if index is None:
                stray += 1
            else:
                (performs if name == "action.perform" else commits)[index].append(interval)
    rows, order = [], []
    for index, press in enumerate(times):
        row: dict = {"i": index, "press_ms": round((press - times[0]) * 1000, 2), "dispatches": len(dispatches[index]),
                     "runs": len(performs[index])}
        seen = sorted(dispatches[index], key=lambda i: i["at_s"])
        if seen:
            row["queue_wait_ms"] = round(float(seen[0]["fields"]["age_ms"]), 2)
        if performs[index]:
            perform = min(performs[index], key=lambda i: i["at_s"])
            order.append((perform["at_s"], index))
            row["handler_ms"] = round(perform["ms"], 2)
            row["key_to_action_ms"] = round((perform["at_s"] - press) * 1000, 2)
            row["run_s"] = perform["at_s"]
            # The dispatch that ran the action: the last one that began at or before it.
            ran = [d for d in seen if d["at_s"] <= perform["at_s"] + 1e-6]
            if ran:
                row["turn_ms"] = round(ran[-1]["ms"], 2)
                row["held_ms"] = round(max(0.0, (ran[-1]["at_s"] - seen[0]["at_s"]) * 1000), 2)
                row["missed_commit"] = bool(ran[-1].get("missed"))
            if commits[index]:
                commit = min(commits[index], key=lambda i: i["at_s"])
                end = commit["at_s"] + commit["ms"] / 1000
                row["key_to_commit_ms"] = round((end - press) * 1000, 2)
                row["frames"] = int(math.ceil(row["key_to_commit_ms"] / refresh_ms))
                row["commit_end_s"] = end
        rows.append(row)
    ran_order = [index for _, index in sorted(order)]
    return {"rows": rows, "stray_runs": stray, "ran": len(order), "ran_in_key_order": ran_order == sorted(ran_order),
            "double_runs": sum(max(0, r["runs"] - 1) for r in rows)}


def summarize(times, pressed: dict, made: int | None, held: bool, refresh_ms: float = TARGET_TURN_MS, key_up_s: float | None = None) -> dict:
    """One row's summary from its presses (pure). `made`: how many things (tabs, panes, workspaces) the burst left.
    `key_up_s`: when the key was released for the last time (the key events' clock)."""
    rows = pressed["rows"]
    column = lambda name: [r.get(name) for r in rows if r.get("runs")]  # noqa: E731
    ends = [r["commit_end_s"] for r in rows if "commit_end_s" in r]
    last = round((max(ends) - times[-1]) * 1000, 2) if ends else None
    bar_ms = TARGET_FRAMES * refresh_ms
    after_up = round((max(ends) - key_up_s) * 1000, 2) if ends and key_up_s is not None else None
    late = [r["i"] for r in rows if key_up_s is not None and r.get("run_s", 0) > key_up_s + bar_ms / 1000]
    turns = column("turn_ms")
    shown = column("key_to_commit_ms")
    out = {"presses": len(times), "ran": pressed["ran"], "made": made, "ran_in_key_order": pressed["ran_in_key_order"],
           "double_runs": pressed["double_runs"], "stray_runs": pressed["stray_runs"],
           "queue_wait_ms": spread([r.get("queue_wait_ms") for r in rows]), "held_ms": spread(column("held_ms")),
           "turn_ms": spread(turns), "handler_ms": spread(column("handler_ms")),
           "key_to_commit_ms": spread(shown), "frames": spread(column("frames")),
           "shown_late": sum(1 for v in shown if isinstance(v, (int, float)) and v > bar_ms),
           "last_key_to_last_ms": last, "last_key_to_last_frames": int(math.ceil(max(0.0, last) / refresh_ms)) if last is not None else None,
           "key_up_to_last_ms": after_up, "runs_after_key_up": len(late),
           "turn_first_ms": turns[0] if turns else None, "turn_last_ms": turns[-1] if turns else None,
           "turn_per_made_ms": slope(turns), "held": held,
           # The counter of `maker-own-turn`: the presses a key hold kept, which ran on a later dispatch than their first.
           "kept_by_hold": sum(1 for r in rows if r.get("dispatches", 0) > 1 and (r.get("held_ms") or 0) > 0)}
    why = []
    if pressed["ran"] != len(times):
        why.append(f"{pressed['ran']} of {len(times)} key-downs ran their action")
    if made is not None and made != len(times):
        why.append(f"{len(times)} key-downs made {made}")
    if not pressed["ran_in_key_order"]:
        why.append("the actions ran in another order than the keys")
    if pressed["double_runs"] or pressed["stray_runs"]:
        why.append(f"{pressed['double_runs']} second runs of a press, {pressed['stray_runs']} runs no press explains")
    turn_max = (out["turn_ms"] or {}).get("max")
    if turn_max is None or turn_max > refresh_ms:
        why.append(f"a press's own turn took {turn_max} ms (bar {refresh_ms:.1f})")
    if out["shown_late"]:
        why.append(f"{out['shown_late']} came later than {TARGET_FRAMES} refreshes after their own key (the slowest {max(shown):.0f} ms, bar {bar_ms:.1f})")
    if last is None or last > bar_ms:
        why.append(f"the last one came {last} ms after the last key (bar {bar_ms:.1f})")
    if after_up is not None and after_up > bar_ms:
        why.append(f"the last one came {after_up} ms after the key's release (bar {bar_ms:.1f})")
    if late:
        why.append(f"{len(late)} actions started later than {TARGET_FRAMES} refreshes after the key's release")
    grow = out["turn_per_made_ms"]
    if grow is not None and grow > 0.1:
        why.append(f"the turn grows {grow} ms with each one made")
    out["target"] = {"ok": not why, "why": why}
    return out


def point_events(lines, timebase, module) -> list:
    """The signposts that are one event and no interval (`stall.busy_turn ms= stage=`, `stall.over_budget class= owner=
    ms=`), on the clock of the module's `parse` (pure): [{"name", "category", "at_s", "fields"}]."""
    numer, denom = timebase or (0, 0)
    out = []
    for raw in lines:
        line = raw.strip()
        header = module.TIMEBASE_HEADER.match(line)
        if header:
            numer, denom = int(header.group(1)), int(header.group(2))
            continue
        if not line.startswith("{"):
            continue
        try:
            event = json.loads(line)
        except ValueError:
            continue
        mach = event.get("machTimestamp")
        if (event.get("eventType") != "signpostEvent" or event.get("subsystem") != SUBSYSTEM or event.get("signpostType") != "event"
                or not isinstance(mach, int) or not denom):
            continue
        out.append({"name": event.get("signpostName"), "category": event.get("category"), "at_s": mach * numer / denom / 1e9,
                    "fields": module.fields(event.get("eventMessage", ""))})
    return out


def other_work(intervals, begin_s: float, end_s: float, events=()) -> list:
    """The named work that is no press's own record and began in [begin_s, end_s]: the intervals of the other
    categories (`create.tab`, `stall.main_task` by its owner) and the events that carry their own `ms` (`stall.busy_turn`
    by its stage, `stall.over_budget` by its owner), the largest total first (pure):
    [{"name", "category", "what", "count", "total_ms", "p50_ms", "max_ms"}]."""
    by_name: dict = {}
    for interval in intervals:
        if interval.get("category") in ("action", "key") or not begin_s <= interval["at_s"] <= end_s:
            continue
        told = interval.get("fields") or {}
        by_name.setdefault((interval.get("name"), interval.get("category"), told.get("owner") or told.get("kind") or ""), []).append(interval["ms"])
    for event in events:
        told = event.get("fields") or {}
        if event.get("category") in ("action", "key") or not begin_s <= event["at_s"] <= end_s:
            continue
        try:
            took = float(told["ms"])
        except (KeyError, ValueError):
            continue
        by_name.setdefault((event.get("name"), event.get("category"), told.get("stage") or told.get("owner") or ""), []).append(took)
    rows = [{"name": name, "category": category, "what": what, "count": len(values), "total_ms": round(sum(values), 1),
             "p50_ms": pct(values, .5), "max_ms": pct(values, 1)} for (name, category, what), values in by_name.items()]
    return sorted(rows, key=lambda r: -r["total_ms"])[:24]


def made_meanwhile(before: dict, now: dict, unit: str) -> dict:
    """What a burst made by `now` (pure): `stand_ins`, the app's own stand-ins still waiting for the daemon's (a tab's id
    begins `pending_`), and `daemon_made`, the ones the daemon made and the app's store holds."""
    key = {"tabs": "tab_ids", "panes": "pane_ids", "workspaces": "workspace_ids"}[unit]
    new = [ref for ref in now.get(key) or [] if ref not in (before.get(key) or [])]
    waiting = [ref for ref in new if str(ref).startswith("pending_")]
    return {"stand_ins": len(waiting), "daemon_made": len(new) - len(waiting)}


# ---------------------------------------------------------------- the app's signposts

def signposts_module():
    spec = importlib.util.spec_from_file_location("perf_signposts", os.path.join(HERE, "perf-signposts.py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class Signposts:
    """The app's signposts while a burst plays (CATEGORIES): `log stream` for one process, read on a thread."""

    def __init__(self, pid: int, path: str, categories=None):
        self.path, self.lines, self.ready = path, [], threading.Event()
        wanted = ", ".join(f'"{c}"' for c in (categories or CATEGORIES))
        predicate = (f'subsystem == "{SUBSYSTEM}" AND processID == {int(pid)} AND category IN {{{wanted}}}')
        self.process = subprocess.Popen(["/usr/bin/log", "stream", "--signpost", "--style", "ndjson", "--predicate", predicate],
                                        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
        self.thread = threading.Thread(target=self.read, daemon=True)
        self.thread.start()

    def read(self):
        for line in self.process.stdout:
            self.ready.set()  # the stream's first line says it is filtering: it is attached
            self.lines.append(line.rstrip("\n"))

    def wait_ready(self, timeout=10.0) -> bool:
        return self.ready.wait(timeout)

    def stop(self, flush=1.5) -> list:
        time.sleep(flush)  # sleep-ok: logd hands a signpost to its stream a moment after the app emitted it
        self.process.terminate()  # the PID this script started
        try:
            self.process.wait(10)
        except subprocess.TimeoutExpired:
            self.process.kill()
        self.thread.join(5)
        with open(self.path, "w") as handle:
            handle.write("\n".join(self.lines) + "\n")
        return self.lines


# ---------------------------------------------------------------- one row (it drives the app)

class Bursts:
    """The rows on one app: `call(method, params, timeout) -> dict`, `act(action, **args) -> dict`, the app's PID, the
    workspace the bursts run in (shown), a folder for the raw streams, and `say`."""

    def __init__(self, call, act, pid: int, workspace: str | None, out: str, say, view=None, page_url=None):
        self.call, self.act, self.pid, self.workspace, self.out, self.say = call, act, pid, workspace, out, say
        self.view, self.page_url = view, page_url
        self.signposts = signposts_module()
        os.makedirs(out, exist_ok=True)

    # -- what the session holds

    def counts(self) -> dict:
        """{"tabs", "panes", "workspaces", "tab_ids"} of the bench workspace, read from the app's own topology."""
        snap = self.call("snapshot.get", None, 180)
        topology = snap.get("topology") or snap
        rows = topology.get("workspaces") if isinstance(topology, dict) else None
        out = {"workspaces": len(rows) if isinstance(rows, list) else None, "tabs": None, "panes": None, "tab_ids": [], "pane_ids": [],
               "workspace_ids": [w.get("id") for w in rows] if isinstance(rows, list) else []}
        view = self.view(topology) if self.view else None
        if view:
            out["panes"] = len(view["panes"])
            out["pane_ids"] = [p.get("id") for p in view["panes"]]
            out["tab_ids"] = [t.get("id") for p in view["panes"] for t in p.get("tabs") or []]
            out["tabs"] = len(out["tab_ids"])
        return out

    def settled(self) -> dict:
        return self.call("debug.burst", {"action": "status"}, 30)

    def wait_settled(self, deadline: float, first_wait: float) -> tuple[bool, dict]:
        """No status call for `first_wait` seconds (a poll is main-thread work in the tail that is measured), then one
        every half second until the app says the burst is done or `deadline` seconds passed."""
        time.sleep(first_wait)  # sleep-ok: the tail after the last key is measured; nothing may be asked meanwhile
        began = time.monotonic()
        status: dict = {}
        while True:
            status = self.settled()
            if (status.get("recording") and not status.get("sequence_playing") and status.get("pending_intents") == 0):
                return True, status
            if time.monotonic() - began > deadline:
                return False, status
            time.sleep(0.5)

    def restore(self, before: dict, unit: str):
        """Closes what the burst made: every tab, pane or workspace that was not there before, by its id, as a script."""
        after = self.counts()
        if unit == "workspaces":
            for ref in [w for w in after["workspace_ids"] if w not in before["workspace_ids"]]:
                self.act("closeWorkspace", target=f"workspace:{ref}", focus=False)
        elif unit == "panes":
            for ref in [p for p in after["pane_ids"] if p not in before["pane_ids"]]:
                self.act("closePane", target=f"pane:{ref}", focus=False)
        else:
            for ref in [t for t in after["tab_ids"] if t not in before["tab_ids"]]:
                self.act("closeTab", target=f"tab:{ref}", focus=False)
        for _ in range(40):
            now = self.counts()
            if now.get(unit) == before.get(unit):
                break
            time.sleep(0.5)
        if self.workspace and unit == "workspaces":
            self.act("goToWorkspace", workspace=self.workspace)
            time.sleep(1)

    # -- a row

    def row(self, name: str, command: str, rate: float | None = None, held: dict | None = None, slow_daemon_ms: float | None = None,
            film: bool = False, presses: int | None = None) -> dict:
        spec = COMMANDS[command]
        presses = presses or (held_presses(held) if held else PRESSES_OF.get(command, PRESSES))
        steps, offsets, up = sequence(spec["mods"], spec["key"], presses, gap_ms=1000.0 / rate if rate else None, held=held)
        folder = os.path.join(self.out, name)
        os.makedirs(folder, exist_ok=True)
        record: dict = {"command": command, "action": spec["action"], "rate_per_s": rate, "held": bool(held), "presses": presses,
                        "repeat": {k: held[k] for k in ("delay_ms", "interval_ms")} if held else None,
                        "slow_daemon_ms": slow_daemon_ms, "errors": []}
        before = self.counts()
        stream = Signposts(self.pid, os.path.join(folder, "signposts.ndjson"))
        if not stream.wait_ready():
            record["errors"].append("the signpost stream did not attach")
        time.sleep(0.5)  # sleep-ok: the stream is attached before the first key
        if slow_daemon_ms:
            # Every create of this burst keeps its daemon reply until this script releases it.
            self.call("debug.creation.hold", {"n": list(range(1, presses + 1))}, 30)
        if film:
            record["film"] = self.call("debug.motion", {"action": "record_start", "path": os.path.join(folder, "film.mov")}, 30)
        self.call("debug.frames", {"action": "start"}, 30)
        armed = self.call("debug.burst", {"action": "start"}, 30)
        if armed.get("error"):
            record["errors"].append(f"debug.burst: {armed['error']}")
        sent = self.call("debug.key", {"sequence": steps, "key_window": "shell", "address_when_inactive": True}, 30)
        if sent.get("error") or "base_s" not in sent:
            record["errors"].append(f"debug.key: {json.dumps(sent)[:300]}")
            stream.stop(0.2)
            self.call("debug.burst", {"action": "stop"}, 30)
            self.call("debug.frames", {"action": "stop"}, 30)
            if slow_daemon_ms:
                self.call("debug.creation.release", {}, 30)
            return record
        base = float(sent["base_s"])
        times = [base + offset / 1000 for offset in offsets]
        record["delivery"] = sent.get("delivery")
        duration = float(sent.get("duration_ms") or 0) / 1000
        if slow_daemon_ms:
            # One reply every `slow_daemon_ms`, in the creates' order, from the end of the keys on: a daemon that takes
            # that long for each create. After SLOW_RELEASE_S the rest go at once.
            time.sleep(duration + slow_daemon_ms / 2000)  # sleep-ok: the key sequence's own schedule, and half a reply delay
            # The counter of `send-on-write`: no reply was let go yet, so what the daemon made by now it made from
            # requests that did not wait for a reply (one when each request waits for the reply before it).
            record["while_replies_held"] = made_meanwhile(before, self.counts(), spec["unit"])
            began = time.monotonic()
            for number in range(1, presses + 1):
                if time.monotonic() - began > SLOW_RELEASE_S:
                    break
                time.sleep(slow_daemon_ms / (2000 if number == 1 else 1000))  # sleep-ok: the held reply's delay is what the row is about
                self.call("debug.creation.release", {"n": number}, 30)
            self.call("debug.creation.release", {}, 30)
            done, status = self.wait_settled(60, 1.0)
        else:
            done, status = self.wait_settled(40, duration + 6.0)
        frames = self.call("debug.frames", {"action": "stop"}, 30)
        self.call("debug.burst", {"action": "stop"}, 30)
        if film:
            record["film_stop"] = self.call("debug.motion", {"action": "record_stop"}, 60)
        lines = stream.stop()
        parsed = self.signposts.parse(lines, self.signposts.local_timebase())
        if not done:
            record["errors"].append(f"the burst never settled: {json.dumps(status)[:200]}")
        if parsed["lost"]:
            record["errors"].append(f"the signpost stream lost {parsed['lost']} records")
        after = self.counts()
        unit = spec["unit"]
        made = after[unit] - before[unit] if isinstance(after.get(unit), int) and isinstance(before.get(unit), int) else None
        refresh = float(frames.get("refresh_ms") or TARGET_TURN_MS) if isinstance(frames, dict) else TARGET_TURN_MS
        pressed = per_press(times, parsed["intervals"], spec["action"], refresh)
        record.update(summarize(times, pressed, made, bool(held), refresh, key_up_s=base + up / 1000))
        record["rows"] = [{k: v for k, v in row.items() if k not in ("commit_end_s", "run_s")} for row in pressed["rows"]]
        # What else the main thread did from the first key to a second after the last: the work a later key can wait behind.
        record["other_work"] = other_work(parsed["intervals"], times[0], times[-1] + 1.0,
                                          point_events(lines, self.signposts.local_timebase(), self.signposts))
        record["frames_report"] = {k: frames.get(k) for k in ("frames", "refresh_ms", "p50_ms", "p95_ms", "max_ms", "missed", "main_p95_ms", "main_max_ms")} if isinstance(frames, dict) else None
        record["tabs_before"] = before.get("tabs")
        self.say(f"create_burst {name}: ran {record.get('ran')}/{presses}, made {made}, queue {(record.get('queue_wait_ms') or {}).get('p50')} ms, "
                 f"held {(record.get('held_ms') or {}).get('p50')}/{(record.get('held_ms') or {}).get('max')} ms, turn {(record.get('turn_ms') or {}).get('p50')}/"
                 f"{(record.get('turn_ms') or {}).get('max')} ms, key to shown {(record.get('key_to_commit_ms') or {}).get('p50')}/"
                 f"{(record.get('key_to_commit_ms') or {}).get('max')} ms, last key to last {record.get('last_key_to_last_ms')} ms, "
                 f"release to last {record.get('key_up_to_last_ms')} ms, {record.get('runs_after_key_up')} ran after the release"
                 + (f" ERRORS {record['errors']}" if record["errors"] else ""))
        self.restore(before, unit)
        return record

    def prepare(self, command: str):
        """The pane the keys go to shows a terminal with the keyboard: a create's key from a terminal, as the person's."""
        if self.workspace:
            self.act("goToWorkspace", workspace=self.workspace)
            time.sleep(1)

    def phase(self, commands, rates, held=("fastest", "default"), slow=(), film: bool = False) -> dict:
        """`held`: the names of the repeat speeds (HELD_SPEEDS) a held key is played at. `slow`: the reply delays (ms)."""
        out: dict = {}
        for command in commands:
            self.prepare(command)
            rows: dict = {}
            bounded = PRESSES_OF.get(command)  # a split or a workspace: the window bounds how many a held key may make
            for rate in rates:
                rows[f"presses_{rate:g}_per_s"] = self.row(f"{command}-{rate:g}", command, rate=rate, film=film)
            for speed in held or ():
                rows[f"held_{speed}"] = self.row(f"{command}-held-{speed}", command, held=HELD_SPEEDS[speed], film=film, presses=bounded)
            for ms in slow:
                rows[f"slow_daemon_{ms:g}_ms"] = self.row(f"{command}-slow{ms:g}", command, rate=10, slow_daemon_ms=ms,
                                                           presses=min(SLOW_PRESSES, bounded or SLOW_PRESSES), film=film)
                if held:
                    rows[f"held_slow_daemon_{ms:g}_ms"] = self.row(f"{command}-held-slow{ms:g}", command, held=SLOW_HELD, slow_daemon_ms=ms,
                                                                    presses=bounded, film=film)
            out[command] = rows
        return out


def misses(phases: dict) -> list:
    """One line per row that missed its bar or did not run (pure)."""
    out = []
    for phase, commands in phases.items():
        for command, rows in (commands or {}).items():
            for name, row in (rows or {}).items():
                if not isinstance(row, dict):
                    continue
                if row.get("errors"):
                    out.append(f"{phase} {command} {name}: {'; '.join(row['errors'])[:160]}")
                elif not (row.get("target") or {}).get("ok"):
                    out.append(f"{phase} {command} {name}: " + "; ".join((row.get("target") or {}).get("why") or ["no numbers"]))
    return out


def chosen(opts, name: str, default: str) -> list:
    """A comma list the run narrows the lane by: the option `create_burst_<name>` when the caller has one, else the
    environment's `CMUX_CREATE_BURST_<NAME>`, else `default` (pure but for the environment)."""
    value = getattr(opts, f"create_burst_{name}", None) or os.environ.get(f"CMUX_CREATE_BURST_{name.upper()}") or default
    return [part.strip() for part in str(value).split(",") if part.strip()]


def plan(opts) -> dict:
    """What a run plays (pure but for the environment): the commands, the kinds of rows (`presses`: 20 presses at each
    rate; `held`: the key held at both repeat speeds; `slow`: the rows with a slow daemon) and the phases."""
    kinds = chosen(opts, "rows", "presses,held,slow")
    return {"commands": [c for c in chosen(opts, "commands", ",".join(COMMANDS)) if c in COMMANDS],
            "rates": RATES if "presses" in kinds else (), "held": ("fastest", "default") if "held" in kinds else (),
            "slow": (660, 2000) if "slow" in kinds else (), "phases": chosen(opts, "phases", "quiet,streaming")}


def run(arm) -> dict:
    """The lane: every command's rows with the session quiet, then while the mock chats stream. Narrowed by
    `CMUX_CREATE_BURST_COMMANDS`, `_ROWS` and `_PHASES` (see `plan`)."""
    import large_session_kinds
    # Opt-in whatever the caller's loader does with `DEFAULT`: unnarrowed this is 84 rows, most of an hour an arm.
    if "create_burst" not in f"{getattr(arm.opts, 'lanes', '')},{getattr(arm.opts, 'only_lanes', '')}".split(","):
        return {"skipped": "opt-in: name it with --lanes or --only-lanes"}
    todo = plan(arm.opts)
    commands = todo["commands"]
    bursts = Bursts(lambda method, params=None, timeout=120: arm.call(method, params, timeout=timeout),
                    lambda action, target=None, focus=True, **args: arm.act(action, target=target, focus=focus, **args),
                    arm.bench.process.pid, getattr(arm, "bench_ws", None), os.path.join(arm.out, "create_burst"), arm.say,
                    view=lambda topology: large_session_kinds.workspace_view(topology, arm.bench_ws))
    phases = {}
    if "quiet" in todo["phases"]:
        phases["quiet"] = bursts.phase(commands, todo["rates"], held=todo["held"], slow=todo["slow"])
    driver, log = arm.start_turns(1800, "create-burst") if "streaming" in todo["phases"] else (None, None)
    turns = None
    if driver:
        time.sleep(3)  # the first turns have started
        try:
            phases["streaming"] = bursts.phase(commands, todo["rates"], held=todo["held"])
        finally:
            turns = arm.end_turns(driver, log, wait=5)
    return dict(phases, turns=turns, misses=misses(phases), plan=todo,
                target={"turn_ms": round(TARGET_TURN_MS, 2), "shown_within_refreshes": TARGET_FRAMES,
                        "last_within_refreshes_of_the_last_key_and_of_its_release": TARGET_FRAMES})


# ---------------------------------------------------------------- standalone

def first_workspace_view(topology: dict, ref=None):
    """The workspace `ref` (default: the focused one) of a topology, flat: {"panes": [{"id", "tabs": [...]}]}."""
    import large_session_kinds
    ref = ref or (topology.get("focus") or {}).get("workspace")
    return large_session_kinds.workspace_view(topology, ref) if ref else None


def standalone(opts) -> int:
    from bench_launch import BenchApp, rpc_at
    app = None
    if opts.socket:
        socket_path, pid = opts.socket, opts.pid
    else:
        app = BenchApp(opts.app, out=opts.out, env={"CMUX_MOCK_KEYCHAIN": "1"})
        app.launch(timeout=300)
        socket_path, pid = app.socket, app.process.pid
        time.sleep(opts.settle)

    def call(method, params=None, timeout=120):
        try:
            reply = rpc_at(socket_path, method, params, timeout=timeout)
        except (OSError, ValueError) as error:
            return {"error": f"{method}: {error}"}
        return reply if isinstance(reply, dict) else {"error": f"{method}: no reply"}

    def act(action, target=None, focus=True, **args):
        params = {"action": action, "args": args, "wait": True, "origin": "script", "idempotency_key": f"mutation_{uuid.uuid4().hex}"}
        if focus:
            params["focus"] = True
        if target:
            params["target"] = target
        return call("action.run", params)

    say = lambda text: print(f"create-burst: {text}", flush=True)  # noqa: E731
    try:
        snap = call("snapshot.get", None, 180)
        workspace = opts.workspace or ((snap.get("topology") or snap).get("focus") or {}).get("workspace")
        bursts = Bursts(call, act, pid, workspace, opts.out, say, view=lambda topology: first_workspace_view(topology, workspace))
        commands = [c for c in opts.commands.split(",") if c in COMMANDS]
        rates = [float(r) for r in opts.rates.split(",") if r]
        slow = [float(s) for s in opts.slow_daemon_ms.split(",") if s]
        held = [h for h in opts.held.split(",") if h in HELD_SPEEDS]
        report = {"phase": opts.phase, "rows": bursts.phase(commands, rates, held, slow=slow, film=opts.film)}
        report["misses"] = misses({opts.phase: report["rows"]})
        with open(os.path.join(opts.out, "create-burst.json"), "w") as handle:
            json.dump(report, handle, indent=1)
        print("CREATE-BURST " + json.dumps({"misses": report["misses"]}))
    finally:
        if app is not None and not opts.keep:
            app.stop()
    return 0


def self_test() -> int:
    steps, offsets, up = sequence(("ctrl",), "`", 3, gap_ms=100)
    assert [s["key_code"] for s in steps] == [59, 50, 50, 50, 50, 50, 50, 59], steps
    assert offsets == [10.0, 110.0, 210.0] and up == 218.0, (offsets, up)
    steps, offsets, up = sequence(("cmd", "shift"), "d", 4, held={"delay_ms": 225.0, "interval_ms": 30.0})
    assert [bool(s.get("repeat")) for s in steps if s["key_code"] == 2 and s["down"]] == [False, True, True, True]
    assert offsets == [12.0, 237.0, 267.0, 297.0] and up == 305.0, (offsets, up)
    assert held_presses(HELD) == 61 and held_presses(HELD_SPEEDS["default"]) == 20 and held_presses(SLOW_HELD) == 27
    times = [100.0, 100.1, 100.2]

    def interval(name, at, ms, **fields):
        return {"name": name, "category": name.split(".")[0], "at_s": at, "ms": ms, "fields": {k: str(v) for k, v in fields.items()}}

    # Press 0 runs in its own dispatch; press 1 is held 150 ms and runs on a second dispatch; press 2 never runs.
    intervals = [
        interval("key.frame", 100.002, 9.0, age_ms=2.0), interval("action.perform", 100.003, 4.0, id="newSurface", origin="user", input_age_ms=3.0),
        interval("action.commit", 100.003, 7.0, id="newSurface", origin="user", input_age_ms=3.0),
        interval("key.frame", 100.101, 1.0, age_ms=1.0), interval("key.frame", 100.251, 12.0, age_ms=151.0),
        interval("action.perform", 100.252, 5.0, id="newSurface", origin="user", input_age_ms=152.0),
        interval("action.commit", 100.252, 10.0, id="newSurface", origin="user", input_age_ms=152.0),
        interval("key.frame", 100.2005, 0.5, age_ms=0.5),
        interval("action.perform", 100.4, 1.0, id="closeTab", origin="user", input_age_ms=1.0),
    ]
    pressed = per_press(times, intervals, "newSurface")
    rows = pressed["rows"]
    assert rows[0]["held_ms"] == 0.0 and rows[0]["turn_ms"] == 9.0 and rows[0]["queue_wait_ms"] == 2.0, rows[0]
    assert rows[1]["dispatches"] == 2 and abs(rows[1]["held_ms"] - 150.0) < 0.01 and rows[1]["turn_ms"] == 12.0, rows[1]
    assert abs(rows[1]["key_to_commit_ms"] - 162.0) < 0.01 and rows[1]["frames"] == 10, rows[1]
    assert rows[2]["runs"] == 0 and "turn_ms" not in rows[2], rows[2]
    assert pressed["ran"] == 2 and pressed["ran_in_key_order"] and pressed["stray_runs"] == 0, pressed
    summary = summarize(times, pressed, 2, held=False, key_up_s=100.208)
    assert summary["last_key_to_last_ms"] == 62.0 and summary["key_up_to_last_ms"] == 54.0 and not summary["target"]["ok"], summary
    assert any("2 of 3 key-downs ran" in why for why in summary["target"]["why"]), summary["target"]
    assert summary["shown_late"] == 1 and summary["runs_after_key_up"] == 1, summary  # press 1: shown after 162 ms, run 44 ms after the release
    assert summary["kept_by_hold"] == 1, summary  # press 1 waited in a hold
    made = [dict(interval("terminal.surface", at, ms), category="create") for at, ms in ((100.02, 18.0), (100.12, 22.0), (300.0, 9.0))]
    module = signposts_module()
    busy = ['#timebase 1/1', json.dumps({"eventType": "signpostEvent", "subsystem": SUBSYSTEM, "category": "stall", "signpostName": "stall.busy_turn",
                                        "signpostType": "event", "machTimestamp": 100_500_000_000, "eventMessage": "ms=31 stage=display stepped=0"}),
            json.dumps({"eventType": "signpostEvent", "subsystem": SUBSYSTEM, "category": "action", "signpostName": "action.stage",
                        "signpostType": "event", "machTimestamp": 100_600_000_000, "eventMessage": "id=x stage=chrome ms=9.00"}), "not json"]
    events = point_events(busy, None, module)
    assert [(e["name"], round(e["at_s"], 1), e["fields"].get("stage")) for e in events] == [("stall.busy_turn", 100.5, "display"), ("action.stage", 100.6, "chrome")], events
    work = other_work(intervals + made, 100.0, 101.2, events)
    saved = {k: os.environ.pop(k, None) for k in ("CMUX_CREATE_BURST_COMMANDS", "CMUX_CREATE_BURST_ROWS", "CMUX_CREATE_BURST_PHASES")}
    assert plan(None) == {"commands": list(COMMANDS), "rates": RATES, "held": ("fastest", "default"), "slow": (660, 2000), "phases": ["quiet", "streaming"]}
    os.environ.update(CMUX_CREATE_BURST_COMMANDS="terminal_tab,nope", CMUX_CREATE_BURST_ROWS="held", CMUX_CREATE_BURST_PHASES="quiet")
    assert plan(None) == {"commands": ["terminal_tab"], "rates": (), "held": ("fastest", "default"), "slow": (), "phases": ["quiet"]}, plan(None)
    for k, v in saved.items():
        os.environ.pop(k, None) if v is None else os.environ.__setitem__(k, v)
    assert work == [{"name": "terminal.surface", "category": "create", "what": "", "count": 2, "total_ms": 40.0, "p50_ms": 18.0, "max_ms": 22.0},
                    {"name": "stall.busy_turn", "category": "stall", "what": "display", "count": 1, "total_ms": 31.0, "p50_ms": 31.0, "max_ms": 31.0}], work
    assert made_meanwhile({"tab_ids": ["a"]}, {"tab_ids": ["a", "pending_tab_1", "tab_9", "pending_tab_2"]}, "tabs") == {"stand_ins": 2, "daemon_made": 1}
    # A held key's row has the same bars: a repeat that makes nothing misses.
    assert not summarize(times, pressed, 2, held=True, key_up_s=100.208)["target"]["ok"]
    assert slope([1.0, 2.0, 3.0, 4.0]) == 1.0 and slope([5.0, 5.0, 5.0]) == 0.0 and slope([1.0]) is None
    good = per_press([1.0, 1.1], [interval("key.frame", 1.001, 6.0, age_ms=1.0), interval("action.perform", 1.002, 2.0, id="newSurface", origin="user", input_age_ms=2.0),
                                  interval("action.commit", 1.002, 4.0, id="newSurface", origin="user", input_age_ms=2.0),
                                  interval("key.frame", 1.101, 6.0, age_ms=1.0), interval("action.perform", 1.102, 2.0, id="newSurface", origin="user", input_age_ms=2.0),
                                  interval("action.commit", 1.102, 4.0, id="newSurface", origin="user", input_age_ms=2.0)], "newSurface")
    assert summarize([1.0, 1.1], good, 2, held=False, key_up_s=1.108)["target"]["ok"]
    assert summarize([1.0, 1.1], good, 2, held=False, key_up_s=1.108)["kept_by_hold"] == 0
    assert summarize([1.0, 1.1], good, 2, held=True, key_up_s=1.108)["target"]["ok"]
    assert misses({"quiet": {"terminal_tab": {"a": {"target": {"ok": False, "why": ["x"]}}, "held": {"held": True, "target": {"ok": False, "why": ["y"]}},
                                             "fine": {"target": {"ok": True, "why": []}}}}}) == ["quiet terminal_tab a: x", "quiet terminal_tab held: y"]
    print("self-test ok")
    return 0


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--app")
    ap.add_argument("--socket", help="an app that already runs (with --pid)")
    ap.add_argument("--pid", type=int)
    ap.add_argument("--workspace")
    ap.add_argument("--out")
    ap.add_argument("--phase", default="quiet")
    ap.add_argument("--commands", default="terminal_tab")
    ap.add_argument("--rates", default="8,10,12")
    ap.add_argument("--held", default="fastest,default", help="the repeat speeds of the held rows (fastest, default); empty: none")
    ap.add_argument("--slow-daemon-ms", default="")
    ap.add_argument("--film", action="store_true")
    ap.add_argument("--keep", action="store_true", help="leave the app running")
    ap.add_argument("--settle", type=float, default=8.0)
    ap.add_argument("--self-test", action="store_true")
    opts = ap.parse_args(argv)
    if opts.self_test:
        return self_test()
    if not opts.out or not (opts.app or (opts.socket and opts.pid)):
        ap.error("--out and --app (or --socket with --pid) are needed")
    os.makedirs(opts.out, exist_ok=True)
    return standalone(opts)


if __name__ == "__main__":
    sys.exit(main())
