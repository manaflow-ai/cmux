"""The scroll-checks lane: the sidebar's behaviours around a scroll, checked in the running app and pictured, so two
builds can be compared row by row and picture by picture (`--scroll-only --only-lanes scroll_checks`). It is not a
measurement: no number here is a time.

Each check drives the app through its debug verbs (nothing is posted system-wide, the app is not fronted), reads the
list back (`debug.sidebar_rows`: every row's frame, its view's frame, hover, selection) and writes a still
(`debug.window_snapshot`) to `<arm out>/scroll-checks/`. A check that could not run says why (`error`); one that ran
and found the list wrong says what (`problems`). The whole result is `<arm out>/scroll-checks.json`.

  scroll_rows_line_up      wheel flings down, a reversal, back to the top: every row in the realized range has a view
                           at the row's frame, shown, no two rows on one view
  hover_at_rest            the pointer over a row: that row and no other is hovered
  hover_after_scroll       the pointer resting while rows pass under it: at rest the hovered row is the one under
                           the pointer, and the hover card's machine is read
  pointer_leaves           the pointer off the window: no row hovered
  click_selects            a click on a row selects it
  next_workspace           `nextWorkspace` (the shortcut's action) moves the selection, and the selected row has a view
  context_menu             the titles a right-click on a row opens
  drag_reorders            a row dragged two rows down moves in the order
  pins_and_folds           five workspaces pinned, every group folded and unfolded: the list after each, scrolled
  density                  compact, comfortable, expanded: row height follows, views sit at their rows
  light_and_dark           `appearance.mode.light` / `.dark`: a still of each
  recording                a wheel fling recorded frame by frame (`debug.window_record`)
"""

from __future__ import annotations

import json, os, time

POINT = (120, 400)  # window points from the top left: over the sidebar's list


def wheel(arm, dy, count=1, pause=1 / 60, pointer=False):
    """`count` wheel events of `dy` points (no phase: AppKit scrolls each on the main thread, inside the call)."""
    for _ in range(count):
        if pointer:
            arm.call("debug.mouse", {"action": "hover", "x": POINT[0], "y": POINT[1]}, timeout=60)
        arm.call("debug.mouse", {"action": "scroll", "x": POINT[0], "y": POINT[1], "dy": dy}, timeout=60)
        time.sleep(pause)


def to_top(arm):
    wheel(arm, 100000, 3)
    time.sleep(0.6)


def window(arm) -> dict:
    windows = (arm.call("debug.sidebar_rows", timeout=180) or {}).get("windows") or []
    return windows[0] if windows and isinstance(windows[0], dict) else {}


def workspace_rows(report: dict) -> list:
    return [r for r in report.get("rows") or [] if isinstance(r, dict) and str(r.get("key", "")).startswith("workspace(")]


def box(row: dict, key="window_frame"):
    frame = row.get(key)
    return frame if isinstance(frame, dict) and all(k in frame for k in ("x", "y", "width", "height")) else None


def lined_up(report: dict) -> dict:
    """Of the rows that have a view: is each view at its row's frame and shown, and is the run of rows between the
    first and the last of them unbroken (pure)."""
    rows = [r for r in report.get("rows") or [] if isinstance(r, dict) and box(r, "frame")]
    with_view = [r for r in rows if box(r, "view_frame") and r.get("in_list")]
    problems = []
    for row in with_view:
        frame, view = box(row, "frame"), box(row, "view_frame")
        if row.get("suppressed"):
            continue
        if abs(frame["y"] - view["y"]) > 0.6 or abs(frame["height"] - view["height"]) > 0.6:
            problems.append(f"{str(row.get('key'))[:40]}: row at y {frame['y']:.1f} h {frame['height']:.1f}, "
                            f"its view at y {view['y']:.1f} h {view['height']:.1f}")
        alpha = row.get("view_alpha")
        if isinstance(alpha, (int, float)) and alpha < 0.99:
            problems.append(f"{str(row.get('key'))[:40]}: view alpha {alpha}")
    if with_view:
        top = min(box(r, "frame")["y"] for r in with_view)
        bottom = max(box(r, "frame")["y"] for r in with_view)
        missing = [r for r in rows if top < box(r, "frame")["y"] < bottom and not box(r, "view_frame") and box(r, "frame")["height"] > 0]
        problems += [f"{str(r.get('key'))[:40]}: no view, between rows that have one" for r in missing[:8]]
    return {"rows": len(rows), "with_view": len(with_view), "problems": problems[:12], "problem_count": len(problems)}


def under_point(report: dict, y: float):
    """The workspace row whose window frame holds window y (pure)."""
    for row in workspace_rows(report):
        frame = box(row)
        if frame and row.get("in_list") and frame["y"] <= y < frame["y"] + frame["height"]:
            return row
    return None


def hovered(report: dict) -> list:
    return [str(r.get("key")) for r in report.get("rows") or [] if isinstance(r, dict) and r.get("hovered")]


def selected(report: dict) -> list:
    return [str(r.get("key")) for r in report.get("rows") or [] if isinstance(r, dict) and r.get("selected")]


def run(arm) -> dict:
    out: dict = {"checks": {}, "stills": []}
    folder = os.path.join(arm.out, "scroll-checks")
    os.makedirs(folder, exist_ok=True)
    checks = out["checks"]

    def still(name):
        path = os.path.join(folder, f"{name}.png")
        reply = arm.call("debug.window_snapshot", {"path": path}, timeout=120)
        if os.path.exists(path):
            out["stills"].append(f"{name}.png")
        return None if os.path.exists(path) else str(reply.get("error") or reply)[:160]

    def check(name, body):
        began = time.monotonic()
        try:
            result = body() or {}
        except Exception as failure:  # noqa: BLE001  one check's failure must not lose the others
            result = {"error": f"{type(failure).__name__}: {failure}"[:300]}
        result["seconds"] = round(time.monotonic() - began, 1)
        result["ok"] = not result.get("error") and not result.get("problems")
        checks[name] = result
        arm.say(f"scroll_checks {name}: {'ok' if result['ok'] else 'NOT OK'} "
                f"{json.dumps({k: v for k, v in result.items() if k not in ('ok', 'seconds')})[:420]}")

    arm.ensure_targets("scroll_checks")
    to_top(arm)
    still("00-top")

    def scroll_rows_line_up():
        seen = {}
        wheel(arm, -300, 40)
        time.sleep(0.4)
        seen["after_a_fling_down"] = lined_up(window(arm))
        still("01-after-a-fling-down")
        wheel(arm, 300, 12)
        wheel(arm, -300, 12)
        wheel(arm, 37, 30)  # slow, back up: rows hand their views over one by one
        time.sleep(0.4)
        seen["after_reversals"] = lined_up(window(arm))
        still("02-after-reversals")
        wheel(arm, -4000, 6)  # jumps past the rows kept: every row in range is new
        time.sleep(0.4)
        seen["after_jumps"] = lined_up(window(arm))
        still("03-after-jumps")
        to_top(arm)
        seen["back_at_the_top"] = lined_up(window(arm))
        problems = [f"{when}: {p}" for when, row in seen.items() for p in row["problems"]]
        empty = [when for when, row in seen.items() if not row["with_view"]]
        return {"states": {k: {"rows": v["rows"], "with_view": v["with_view"], "problem_count": v["problem_count"]} for k, v in seen.items()},
                "problems": problems + [f"{when}: no row has a view" for when in empty]}

    check("scroll_rows_line_up", scroll_rows_line_up)

    def hover_at_rest():
        wheel(arm, -300, 10)
        time.sleep(0.4)
        reply = arm.call("debug.mouse", {"action": "hover", "x": POINT[0], "y": POINT[1]}, timeout=60)
        time.sleep(0.3)
        report = window(arm)
        want, got = under_point(report, POINT[1]), hovered(report)
        still("04-hover-at-rest")
        problems = []
        if not want:
            return {"error": f"no workspace row under {POINT}"}
        if got != [str(want.get("key"))]:
            problems.append(f"under the pointer: {str(want.get('key'))[:50]}; hovered: {[k[:50] for k in got]}")
        return {"hovered": got, "delivered": reply.get("delivered"), "problems": problems}

    check("hover_at_rest", hover_at_rest)

    def hover_after_scroll():
        before = hovered(window(arm))
        wheel(arm, -90, 20, pointer=True)
        time.sleep(0.5)  # the rows rest; the hover cards hear the pointer
        report = window(arm)
        want, got = under_point(report, POINT[1]), hovered(report)
        still("05-hover-after-scroll")
        time.sleep(1.5)  # a hover card's own delay
        cards = arm.call("debug.hover_cards", timeout=60)
        still("06-hover-card-time")
        problems = []
        if not want:
            return {"error": f"no workspace row under {POINT} after the scroll"}
        if got != [str(want.get("key"))]:
            problems.append(f"under the pointer: {str(want.get('key'))[:50]}; hovered: {[k[:50] for k in got]}")
        if before and got == before:
            problems.append("the hovered row did not change though rows passed under the pointer")
        return {"hovered_before": before, "hovered": got, "hover_cards": {k: str(v)[:120] for k, v in (cards or {}).items()}, "problems": problems}

    check("hover_after_scroll", hover_after_scroll)

    def pointer_leaves():
        arm.call("debug.mouse", {"action": "leave"}, timeout=60)
        time.sleep(0.3)
        got = hovered(window(arm))
        return {"hovered": got, "problems": [f"still hovered after the pointer left: {got}"] if got else []}

    check("pointer_leaves", pointer_leaves)

    def click_selects():
        report = window(arm)
        row = under_point(report, POINT[1] + 70) or under_point(report, POINT[1])
        if not row:
            return {"error": "no workspace row to click"}
        frame = box(row)
        was = selected(report)
        arm.call("debug.mouse", {"action": "click", "x": frame["x"] + frame["width"] / 2, "y": frame["y"] + frame["height"] / 2}, timeout=60)
        time.sleep(1.0)
        now = selected(window(arm))
        still("07-after-a-click")
        return {"clicked": str(row.get("key"))[:60], "selected_before": was, "selected": now,
                "problems": [] if now == [str(row.get("key"))] else [f"clicked {str(row.get('key'))[:50]}, selected {now}"]}

    check("click_selects", click_selects)

    def next_workspace():
        was = selected(window(arm))
        reply = arm.act("nextWorkspace")
        time.sleep(1.0)
        report = window(arm)
        now = selected(report)
        row = next((r for r in workspace_rows(report) if r.get("selected")), None)
        problems = []
        if reply.get("error"):
            return {"error": f"nextWorkspace: {str(reply['error'])[:200]}"}
        if now == was:
            problems.append(f"the selection did not move from {was}")
        if row is not None and not box(row, "view_frame"):
            problems.append("the selected row has no view (the list did not show it)")
        still("08-after-next-workspace")
        return {"selected_before": was, "selected": now, "problems": problems}

    check("next_workspace", next_workspace)

    def context_menu():
        report = window(arm)
        row = under_point(report, POINT[1])
        if not row:
            return {"error": "no workspace row under the point"}
        frame = box(row)
        menu = arm.call("debug.sidebar_rows", {"menu_x": frame["x"] + frame["width"] / 2, "menu_y": frame["y"] + frame["height"] / 2}, timeout=120)
        titles = menu.get("menu") or []
        return {"row": str(row.get("key"))[:60], "titles": titles, "submenus": sorted((menu.get("submenus") or {}).keys()),
                "problems": [] if titles else ["a right-click on the row opens no menu"]}

    check("context_menu", context_menu)

    def drag_reorders():
        report = window(arm)
        rows = [r for r in workspace_rows(report) if r.get("in_list") and box(r) and box(r, "view_frame") and POINT[1] - 60 <= box(r)["y"] <= POINT[1] + 200]
        rows.sort(key=lambda r: box(r)["y"])
        loose = [r for r in rows if r.get("group") == rows[0].get("group")] if rows else []
        if len(loose) < 4:
            return {"error": f"under four rows of one group near the point ({len(loose)})"}
        mover, target = loose[0], loose[2]
        a, b = box(mover), box(target)
        order_before = [str(r.get("key")) for r in loose]
        arm.call("debug.mouse", {"action": "drag", "x": a["x"] + a["width"] / 2, "y": a["y"] + a["height"] / 2,
                                 "to_x": b["x"] + b["width"] / 2, "to_y": b["y"] + b["height"] * 0.85, "steps": 24}, timeout=120)
        time.sleep(1.5)
        after = window(arm)
        still("09-after-a-drag")
        placed = sorted((r for r in workspace_rows(after) if str(r.get("key")) in order_before and box(r)), key=lambda r: box(r)["y"])
        order_after = [str(r.get("key")) for r in placed]
        state = lined_up(after)
        problems = [f"after the drag: {p}" for p in state["problems"]]
        if order_after == order_before:
            problems.append("the dragged row did not move in the order")
        return {"moved": str(mover.get("key"))[:60], "order_before": [k[:40] for k in order_before], "order_after": [k[:40] for k in order_after],
                "dragging_after": after.get("dragging"), "problems": problems}

    check("drag_reorders", drag_reorders)

    def pins_and_folds():
        seen, problems = {}, []
        pinned = []
        for ref in [r for r in arm.created if r not in (arm.bench_ws, arm.far_ws)][:5]:
            if not arm.act("palette.toggleWorkspacePin", target=f"workspace:{ref}", focus=False).get("error"):
                pinned.append(ref)
        time.sleep(1.0)
        to_top(arm)
        still("10-pinned-top")
        wheel(arm, -300, 20)
        time.sleep(0.4)
        report = window(arm)
        seen["pinned_scrolled"] = lined_up(report)
        sections = [s.get("title") for s in report.get("sections") or [] if isinstance(s, dict)]
        still("11-pinned-scrolled")
        for ref in pinned:
            arm.act("palette.toggleWorkspacePin", target=f"workspace:{ref}", focus=False)
        folded = arm.act("workspaceGroup.collapseAll", focus=True)
        time.sleep(1.0)
        to_top(arm)
        report = window(arm)
        seen["folded"] = lined_up(report)
        still("12-groups-folded")
        wheel(arm, -300, 10)
        time.sleep(0.4)
        seen["folded_scrolled"] = lined_up(window(arm))
        arm.act("workspaceGroup.expandAll", focus=True)
        time.sleep(1.0)
        to_top(arm)
        seen["unfolded"] = lined_up(window(arm))
        still("13-groups-unfolded")
        problems += [f"{when}: {p}" for when, row in seen.items() for p in row["problems"]]
        if not pinned:
            problems.append("no workspace could be pinned")
        if folded.get("error"):
            problems.append(f"collapseAll: {str(folded['error'])[:120]}")
        return {"pinned": len(pinned), "sections_while_pinned": sections,
                "states": {k: {"rows": v["rows"], "with_view": v["with_view"], "problem_count": v["problem_count"]} for k, v in seen.items()},
                "problems": problems}

    check("pins_and_folds", pins_and_folds)

    def density():
        heights, problems = {}, []
        for name in ("comfortable", "expanded", "compact"):
            reply = arm.act(f"sidebar.density.{name}", focus=False)
            if reply.get("error"):
                problems.append(f"sidebar.density.{name}: {str(reply['error'])[:120]}")
                continue
            time.sleep(1.2)
            wheel(arm, -300, 8)
            time.sleep(0.4)
            report = window(arm)
            state = lined_up(report)
            tall = sorted(box(r, "frame")["height"] for r in workspace_rows(report) if box(r, "view_frame") and box(r, "frame"))
            heights[name] = tall[len(tall) // 2] if tall else None
            problems += [f"{name}: {p}" for p in state["problems"]]
            still(f"14-density-{name}")
            to_top(arm)
        if len({h for h in heights.values() if h is not None}) < 2:
            problems.append(f"the row height did not follow the density: {heights}")
        return {"median_row_height": heights, "problems": problems}

    check("density", density)

    def light_and_dark():
        problems = []
        for mode in ("light", "dark"):
            reply = arm.act(f"appearance.mode.{mode}", focus=False)
            if reply.get("error"):
                problems.append(f"appearance.mode.{mode}: {str(reply['error'])[:120]}")
                continue
            time.sleep(1.5)
            still(f"15-{mode}-top")
            wheel(arm, -300, 20)
            time.sleep(0.4)
            state = lined_up(window(arm))
            problems += [f"{mode}: {p}" for p in state["problems"]]
            arm.call("debug.mouse", {"action": "hover", "x": POINT[0], "y": POINT[1]}, timeout=60)
            time.sleep(0.3)
            still(f"16-{mode}-scrolled-hover")
            arm.call("debug.mouse", {"action": "leave"}, timeout=60)
            to_top(arm)
        arm.act("appearance.mode.system", focus=False)
        return {"problems": problems}

    check("light_and_dark", light_and_dark)

    def recording():
        frames = os.path.join(folder, "fling")
        os.makedirs(frames, exist_ok=True)
        started = arm.call("debug.window_record", {"dir": frames, "seconds": 8}, timeout=60)
        if started.get("error"):
            return {"error": f"debug.window_record: {str(started['error'])[:200]}"}
        began = time.monotonic()
        for dy in (-60, -120, -240, -400, -400, -400, -300, -200, -120, -60, -30) * 4 + (60, 120, 240, 400, 400, 400, 300, 200, 120, 60, 30) * 4:
            wheel(arm, dy, 1, pointer=True)
            if time.monotonic() - began > 7.5:
                break
        time.sleep(max(0.0, 9.0 - (time.monotonic() - began)))
        arm.call("debug.mouse", {"action": "leave"}, timeout=60)
        made = len([n for n in os.listdir(frames) if n.endswith(".jpg")])
        return {"frames": made, "dir": "scroll-checks/fling", "problems": [] if made else ["the recording wrote no frame"]}

    check("recording", recording)

    to_top(arm)
    arm.ensure_targets("the end of scroll_checks")
    out["ok"] = all(row.get("ok") for row in checks.values())
    out["not_ok"] = sorted(name for name, row in checks.items() if not row.get("ok"))
    with open(os.path.join(arm.out, "scroll-checks.json"), "w") as handle:
        json.dump(out, handle, indent=1)
    arm.say(f"scroll_checks: {len(checks) - len(out['not_ok'])} of {len(checks)} ok; not ok: {out['not_ok']}; stills {len(out['stills'])}")
    return out
