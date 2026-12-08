"""The scroll-after lane: which part of the scroll-frames lane's run makes its last flick slow
(`--scroll-only --only-lanes scroll_after`). A probe, not a gate.

`pinned_flick` of the scroll-frames lane drops ten times the refreshes of the same flick unpinned, and each of its
wheel events takes about 15 ms against 1.5 ms. In a fresh app five pinned workspaces cost nothing of the kind (the
scroll-pins lane: 2.5 ms against 2.2 ms). `pinned_flick` is the lane's only flick after its stressed block and after
its collapse and expand of every group, and the lane has no unpinned flick there to set it against. This lane replays
that order with the scroll-frames lane's own functions, and puts the same one-round flick after each part:

  fresh                    before anything
  (the stressed block)     the lane's scenarios under its load, the filmed one included, then the load ended
  after_load               right after the load ended, the hover cards as the lane's scenarios left them
  after_load_card_closed   the same with the hover cards' pointer off the rows and any shown card closed; every step
                           after it runs that way, and the next one is this one again with a `sample` of the app
  (collapse and expand)    every group collapsed, the lane's flick over the collapsed list, every group expanded
  after_fold               one second after the expand; then the same sampled
  pinned                   five workspaces pinned, one second after the last pin, as `pinned_flick`; then sampled
  unpinned                 the five unpinned again
  unpinned_rested          the same after twenty more seconds
  card_open                the pointer back over the rows, a card shown: what a card left open costs a flick

The hover card: the lane's pointer scenario (`debug.mouse` `hover`) leaves the hover cards with its POINT as the pointer
for the rest of the run (the Mac's own pointer never moves, and `leave` moves only the layout's pointer), and a debug
scroll never dismisses a shown card as a real wheel event does (it is handed to the view, past the app's event
monitors). A card that opens at a rest is then re-targeted and laid out on every tick: run 20261208T055428Z-54457 had
363 card window passes in the 480 events of `after_load`, 10.55 ms an event against 1.51 ms fresh. Every row says
whether a card was shown before and after it (`hover_card_before`, `hover_card_after`) and how many layout passes the
card's window took (`hover_card_passes`): a row with passes measured the card, not the scroll.

Each flick is the lane's `measured` row (frames, dropped refreshes, main ms per frame, stalls and their owners), with
every counter of the sidebar that is not zero, the event times' medians by eighth of the travel, and the rows that are
not workspace rows. The samples are `<arm out>/scroll-after/sample-<step>.txt`. The whole result is
`<arm out>/scroll-after.json`.

Does a scroll tick lay out more than the list? Every row, the stressed ones included, also says what was laid out in
its window: `-[NSView layout]` calls and window layout passes (`debug.frames`: `view_layouts`, `window_layouts`, the
passes by window role), the calls per scroll event and per pass, the calls by view class (`debug.layers`'
`top_classes`, cleared before the row and read after it), and each frame as [interval ms, main ms, layout calls,
window passes]. Three more scenarios run under the load once it is mature, after `stress_still`:

  stress_events_no_move    one round of the flick's events sent at the list's top, upward: the same events through the
                           same path, the list never moves. What the events cost when no row is realized.
  stress_flick_sampled     one round of the flick with a `sample` of the app over it
  stress_still_sampled     the load alone, no scroll event, with a `sample` of the app over it

A view class laid out as often per second with no scroll event as under the flick is laid out by the load, not by the
tick. A sampled row's times are not for comparison: `sample` stops the app once a millisecond.
"""

from __future__ import annotations

import importlib.util, json, os, signal, subprocess, time

HERE = os.path.dirname(os.path.abspath(__file__))
OFF = (820, 400)  # window points from the top left: right of the sidebar's list at the lane's POINT height, over no row


def sibling(name: str):
    spec = importlib.util.spec_from_file_location(f"large_session_lane_{name}", os.path.join(HERE, f"large_session_lane_{name}.py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def by_eighth(times: list, pct) -> list:
    """The medians of an event list's eight equal parts, in order (pure): a cost at one end of the travel shows."""
    part = max(1, len(times) // 8)
    return [pct(times[i:i + part], .5) for i in range(0, len(times), part)][:8]


def brief(row: dict) -> dict:
    """What a line of the log says of a measured row (pure)."""
    return {key: row.get(key) for key in ("events", "event_ms_p50", "event_ms_p95", "frames", "expected_frames", "dropped_pct",
                                          "frame_p95_ms", "main_ms_per_frame", "main_p95_ms", "stalls", "stall_ms", "error")}


class Tap:
    """`arm` as the scroll-frames lane's `measured` sees it, with the `debug.frames` stop reply kept: the reply holds
    the layout counts of the window, which `measured`'s row drops. No call is added: the measured window is the lane's."""

    def __init__(self, arm):
        self.arm, self.frames = arm, {}

    def __getattr__(self, name):
        return getattr(self.arm, name)

    def call(self, method, params=None, **more):
        reply = self.arm.call(method, params, **more)
        if method == "debug.frames" and (params or {}).get("action") == "stop":
            self.frames = reply if isinstance(reply, dict) else {}
        return reply


def laid_out(row: dict, stats: dict, classes, pct) -> None:
    """What was laid out in a measured row's window, from its `debug.frames` stop reply and the layout calls by view
    class (pure). A count the app did not give stays None: never a zero."""
    for key in ("view_layouts", "view_layouts_max", "window_layouts", "window_passes", "window_passes_no_slot"):
        row[key] = stats.get(key)
    roles = stats.get("window_passes")
    if isinstance(roles, dict):  # by window role; absent in an app without the bench hooks: None, not zero
        row["hover_card_passes"] = sum(int(v.get("passes") or 0) for k, v in roles.items() if str(k).startswith("HoverCard") and isinstance(v, dict))
    views = [v for v in stats.get("view_layouts_per_frame") or [] if isinstance(v, (int, float))]
    passes = [v for v in stats.get("window_layouts_per_frame") or [] if isinstance(v, (int, float))]
    total, windows, events = stats.get("view_layouts"), stats.get("window_layouts"), row.get("events") or 0
    seconds = (row.get("duration_ms") or 0) / 1000
    if isinstance(total, (int, float)):
        row["view_layouts_per_event"] = round(total / events, 2) if events else None
        row["view_layouts_per_window_pass"] = round(total / windows, 2) if windows else None
        row["view_layouts_per_s"] = round(total / seconds, 1) if seconds else None
    if views:
        row["view_layouts_per_frame_p50"], row["view_layouts_per_frame_p95"] = pct(views, .5), pct(views, .95)
        row["frames_with_no_layout"] = sum(1 for v in views if not v)
    if isinstance(classes, dict):
        # Counted from just before the row to just after it: a little more than the frame probe's window (its own
        # start and stop calls and the stall journal's read are inside), so the sum can pass `view_layouts`.
        row["layout_classes"] = classes
        row["layout_classes_per_s"] = {name: round(count / seconds, 1) for name, count in classes.items()} if seconds else None
    else:
        row["layout_classes"] = str(classes)[:200]
    frames = row.get("per_frame") or []
    row["frames_detail"] = [[f[0], f[1], views[i] if i < len(views) else None, passes[i] if i < len(passes) else None]
                            for i, f in enumerate(frames)]


def run(arm) -> dict:
    lane, pins = sibling("scroll_frames"), sibling("scroll_pins")
    tap = Tap(arm)
    out: dict = {"steps": {}, "order": []}
    folder = os.path.join(arm.out, "scroll-after")
    os.makedirs(folder, exist_ok=True)
    pid = getattr(getattr(arm.bench, "process", None), "pid", None)

    def keep(name, row):
        row.pop("per_frame", None)
        out["steps"][name] = row
        out["order"].append(name)
        arm.say(f"scroll_after {name}: {json.dumps(brief(row))} by eighth {row.get('event_ms_p50_by_eighth')} "
                f"counts {json.dumps(row.get('all_counts'))[:300]}")
        arm.say(f"scroll_after {name}: laid out {row.get('view_layouts')} views in {row.get('window_layouts')} window passes "
                f"({row.get('view_layouts_per_event')} an event, {row.get('view_layouts_per_s')} a second, most in a frame "
                f"{row.get('view_layouts_max')}), hover card passes {row.get('hover_card_passes')} "
                f"(shown before {(row.get('hover_card_before') or {}).get('card_showing')}, after "
                f"{(row.get('hover_card_after') or {}).get('card_showing')}), by class {json.dumps(row.get('layout_classes'))[:400]}")
        with open(os.path.join(arm.out, "scroll-after.json"), "w") as handle:  # each step as it ends: a run cut short keeps them
            json.dump(out, handle, indent=1)
        return row

    def card() -> dict:
        """The hover cards now (`debug.hover_cards`): the fields that say whether a card is shown or on its way."""
        report = arm.call("debug.hover_cards", timeout=60) or {}
        return {key: str(report.get(key))[:80] for key in ("phase", "card_showing", "shown_target", "last_hit", "quiet")}

    def pointer_off() -> dict:
        """The hover cards' pointer off the rows, and a shown card closed as an app action closes one. The pointer's
        event goes to a point right of the list (`hover`: the list gets its exit and hands the hover cards that
        point), so a later rest opens no card and a tick has none to re-target."""
        reply = arm.call("debug.mouse", {"action": "hover", "x": OFF[0], "y": OFF[1]}, timeout=60) or {}
        arm.call("debug.mouse", {"action": "leave"}, timeout=60)
        closed = arm.call("debug.hover_cards", {"dismiss": True}, timeout=60) or {}
        time.sleep(1.0)  # the card's own way out
        return {"crossings": reply.get("crossings"), "error": reply.get("error") or closed.get("error"), "card": card()}

    def pointer_on() -> dict:
        """The pointer back over the rows at the lane's POINT, and the card's own delay: a card is shown."""
        reply = arm.call("debug.mouse", {"action": "hover", "x": lane.POINT[0], "y": lane.POINT[1]}, timeout=60) or {}
        time.sleep(3.0)  # the hover card's delay, and its way in
        return {"crossings": reply.get("crossings"), "error": reply.get("error"), "card": card()}

    def measure(name, body, points=None, sample=False):
        """One row of the lane's `measured` over `body(times, delivered)`, with what was laid out in its window.
        `sample`: a `sample` of the app over the body alone (it is interrupted as the body ends, and writes its report
        then). Returns the row and the body's event times."""
        sampler, path = None, os.path.join(folder, f"sample-{name}.txt")
        if sample and pid:
            sampler = subprocess.Popen(["/usr/bin/sample", str(pid), "120", "1", "-mayDie", "-file", path],
                                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            time.sleep(1.0)  # sample attaches
        kept: list = []

        def wrapped(times, delivered):
            try:
                body(times, delivered)
            finally:
                kept.extend(times)
                if sampler is not None and sampler.poll() is None:
                    sampler.send_signal(signal.SIGINT)  # the sampler this lane started: the body's end is the sample's
        tap.frames = {}
        shown = card()
        cleared = arm.call("debug.layers", {"reset_layout_passes": True})
        row = lane.measured(tap, name, wrapped, points)
        row["hover_card_before"], row["hover_card_after"] = shown, card()
        if cleared.get("error"):
            classes = cleared["error"]
        else:
            passes = (arm.call("debug.layers") or {}).get("layout_passes") or {}
            classes = {str(c.get("view_class")): int(lane.number(c.get("passes")) or 0)
                       for c in passes.get("top_classes") or [] if isinstance(c, dict)}
        laid_out(row, tap.frames, classes, lane.pct)
        if sampler is not None:
            try:
                sampler.wait(timeout=180)  # it writes its report: nothing else is measured meanwhile
            except subprocess.TimeoutExpired:
                sampler.terminate()  # the sampler this lane started
            row["sample"] = f"scroll-after/sample-{name}.txt" if os.path.exists(path) else "no file"
        return row, kept

    def flick_step(name, sample=False):
        lane.to_top(arm)
        before = pins.others(arm)
        row, kept = measure(name, lambda times, delivered: lane.flick(times, delivered, arm, rounds=1),
                            2 * lane.FLICK[0] * lane.FLICK[1], sample)
        everything = arm.call("debug.sidebar_perf", {"reset": False}) or {}
        row["all_counts"] = {k: v for k, v in everything.items() if isinstance(v, (int, float)) and not isinstance(v, bool) and v}
        half = len(kept) // 2
        row["event_ms_p50_by_eighth"] = by_eighth(kept, lane.pct)
        row["down_event_ms_p50"], row["up_event_ms_p50"] = lane.pct(kept[:half], .5), lane.pct(kept[half:], .5)
        row["list_before"] = before
        return keep(name, row)

    def pin(refs) -> list:
        return [ref for ref in refs if not arm.act("palette.toggleWorkspacePin", target=f"workspace:{ref}", focus=False).get("error")]

    arm.ensure_targets("scroll_after")
    # A freshly seeded list does not scroll for its first seconds (the scroll-frames lane's precheck): wait, bounded.
    began, tries = time.monotonic(), 0
    while True:
        lane.to_top(arm)
        arm.call("debug.sidebar_perf", {"reset": True})
        lane.gesture(arm, 30, -lane.FLICK[1], [], set())
        moves = lane.number((arm.call("debug.sidebar_perf", {"reset": False}) or {}).get("scroll_realizes"))
        tries += 1
        if moves or time.monotonic() - began > 60:
            break
        time.sleep(3.0)
    out["moves_the_list"] = {"moves": moves, "tries": tries, "seconds": round(time.monotonic() - began, 1)}

    flick_step("fresh")

    if arm.report["agents"].get("chats"):
        # The lane's load runs 300 s; this one has three more scenarios in it. Each row says whether the turns still ran.
        load = lane.Load(arm, 480)
        try:
            time.sleep(4)  # the first turns have started

            def stressed(name, body, sample=False):
                lane.to_top(arm)
                row, _ = measure(name, body, sample=sample)
                row["turns_still_running"] = load.driver.poll() is None if load.driver else None
                return keep(name, row)

            def no_move(times, delivered):  # at the top, upward: the scroll view clamps, the list stays
                lane.gesture(arm, 2 * lane.FLICK[0], lane.FLICK[1], times, delivered)

            for name, body in (("stress_wheel_fling", lane.wheel_fling), ("stress_wheel_fling_pointer", lane.wheel_fling_pointer),
                               ("stress_flick", lane.flick), ("stress_slow", lane.slow), ("stress_burst", lane.burst),
                               ("stress_still", lane.still)):
                stressed(name, lambda times, delivered, body=body: body(times, delivered, arm))
            still = [stressed("stress_events_no_move", no_move)]
            stressed("stress_flick_sampled", lambda times, delivered: lane.flick(times, delivered, arm, rounds=1), sample=True)
            still.append(stressed("stress_still_sampled", lambda times, delivered: lane.still(times, delivered, arm), sample=True))
            for row in still:  # the list staying still is what these two are for, not a failure of them
                if str(row.get("error") or "").startswith("the list's clip view never moved"):
                    row["note"] = row.pop("error")

            def again():
                lane.to_top(arm)
                keep(lane.FILMED, lane.measured(arm, lane.FILMED, lambda times, delivered: lane.wheel_fling(times, delivered, arm)))
            movie = lane.filmed(arm, lane.FILMED, again)
            if lane.FILMED in out["steps"]:
                out["steps"][lane.FILMED]["movie"] = {k: movie.get(k) for k in ("capturing", "written", "frames", "start_error", "stop_error", "error")}
        finally:
            out["load"] = load.end()
    else:
        out["load"] = "no mock chat in this arm: no stressed block"
    flick_step("after_load")
    out["pointer_off"] = pointer_off()
    flick_step("after_load_card_closed")
    flick_step("after_load_sampled", sample=True)

    arm.ensure_targets("scroll_after collapsed")
    folded = arm.act("workspaceGroup.collapseAll", focus=True)
    if folded.get("error"):
        out["fold"] = f"workspaceGroup.collapseAll: {str(folded['error'])[:200]}"
    else:
        time.sleep(1)
        lane.to_top(arm)
        keep("collapsed_flick", measure("collapsed_flick", lambda times, delivered: lane.flick(times, delivered, arm, rounds=1))[0])
        arm.act("workspaceGroup.expandAll", focus=True)
        time.sleep(1)
    flick_step("after_fold")
    flick_step("after_fold_sampled", sample=True)

    pinned = pin([r for r in arm.created if r not in (arm.bench_ws, arm.far_ws)][:5])
    out["pinned"] = len(pinned)
    if pinned:
        time.sleep(1)
        flick_step("pinned")
        flick_step("pinned_sampled", sample=True)
        pin(pinned)  # the toggle: unpins
        time.sleep(1)
    flick_step("unpinned")
    time.sleep(20)
    flick_step("unpinned_rested")
    lane.to_top(arm)
    out["pointer_on"] = pointer_on()
    flick_step("card_open")
    out["pointer_off_at_end"] = pointer_off()

    lane.to_top(arm)
    arm.ensure_targets("the end of scroll_after")
    with open(os.path.join(arm.out, "scroll-after.json"), "w") as handle:
        json.dump(out, handle, indent=1)
    return {"pinned": out.get("pinned"), "steps": {name: brief(out["steps"][name]) for name in out["order"]}}
