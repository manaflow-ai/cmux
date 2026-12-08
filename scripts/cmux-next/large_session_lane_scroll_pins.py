"""The scroll-pins lane: what pinned workspaces cost a scroll, looked at from several sides in one session
(`--scroll-only --only-lanes scroll_pins`). The scroll-frames lane's `pinned_flick` drops ten times the refreshes of
the same flick unpinned, with no load; this lane says where the time goes. It is a probe, not a gate.

Every step is the same flick (wheel events with no phase, 60 a second, down the list and back), with the time each
event's call took (AppKit scrolls a wheel event on the main thread, inside the call), the sidebar's own counters, and
for two of them a `sample` of the app (`<arm out>/scroll-pins/sample-<step>.txt`, symbolicated afterwards with the
app's symbol map):

  unpinned_before   nothing pinned (sampled)
  pinned            five workspaces pinned, one second after the last pin, as `pinned_flick` (sampled)
  pinned_rested     the same after fifteen more seconds: a cost that fades is the pin settling, not the pinned state
  pinned_far        from 30,000 pt down the list, a short flick that never comes near the pinned rows
  unpinned_after    the five unpinned again
  one_pinned        one workspace pinned

The whole result is `<arm out>/scroll-pins.json`.
"""

from __future__ import annotations

import json, os, subprocess, time

POINT = (120, 400)
EVENT_HZ = 60.0


def events(arm, count: int, dy: float, times: list) -> None:
    for _ in range(count):
        began = time.perf_counter()
        arm.call("debug.mouse", {"action": "scroll", "x": POINT[0], "y": POINT[1], "dy": dy}, timeout=60)
        took = time.perf_counter() - began
        times.append(round(took * 1000, 2))
        rest = 1 / EVENT_HZ - took
        if rest > 0:
            time.sleep(rest)


def to_top(arm) -> None:
    for _ in range(3):
        arm.call("debug.mouse", {"action": "scroll", "x": POINT[0], "y": POINT[1], "dy": 100000}, timeout=60)
    time.sleep(1.0)


def pct(values: list, p: float):
    if not values:
        return None
    ordered = sorted(values)
    return ordered[min(len(ordered) - 1, int(p * len(ordered)))]


def summary(times: list) -> dict:
    """An event list's median, p95, mean and the medians of its eight equal parts in order (pure): a cost that sits
    at one end of the travel shows in the parts."""
    part = max(1, len(times) // 8)
    return {"events": len(times), "event_ms_p50": pct(times, .5), "event_ms_p95": pct(times, .95), "event_ms_max": pct(times, 1),
            "event_ms_mean": round(sum(times) / len(times), 2) if times else None,
            "event_ms_p50_by_eighth": [pct(times[i:i + part], .5) for i in range(0, len(times), part)][:8]}


def others(arm) -> dict:
    """The rows that are not workspace rows (blocks, headers), each with whether it has a view, and how many views the
    list holds: a block that keeps a view far from its place shows here."""
    windows = (arm.call("debug.sidebar_rows", timeout=180) or {}).get("windows") or []
    rows = (windows[0].get("rows") if windows and isinstance(windows[0], dict) else None) or []
    out = []
    for row in rows:
        key = str(row.get("key", ""))
        if key.startswith("workspace(") or not isinstance(row, dict):
            continue
        frame, shown = row.get("frame") or {}, row.get("window_frame") or {}
        out.append({"key": key[:70], "y": frame.get("y"), "height": frame.get("height"), "window_y": shown.get("y"),
                    "has_view": isinstance(row.get("view_frame"), dict), "in_list": row.get("in_list")})
    views = sum(1 for row in rows if isinstance(row, dict) and isinstance(row.get("view_frame"), dict))
    return {"rows": len(rows), "with_view": views, "selected": [str(r.get("key"))[:60] for r in rows if isinstance(r, dict) and r.get("selected")][:3],
            "not_workspace_rows": out[:40], "not_workspace_rows_with_view": sum(1 for row in out if row["has_view"])}


def run(arm) -> dict:
    out: dict = {"steps": {}}
    folder = os.path.join(arm.out, "scroll-pins")
    os.makedirs(folder, exist_ok=True)
    process = getattr(arm.bench, "process", None)
    pid = getattr(process, "pid", None)

    def step(name, count=240, dy=180.0, sample=False, lead=None):
        to_top(arm)
        if lead:
            lead()
        row: dict = {"list_before": others(arm)}
        sampler = None
        if sample and pid:
            path = os.path.join(folder, f"sample-{name}.txt")
            seconds = int(2 * count / EVENT_HZ * 2.5) + 2
            sampler = subprocess.Popen(["/usr/bin/sample", str(pid), str(seconds), "1", "-mayDie", "-file", path],
                                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            time.sleep(1.0)  # sample attaches
        arm.call("debug.sidebar_perf", {"reset": True})
        arm.call("debug.frames", {"action": "start"})
        times: list = []
        began = time.monotonic()
        events(arm, count, -dy, times)
        row["list_at_the_turn"] = others(arm) if name in ("pinned", "unpinned_before") else None
        turn = len(times)
        events(arm, count, dy, times)
        row["wall_s"] = round(time.monotonic() - began, 2)
        frames = arm.call("debug.frames", {"action": "stop"}, timeout=120)
        counters = arm.call("debug.sidebar_perf", {"reset": False})
        row.update(summary(times))
        row["down"], row["up"] = summary(times[:turn]), summary(times[turn:])
        row["counts"] = {k: v for k, v in (counters or {}).items() if isinstance(v, (int, float)) and v}
        row["frames"] = {k: v for k, v in (frames or {}).items() if isinstance(v, (int, float, str))}
        if sampler is not None:
            try:
                sampler.wait(timeout=120)
                row["sample"] = f"scroll-pins/sample-{name}.txt" if os.path.exists(os.path.join(folder, f"sample-{name}.txt")) else "no file"
            except subprocess.TimeoutExpired:
                sampler.terminate()  # the sampler this lane started
                row["sample"] = "the sampler did not end"
        out["steps"][name] = row
        arm.say(f"scroll_pins {name}: events {row['events']} ms p50 {row['event_ms_p50']} p95 {row['event_ms_p95']} "
                f"by eighth {row['event_ms_p50_by_eighth']} counts {json.dumps(row['counts'])[:260]}")
        return row

    def pin(refs) -> list:
        done = []
        for ref in refs:
            if not arm.act("palette.toggleWorkspacePin", target=f"workspace:{ref}", focus=False).get("error"):
                done.append(ref)
        return done

    arm.ensure_targets("scroll_pins")
    candidates = [r for r in arm.created if r not in (arm.bench_ws, arm.far_ws)][:5]
    step("unpinned_before", sample=True)
    pinned = pin(candidates)
    out["pinned"] = len(pinned)
    if pinned:
        time.sleep(1)
        step("pinned", sample=True)
        time.sleep(15)
        step("pinned_rested")

        def far():
            for _ in range(160):
                arm.call("debug.mouse", {"action": "scroll", "x": POINT[0], "y": POINT[1], "dy": -180.0}, timeout=60)
            time.sleep(1.0)
        step("pinned_far", count=40, dy=90.0, lead=far)
        pin(pinned)  # the toggle: unpins
        time.sleep(1)
        step("unpinned_after")
        one = pin(candidates[:1])
        time.sleep(1)
        step("one_pinned")
        pin(one)
    to_top(arm)
    arm.ensure_targets("the end of scroll_pins")
    with open(os.path.join(arm.out, "scroll-pins.json"), "w") as handle:
        json.dump(out, handle, indent=1)
    return {"pinned": out.get("pinned"), "steps": {name: {k: row.get(k) for k in ("events", "event_ms_p50", "event_ms_p95", "sample")}
                                                   for name, row in out["steps"].items()}}
