"""The scroll-after lane: which part of the scroll-frames lane's run makes its last flick slow
(`--scroll-only --only-lanes scroll_after`). A probe, not a gate.

`pinned_flick` of the scroll-frames lane drops ten times the refreshes of the same flick unpinned, and each of its
wheel events takes about 15 ms against 1.5 ms. In a fresh app five pinned workspaces cost nothing of the kind (the
scroll-pins lane: 2.5 ms against 2.2 ms). `pinned_flick` is the lane's only flick after its stressed block and after
its collapse and expand of every group, and the lane has no unpinned flick there to set it against. This lane replays
that order with the scroll-frames lane's own functions, and puts the same one-round flick after each part:

  fresh                    before anything
  (the stressed block)     the lane's scenarios under its load, the filmed one included, then the load ended
  after_load               right after the load ended; then the same again with a `sample` of the app
  (collapse and expand)    every group collapsed, the lane's flick over the collapsed list, every group expanded
  after_fold               one second after the expand; then the same sampled
  pinned                   five workspaces pinned, one second after the last pin, as `pinned_flick`; then sampled
  unpinned                 the five unpinned again
  unpinned_rested          the same after twenty more seconds

Each flick is the lane's `measured` row (frames, dropped refreshes, main ms per frame, stalls and their owners), with
every counter of the sidebar that is not zero, the event times' medians by eighth of the travel, and the rows that are
not workspace rows. The samples are `<arm out>/scroll-after/sample-<step>.txt`. The whole result is
`<arm out>/scroll-after.json`.
"""

from __future__ import annotations

import importlib.util, json, os, subprocess, time

HERE = os.path.dirname(os.path.abspath(__file__))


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


def run(arm) -> dict:
    lane, pins = sibling("scroll_frames"), sibling("scroll_pins")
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
        with open(os.path.join(arm.out, "scroll-after.json"), "w") as handle:  # each step as it ends: a run cut short keeps them
            json.dump(out, handle, indent=1)
        return row

    def flick_step(name, sample=False):
        lane.to_top(arm)
        before = pins.others(arm)
        sampler = None
        if sample and pid:
            path = os.path.join(folder, f"sample-{name}.txt")
            sampler = subprocess.Popen(["/usr/bin/sample", str(pid), "22", "1", "-mayDie", "-file", path],
                                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            time.sleep(1.0)  # sample attaches
        kept: list = []

        def body(times, delivered):
            try:
                lane.flick(times, delivered, arm, rounds=1)
            finally:
                kept.extend(times)
        row = lane.measured(arm, name, body, 2 * lane.FLICK[0] * lane.FLICK[1])
        everything = arm.call("debug.sidebar_perf", {"reset": False}) or {}
        row["all_counts"] = {k: v for k, v in everything.items() if isinstance(v, (int, float)) and not isinstance(v, bool) and v}
        half = len(kept) // 2
        row["event_ms_p50_by_eighth"] = by_eighth(kept, lane.pct)
        row["down_event_ms_p50"], row["up_event_ms_p50"] = lane.pct(kept[:half], .5), lane.pct(kept[half:], .5)
        row["list_before"] = before
        if sampler is not None:
            try:
                sampler.wait(timeout=120)
            except subprocess.TimeoutExpired:
                sampler.terminate()  # the sampler this lane started
            row["sample"] = f"scroll-after/sample-{name}.txt" if os.path.exists(os.path.join(folder, f"sample-{name}.txt")) else "no file"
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
        load = lane.Load(arm, 300)
        try:
            time.sleep(4)  # the first turns have started
            for name, body in (("stress_wheel_fling", lane.wheel_fling), ("stress_wheel_fling_pointer", lane.wheel_fling_pointer),
                               ("stress_flick", lane.flick), ("stress_slow", lane.slow), ("stress_burst", lane.burst),
                               ("stress_still", lane.still)):
                lane.to_top(arm)
                row = lane.measured(arm, name, lambda times, delivered, body=body: body(times, delivered, arm))
                row["turns_still_running"] = load.driver.poll() is None if load.driver else None
                keep(name, row)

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
    flick_step("after_load_sampled", sample=True)

    arm.ensure_targets("scroll_after collapsed")
    folded = arm.act("workspaceGroup.collapseAll", focus=True)
    if folded.get("error"):
        out["fold"] = f"workspaceGroup.collapseAll: {str(folded['error'])[:200]}"
    else:
        time.sleep(1)
        lane.to_top(arm)
        keep("collapsed_flick", lane.measured(arm, "collapsed_flick", lambda times, delivered: lane.flick(times, delivered, arm, rounds=1)))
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
    arm.ensure_targets("the end of scroll_after")
    with open(os.path.join(arm.out, "scroll-after.json"), "w") as handle:
        json.dump(out, handle, indent=1)
    return {"pinned": out.get("pinned"), "steps": {name: brief(out["steps"][name]) for name in out["order"]}}
