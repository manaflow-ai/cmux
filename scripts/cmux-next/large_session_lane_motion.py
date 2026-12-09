#!/usr/bin/env python3
"""Lane `motion` of the large-session check: each layout action's animation, frame by frame, in the seeded session,
once while it is quiet and again while the mock chats stream.

Each action runs as a person's (its key, or the action with a person's origin: `debug.action_stages`, `debug.key`)
with two recordings around it: `debug.motion` (every traced animation's span: its name, when it began and how long it
ran to rest) and `debug.frames` (the display link's ticks on the main thread). A span's row is

    name, animates    the span and what it moves (ANIMATES)
    driver            clock: stepped by the app's motion clock, once per display-link tick; render_server: a Core
                      Animation or AppKit animation, drawn out of process; work: a timed stretch of main-thread
                      work, no motion
    at_ms, ms         when it began in the recording and how long it ran, begin to rest
    frames            display-link ticks inside the span; missed: display frames inside it with no tick;
                      longest_frame_ms: the longest gap between two ticks; first_frame_ms: begin to the first tick
    clock_frames      frames the motion clock itself stepped inside the span

The actions: split right (Cmd-D) and the close of that pane, zoom in and out, a divider resize, a new tab (Cmd-T) and
its close (Cmd-W), a new workspace (Cmd-N) and its close (the sidebar's row comes and goes), and the sidebar hidden
and shown (Cmd-B). What `debug.motion` can not give is in the result (`limits`); what each number's ends are, in
`clocks`. The rows report; nothing here is a gate, and the lane never sets `chrome_next_frame` or `content_ready`.
Every action carries its own `seconds`; one whose setup or verb failed has `error`, in the app's words, and no
numbers. Each phase ends on the bench workspace with the panes, tabs, workspaces and sidebar it began with, and says
so (`restored`).

Opt-in (`DEFAULT = False`: it runs only when `--lanes` or `--only-lanes` names it): about 55 s an arm (eleven
recordings of about 1.5 s a phase, 6 s of setup and checks, 3 s for the chats to start and up to 5 s for them to
stop), and it changes the bench workspace's layout and the sidebar before the lanes after it run.
"""

from __future__ import annotations

import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import large_session_frames as frames  # noqa: E402
from action_stages import Driver  # noqa: E402

DEFAULT = False

LEAD_S = 0.15  # a few frames at rest before the action
REST_S = 0.8  # the animation runs to rest
MORE_S = 1.0  # once more when the motion clock still steps after REST_S
MAX_SPANS = 16
CLOCK = "Motion.clock"

# (the span's name, or a prefix when it ends with a dot; what steps it; what it moves).
ANIMATES = (
    ("layout.content", "work", "a layout act attaching pane content (main-thread work, no motion)"),
    ("layout.hide", "work", "a layout act hiding pane content (main-thread work, no motion)"),
    ("layout.show", "work", "a layout act showing pane content (main-thread work, no motion)"),
    ("layout.place", "work", "a layout act placing the panes in the pass that shows it (main-thread work, no motion)"),
    ("layout", "clock", "the panes' and dividers' frames: split, close, zoom and resize"),
    ("tabs.autoscroll", "clock", "the tab strip scrolling to the selected tab while its tabs move"),
    ("sidebar.width", "clock", "the sidebar's width as it shows or hides"),
    ("sidebar.toggleGlyph", "clock", "the titlebar's sidebar toggle glyph"),
    ("sidebar.cardSlot", "clock", "the sidebar's bottom card slot height"),
    ("sidebar.cardSettle", "clock", "the sidebar's bottom card slot settling"),
    ("sidebar.footerCollapse", "clock", "the sidebar footer collapsing"),
    ("hoverCard.", "clock", "a hover card"),
    ("appScene.choreography", "clock", "an app scene's glyph choreography"),
    ("layer.", "render_server", "one layer property (the key path in the name), a Core Animation animation"),
    ("appkit.", "render_server", "an AppKit animation group (view frames and alphas)"),
    ("timed.", "render_server", "a timed AppKit animation group"),
    ("exit.", "render_server", "a view leaving (an AppKit animation group)"),
    ("card", "render_server", "a card's AppKit animation group"),
)

CLOCKS = {
    "span": ("debug.motion. `ms` runs from MotionTrace.begin (the animation's start, in the main-thread turn that began "
             "it) to MotionTrace.end (the frame it came to rest in, or a Core Animation or AppKit completion block). "
             "`at_ms` is from the recording's start. CACurrentMediaTime, in the app."),
    "frames": ("debug.frames: the vsync time of each display-link tick on the main thread, on the same clock. A span is "
               "placed on it by the recording's start: `started_s` when the app's reply has it (`align.source` app), "
               "else the middle of this lane's own start call (`align.source` bracket, off by at most "
               "`align.error_ms`)."),
}
LIMITS = [
    "debug.motion's spans carry a name, a start and a length only (MotionDebug.swift, `report`: `spans` is name, ms, "
    "at_ms): frames presented, missed and the longest frame are not in it. This lane takes them from debug.frames' "
    "ticks inside the span.",
    "For a clock span those ticks are the animation's own frames (the motion clock steps once per tick; "
    "`clock_frames` is its own count). A tick whose vsync came just before the span began is not counted, so "
    "`frames` can be one short of `clock_frames`.",
    "For a render_server span (Motion+AppKit.swift: `add` and `traced` close the span in a completion block) the "
    "frames are drawn by the render server, out of process: no in-app verb counts them. Its `frames`, `missed` and "
    "`longest_frame_ms` say whether the main thread was free during the span, not what was presented, and "
    "`first_frame_ms` is not the animation's first frame. Only a window-server recording (debug.motion record_*) "
    "sees those frames; this lane does not make one.",
    "`ms` begins at the animation's start, not at its first presented frame: `first_frame_to_rest_ms` is `ms` less "
    "`first_frame_ms`, for clock spans only.",
    "The sidebar's row coming and going (new workspace, close) has no span of its own in debug.motion; the row "
    "reports whatever spans the act began (the layout's, the tab strip's, Core Animation's).",
]


def animates(name: str):
    """(driver, what it moves) of a span name; ("unknown", "") for a name this table does not know (pure)."""
    for known, driver, what in ANIMATES:
        if name == known or (known.endswith(".") and name.startswith(known)):
            return driver, what
    return "unknown", ""


def origin(motion, called_s, answered_s) -> dict:
    """Where the recording's start is on the clock of `debug.frames`: the app's own `started_s`, else the middle of
    the start call as this lane timed it (pure). {started_s, source, error_ms}."""
    started = frames.number((motion or {}).get("started_s")) if isinstance(motion, dict) else None
    if started is not None and started > 0:
        return {"started_s": started, "source": "app", "error_ms": 0.0}
    if frames.number(called_s) is None or frames.number(answered_s) is None or answered_s < called_s:
        return {"started_s": None, "source": "none", "error_ms": None}
    return {"started_s": (called_s + answered_s) / 2.0, "source": "bracket", "error_ms": round((answered_s - called_s) * 500.0, 2)}


def clock_times(motion) -> list:
    """When the motion clock stepped, ms from the recording's start (`samples` named `clock.dt_ms`) (pure)."""
    samples = motion.get("samples") if isinstance(motion, dict) else None
    return sorted(s["t_ms"] for s in samples or [] if isinstance(s, dict) and s.get("name") == "clock.dt_ms" and frames.number(s.get("t_ms")) is not None)


def span_rows(motion, stats, started_s) -> list:
    """One row per span of a `debug.motion` report, in the order they began (pure). `stats`: the raw `debug.frames`
    reply of the same stretch; `started_s`: the motion recording's start on that reply's clock, None when unknown
    (the frame numbers are then None, never 0)."""
    stepped = clock_times(motion)
    rows = []
    for span in (motion.get("spans") if isinstance(motion, dict) else None) or []:
        if not isinstance(span, dict) or frames.number(span.get("ms")) is None or frames.number(span.get("at_ms")) is None:
            continue
        name, at, ms = str(span.get("name")), float(span["at_ms"]), float(span["ms"])
        driver, what = animates(name)
        row = {"name": name, "animates": what, "driver": driver, "at_ms": round(at, 1), "ms": round(ms, 1),
               "clock_frames": sum(1 for t in stepped if at <= t <= at + ms)}
        inside = frames.window(stats, started_s + at / 1000.0, started_s + (at + ms) / 1000.0) if started_s is not None else frames.window(None, None, None)
        row.update(inside)
        if driver == "clock" and inside["first_frame_ms"] is not None:
            row["first_frame_to_rest_ms"] = round(max(0.0, ms - inside["first_frame_ms"]), 1)
        rows.append(row)
    return sorted(rows, key=lambda r: r["at_ms"])


def whole(rows: list, stats, started_s):
    """The act's animation as one stretch, from its first span's start to its last span's rest (work spans apart):
    {ms, frames, missed, longest_frame_ms, first_frame_ms, spans}; None with no animation span (pure)."""
    moving = [r for r in rows if r["driver"] != "work"]
    if not moving:
        return None
    start, end = min(r["at_ms"] for r in moving), max(r["at_ms"] + r["ms"] for r in moving)
    inside = frames.window(stats, started_s + start / 1000.0, started_s + end / 1000.0) if started_s is not None else frames.window(None, None, None)
    return dict(inside, ms=round(end - start, 1), spans=len(moving))


def work(motion) -> dict:
    """Each timed animator's main-thread work per frame, without the frame list: {name: {frames, p95_ms, max_ms}}."""
    out = {}
    for name, row in ((motion.get("work") if isinstance(motion, dict) else None) or {}).items():
        if isinstance(row, dict):
            out[name] = {"frames": row.get("frames"), "p95_ms": row.get("p95_ms"), "max_ms": row.get("max_ms")}
    return out


def policy(motion) -> dict:
    """The app's motion settings a report carries (pure)."""
    motion = motion if isinstance(motion, dict) else {}
    return {key: motion.get(key) for key in ("speed", "reduce_motion", "animations_enabled", "pane_animations", "disabled_categories")}


def no_span(motion) -> str:
    """Why a recording has no span, from the app's own motion settings (pure)."""
    settings = policy(motion)
    if settings.get("reduce_motion") is True:
        return "Reduce Motion is on: the app animates nothing"
    if settings.get("animations_enabled") is False:
        return f"animations are off (speed {settings.get('speed')})"
    return f"no traced animation began and came to rest in the recording (the app's motion settings: {settings})"


def still_moving(motion) -> bool:
    return CLOCK in ((motion.get("active_clients") if isinstance(motion, dict) else None) or [])


def summary(motion, stats, placed: dict) -> dict:
    """One recorded act's row (pure): its spans (the first MAX_SPANS; `span_count` is all of them), the act as one
    stretch, the whole recording's frames, each animator's work and how the spans were placed on the frame clock."""
    rows = span_rows(motion, stats, placed.get("started_s"))
    out = {"spans": rows[:MAX_SPANS], "span_count": len(rows), "whole": whole(rows, stats, placed.get("started_s")),
           "recording": frames.recording(stats), "work_ms": work(motion),
           "align": {"source": placed.get("source"), "error_ms": placed.get("error_ms")}, "moving_at_end": still_moving(motion)}
    if not [r for r in rows if r["driver"] != "work"]:
        out["no_span"] = no_span(motion)
    return out


def applied(reply) -> bool:
    """Whether a staged run's result held in the app (its `local` stage was reached)."""
    return isinstance(reply, dict) and frames.number((reply.get("stages_ms") or {}).get("local")) is not None


def staged(reply) -> str:
    """Why a staged run is no measurement, "" when it applied (pure)."""
    if applied(reply):
        return ""
    return frames.why(reply) or f"the action did not apply: {str(reply)[:200]}"


# ----- the app


def record(arm, body, refusal) -> tuple:
    """`body()` between a start and a stop of both recordings: (its reply, the row). `refusal(reply)` says why the
    reply is no measurement ("" when it is one): the row is then `error` and nothing else."""
    probe = arm.call("debug.frames", {"action": "start"}, timeout=30)
    called = frames.uptime()
    started = arm.call("debug.motion", {"action": "start"}, timeout=30)
    answered = frames.uptime()
    failed = frames.why(probe) or frames.why(started) or ("" if started.get("recording") is True else f"debug.motion did not record: {str(started)[:200]}")
    if failed:
        arm.call("debug.motion", {"action": "stop"}, timeout=30)
        arm.call("debug.frames", {"action": "stop"}, timeout=30)
        return None, {"error": f"the recordings did not start: {failed}"}
    time.sleep(LEAD_S)
    reply = body()
    time.sleep(REST_S)
    if still_moving(arm.call("debug.motion", {"action": "read"}, timeout=30)):
        time.sleep(MORE_S)
    motion = arm.call("debug.motion", {"action": "stop"}, timeout=60)
    stats = arm.call("debug.frames", {"action": "stop", "raw": True}, timeout=60)
    failed = refusal(reply) or frames.why(motion) or frames.why(stats)
    if failed:
        return reply, {"error": failed}
    return reply, dict(summary(motion, stats, origin(motion, called, answered)), policy=policy(motion))


class Motion:
    """One phase's acts on an arm of the large-session check (`arm.call`, `arm.act`, the bench workspace)."""

    def __init__(self, arm):
        self.arm, self.driver, self.rows = arm, Driver(arm, 1), {}

    def stage(self, row: str, expect: str, **how) -> dict:
        return self.driver.stage(f"motion_{row}", expect, content="none", **how)

    def take(self, name: str, body, refusal=staged):
        """One recorded act: its row, and its reply (None when the act never ran). What undoes an act follows from
        whether the act applied, not from whether its row is a measurement."""
        began = time.monotonic()
        try:
            reply, row = record(self.arm, body, refusal)
        except Exception as error:  # noqa: BLE001  one act's failure must not lose the others
            reply, row = None, {"error": f"{type(error).__name__}: {error}"}
        row["seconds"] = round(time.monotonic() - began, 1)
        self.rows[name] = row
        first = (row.get("spans") or [{}])[0]
        self.arm.say(f"motion {name}: " + (f"ERROR {row['error']}" if row.get("error") else
                                           f"{row.get('span_count')} spans, first {first.get('name')} {first.get('ms')} ms, "
                                           f"{first.get('frames')} frames, {first.get('missed')} missed, whole {row.get('whole')}"))
        return reply

    def skip(self, name: str, why: str):
        self.rows[name] = {"error": why, "seconds": 0.0}

    def sidebar_hidden(self):
        reply = self.arm.call("debug.windows", timeout=60)
        windows = reply.get("windows") if isinstance(reply, dict) else None
        first = windows[0] if isinstance(windows, list) and windows and isinstance(windows[0], dict) else {}
        return first.get("sidebar_hidden") if isinstance(first.get("sidebar_hidden"), bool) else None

    def state(self) -> dict:
        topology = self.arm.topo()
        view = self.arm.view(self.arm.bench_ws, topology)
        workspaces = topology.get("workspaces")
        return {"workspaces": len(workspaces) if isinstance(workspaces, list) else None,
                "panes": len(view["panes"]) if view else None,
                "tabs": sum(len(pane["tabs"]) for pane in view["panes"]) if view else None,
                "shown": (topology.get("focus") or {}).get("workspace"), "sidebar_hidden": self.sidebar_hidden()}

    def panes(self):
        arm, stage, take = self.arm, self.stage, self.take
        if applied(take("split_right", lambda: stage("split_right", "pane_added", key=("d", "command")))):
            take("close_pane", lambda: stage("close_pane", "pane_removed", run="closePane"))
        else:
            self.skip("close_pane", "split_right did not apply: there is no pane of this lane's to close")
        # Zoom and resize need a second pane: one made here, not recorded, and closed after.
        made = arm.act("splitRight")
        if frames.why(made):
            for name in ("zoom_in", "zoom_out", "resize_divider"):
                self.skip(name, f"splitRight (setup): {frames.why(made)}")
            return
        time.sleep(0.8)  # the split came to rest
        if applied(take("zoom_in", lambda: stage("zoom_in", "zoom", run="toggleSplitZoom"))):
            if not applied(take("zoom_out", lambda: stage("zoom_out", "zoom", run="toggleSplitZoom"))):
                arm.act("toggleSplitZoom")  # the pane is still zoomed
                time.sleep(0.5)
        else:
            self.skip("zoom_out", "zoom_in did not apply")
        if applied(take("resize_divider", lambda: stage("resize_divider", "resized", run="resizePaneRight"))):
            arm.act("resizePaneLeft")
            time.sleep(0.4)
        arm.act("closePane")
        time.sleep(0.5)

    def tabs(self):
        if applied(self.take("new_tab", lambda: self.stage("new_tab", "tab", key=("t", "command")))):
            # Cmd-W runs only on a tab that applied: else it would close what was there before.
            self.take("close_tab", lambda: self.stage("close_tab", "tab_removed", key=("w", "command")))
        else:
            self.skip("close_tab", "new_tab did not apply: there is no tab of this lane's to close")

    def workspaces(self):
        arm, bench = self.arm, self.arm.bench_ws
        known = {row.get("id") for row in arm.topo().get("workspaces") or [] if isinstance(row, dict)}
        self.take("new_workspace", lambda: self.stage("new_workspace", "workspace", key=("n", "command")))
        shown = arm.focused().get("workspace")
        # The close acts on the workspace the window shows: only one that was not there before Cmd-N may be closed.
        if known and shown and shown != bench and shown not in known:
            self.take("close_workspace", lambda: self.stage("close_workspace", "workspace", run="closeWorkspace", confirm=True))
        else:
            self.skip("close_workspace", f"the window shows {shown}, not a workspace Cmd-N just made: nothing was closed")
        arm.go(bench)
        time.sleep(0.5)

    def sidebar(self):
        arm = self.arm
        hidden = self.sidebar_hidden()
        if hidden is None:
            for name in ("sidebar_hide", "sidebar_show"):
                self.skip(name, "debug.windows gave no sidebar_hidden for the window")
            return
        bound = arm.call("debug.key", {"key": "b", "modifiers": ["command"], "target": "shell", "dry_run": True}, timeout=30)
        by_key = not frames.why(bound) and bound.get("action") == "toggleSidebar"

        def toggle():
            if by_key:
                return arm.call("debug.key", {"key": "b", "modifiers": ["command"], "target": "shell"}, timeout=30)
            return arm.act("toggleSidebar")  # Cmd-B is bound to something else here

        def flipped(was):
            def refusal(reply):
                if frames.why(reply) or (by_key and reply.get("action") != "toggleSidebar"):
                    return frames.why(reply) or f"Cmd-B ran {reply.get('action')}, not toggleSidebar: {str(reply)[:160]}"
                now = self.sidebar_hidden()
                return "" if now is (not was) else f"the sidebar's hidden state stayed {now} after the toggle"
            return refusal

        # Twice, so the sidebar ends as it began: each row is named for what its toggle does.
        first, second = ("sidebar_show", "sidebar_hide") if hidden else ("sidebar_hide", "sidebar_show")
        how = "Cmd-B (debug.key)" if by_key else "action.run toggleSidebar"
        self.take(first, toggle, flipped(hidden))
        if self.sidebar_hidden() is hidden:
            self.skip(second, f"{first} did not apply")
        else:
            self.take(second, toggle, flipped(not hidden))
        for name in (first, second):
            if not self.rows[name].get("error"):
                self.rows[name]["driven_by"] = how
        if self.sidebar_hidden() is (not hidden):  # the second toggle did not bring it back
            arm.act("toggleSidebar")
            time.sleep(0.5)

    def run(self) -> dict:
        arm = self.arm
        went = arm.go(arm.bench_ws)
        if went.get("error"):
            return {"error": went["error"]}
        time.sleep(0.8)  # the bench workspace is at rest
        before = self.state()
        for part in (self.panes, self.tabs, self.workspaces, self.sidebar):
            try:
                part()
            except Exception as error:  # noqa: BLE001  the rows so far are still the report
                self.rows[f"{part.__name__}_error"] = {"error": f"{type(error).__name__}: {error}", "seconds": 0.0}
        went = arm.go(arm.bench_ws)
        time.sleep(0.5)  # the last act came to rest before the session is compared
        after = self.state()
        out = {"actions": self.rows, "restored": after == before and not went.get("error")}
        if not out["restored"]:
            out["restore_error"] = went.get("error") or f"the session began as {before} and ended as {after}"
        return out


def run(arm) -> dict:
    if not getattr(arm, "bench_ws", None):
        return {"error": "no bench workspace"}
    out = {"clocks": CLOCKS, "limits": LIMITS, "quiet": Motion(arm).run()}
    driver, log = arm.start_turns(600, "motion")
    if not driver:
        out["streaming"] = {"skipped": "no mock chat in this arm"}
        return out
    time.sleep(3)  # the first turns have started
    try:
        out["streaming"] = Motion(arm).run()
    finally:
        out["turns"] = arm.end_turns(driver, log, wait=5)
    return out
