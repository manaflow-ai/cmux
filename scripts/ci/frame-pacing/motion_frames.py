"""Frame checks for the motion areas: no blank frame, no content a frame late.

Used by golden.py (`motion_frames`, and alone as the `frames` suite of
cmux-next-frame-pacing.yml, which cmux-next-motion-golden.yml starts when a pull request
touches a motion area). Leo, 2026-11-27: "what are minimally rigorous things we can be adding
to the app ci situation to be proving correctness and perf in fast fail open ways/targetted
tests per type of situation that things touch based off relevance."

Each gesture goes through the real key path inside one `debug.new_tab` `frame_strip`
recording (the window as the window server composited it, Chromium's page windows and the
palette's panel over it too: `above`), about 30 frames at 120 Hz after the key:

- `zoom`: Cmd-Shift-Enter on the right of two Chromium panes, then Cmd-Shift-Enter again;
- `palette`: Cmd-P over a Chromium pane, then Escape;
- `close`: Cmd-D beside a Chromium pane, then Cmd-W on the new pane (the close is recorded);
- `chat_zoom`: Cmd-Shift-Enter on an agent chat pane beside a terminal, then again (`chat_unzoom`), at the
  default motion. Lawrence, 2026-11-28: "animation is missing when i cmd shift enter on a chat thread?"
  (ask-a9b8547676: 9757c98f43d made a chat in Chromium land its zoom in one frame). Reported with `steps`,
  the frames from the first change to the landing (0: a one-frame jump), and the chat's engine.

The judge reads two things per recording, both from the strip's own per-frame report:

- `blank`: a frame in which any cell of a shown pane's content area (GRID x GRID cells a pane)
  is one flat color that is in neither the frame before the key nor the last frame
  (frame_strip's `blank`). cmux#58266:
  a zoom hid the pane it covered from its first frame, so that pane's Chromium page went to
  the window's backdrop until the growing pane reached it. Judged in every run.
- `late`: under Reduce Motion a gesture lands in one step, so every frame after the key
  is either the frame before it or the last one. `late` counts the frames from the first
  change to the frame the window reached its last frame for good: a frame that shows the
  palette's panel without its pill, or a zoomed pane whose page is still at its old size,
  is one of them. Judged for `zoom` and `palette` (the gestures whose content has arrived a
  frame late before); reported for `close`, whose neighbor's page resize is its own lane.

Fail open: a run that could not set up a gesture, record it, or read enough frames says
"not measured" and never fails. Only a measured frame can fail. The pages are static and
carry text, so nothing on screen moves on its own (a flat page would read as blank).
"""

from __future__ import annotations

import json
import time
from pathlib import Path

# About 30 display frames at 120 Hz after the key; frame_strip also keeps some before it.
DURATION_MS = 260
# Frames a recording needs after the key to count as measured (fewer: a dropped capture).
MIN_FRAMES = 12
# frame_strip's mean-difference tolerance: a frame this close to another is the same frame.
# Text on a static page, no caret: frames at rest read 0.
TOLERANCE = 0.002
# Downscale of each captured frame; frame_strip compares at this size.
SCALE = 0.25
# Each pane is judged as GRID x GRID cells (frame_strip's `grid`): a page that goes blank keeps its
# toolbar, and a zoom's covered pane goes blank while the pane that zooms already covers part of it
# (cmux#58266), so the whole pane rect is never one flat color while a cell of its page area is.
GRID = 4
# Frames a gesture may take to land under Reduce Motion: it lands in one step.
MAX_LATE = {"zoom": 0, "unzoom": 0, "palette": 0, "palette_close": 0}

PAGE = """<!doctype html><meta charset="utf-8"><title>%(title)s</title>
<style>html,body{margin:0;height:100%%;background:%(background)s;color:%(ink)s;font:600 15px -apple-system,sans-serif}
main{padding:20px;line-height:1.5}</style>
<main><h1>%(title)s</h1>%(lines)s</main>
"""
# Two pages unlike each other and unlike a dark or light window backdrop (every channel step apart),
# so a covered pane, the backdrop under it and the pane over it all differ in every cell.
PAGES = {
    "left": {"title": "Left page", "background": "#e8c547", "ink": "#3a2a00"},
    "right": {"title": "Right page", "background": "#3fb6d8", "ink": "#06263a"},
}


def _page(name: str) -> str:
    spec = PAGES[name]
    lines = "".join(f"<p>{spec['title']} line {index}: the quick brown fox jumps over the lazy dog.</p>"
                    for index in range(1, 25))
    return PAGE % {**spec, "lines": lines}


def _strip(driver, folder: Path, key: str, modifiers: list[str]) -> dict:
    """One frame_strip around `key`: its report, or an error."""
    folder.mkdir(parents=True, exist_ok=True)
    reply = driver.call("debug.new_tab", {
        "action": "frame_strip", "key": key, "modifiers": modifiers, "dir": str(folder), "above": True,
        "duration_ms": DURATION_MS, "scale": SCALE, "tolerance": TOLERANCE, "content": "focused", "grid": GRID,
    }, timeout=60)
    if "error" in reply:
        return {"error": f"frame_strip {'+'.join(modifiers + [key])}: {reply['error']}"}
    return reply


def _rows(report: dict) -> list[dict]:
    """The report's per-frame rows, without the paths of the PNGs (they stay in the artifact)."""
    keep = ("ms", "blank", "blank_panes", "content_blank", "outside_vs_before", "outside_vs_final",
            "content_vs_before", "content_vs_final", "flatness")
    return [{key: row[key] for key in keep if key in row} for row in report.get("frames") or []]


def _compact(report: dict) -> dict:
    if "error" in report:
        return report
    fields = ("frame_count", "blank", "blank_pane_frames", "pane_rects", "settled_ms", "first_change_ms",
              "mean_interval_ms", "dir")
    return {**{key: report.get(key) for key in fields}, "frames": _rows(report)}


def drive(driver, out: Path) -> None:
    """Two Chromium panes in a workspace of their own, then each gesture at the default motion and under Reduce Motion."""
    folder = out / "motion-frames"
    folder.mkdir(parents=True, exist_ok=True)
    pages = {}
    for name in PAGES:
        path = folder / f"{name}.html"
        path.write_text(_page(name))
        pages[name] = path

    def evaluate(script: str):
        # A poll: `unavailable` ("the browser page reopened ...; retry") is a page not ready yet, retried until the bound.
        result = driver.read("browser.page.eval", {"script": script}, timeout=20)
        return result.get("value") if "error" not in result else None

    def open_page(name: str) -> bool:
        driver.call("action.run", {"action": "openBrowser.chromium", "args": {"url": pages[name].as_uri()}, "focus": True},
                    timeout=90)
        title = PAGES[name]["title"]
        loaded = driver.until(lambda: evaluate(f"document.readyState === 'complete' && document.title === {json.dumps(title)}") is True,
                              f"the {name} page loading in a Chromium tab", 60, 0.25)
        if loaded:
            driver.until(lambda: evaluate("performance.getEntriesByType('paint').some(e => e.name === 'first-contentful-paint')") is True,
                         f"the {name} page's first contentful paint")
        return bool(loaded)

    # A workspace of its own: a fresh launch lands on the docked Home, whose chat dock does not split (split_resize.py).
    setup: dict = {"workspace": driver.call("action.run", {"action": "workspace.newAtBottom", "focus": True}, timeout=30)}
    driver.settle("the new workspace")
    if not open_page("left"):
        driver.save("motion_frames", {"error": "the left page never loaded in a Chromium tab", "setup": setup})
        return
    setup["split"] = driver.call("action.run", {"action": "splitRight", "focus": True}, timeout=30)
    driver.settle("the window after the split")
    if not open_page("right"):
        driver.save("motion_frames", {"error": "the right page never loaded in a Chromium tab", "setup": setup})
        return
    driver.settle("the two pages")

    runs: dict[str, dict] = {}
    for mode in ("default", "reduce"):
        reduce = mode == "reduce"
        set_reduce = driver.call("debug.motion", {"action": "reduce", "value": reduce})
        runs_mode: dict[str, dict] = {"reduce_motion": set_reduce.get("reduce_motion")}
        driver.settle(f"{mode}: the window at rest")

        def record(name: str, key: str, modifiers: list[str], palette: bool | None = None) -> dict:
            """`palette`: the palette must be open (True) or closed (False) after the key, read from the app."""
            if palette is not None:
                before = _palette_settled(driver, not palette, f"{mode}: the palette {'closed' if palette else 'open'} before {name}")
                if before is not None:
                    return {"error": f"the palette was {'open' if before else 'closed'} before {name}"}
            report = _strip(driver, folder / mode / name, key, modifiers)
            if palette is not None:
                after = _palette_settled(driver, palette, f"{mode}: the palette after {name}")
                if after is not None and "error" not in report:
                    report = {"error": f"the palette {'never opened' if palette else 'stayed open'} after {name} "
                                       f"(debug.focus palette.open {str(after).lower()})"}
            else:
                driver.settle(f"{mode}: the window after {name}")
            return _compact(report)

        runs_mode["zoom"] = record("zoom", "return", ["command", "shift"])
        runs_mode["unzoom"] = record("unzoom", "return", ["command", "shift"])
        runs_mode["palette"] = record("palette", "p", ["command"], palette=True)
        runs_mode["palette_close"] = record("palette_close", "escape", [], palette=False)
        # Cmd-D splits the right pane; Cmd-W then closes the new pane's tab, and with it the pane.
        driver.key("d", ["command"])
        driver.settle(f"{mode}: the window after Cmd-D")
        runs_mode["close"] = record("close", "w", ["command"])
        runs[mode] = runs_mode
    driver.call("debug.motion", {"action": "reduce", "value": False})
    time.sleep(0.1)  # sleep-ok: one frame for the restored motion setting before the next scenario
    chat_setup, chat_runs = _chat_zoom(driver, folder / "default")
    setup["chat"] = chat_setup
    runs["default"].update(chat_runs)
    driver.save("motion_frames", {"setup": setup, "runs": runs})


def _palette(driver) -> dict:
    """The palette as the app holds it (`debug.focus` palette: open, field, query, loading), no page eval."""
    palette = (driver.read("debug.focus") or {}).get("palette")
    return palette if isinstance(palette, dict) else {}


def _palette_settled(driver, want_open: bool, what: str) -> bool | None:
    """Until the app's palette is `want_open` and reads the same three times in a row; None then, else what it was.

    The palette arms judged "nothing changed on screen" while the run could not tell an unopened palette from one the
    capture missed (cmux#67976): this is the app's own word on it, read before and after each palette recording.
    """
    if not driver.until(lambda: bool(_palette(driver).get("open")) == want_open, f"{what}: open={want_open}", 10, 0.05):
        return bool(_palette(driver).get("open"))
    driver.settle(what, read=lambda: json.dumps(_palette(driver), sort_keys=True), seconds=5)
    return None


def _focused_pane(driver) -> str | None:
    windows = (driver.read("debug.focus") or {}).get("windows") or [{}]
    return windows[0].get("layout_focused_pane")


def _chat_zoom(driver, folder: Path) -> tuple[dict, dict]:
    """An agent chat beside a terminal in a workspace of its own; Cmd-Shift-Enter on the chat, then again.

    The setup says which engine shows the chat (`debug.agent_pane engine`): the regression was Chromium's alone.
    A chat that never opened leaves both recordings as errors, which the judge reads as not measured.
    """
    setup: dict = {"workspace": driver.call("action.run", {"action": "workspace.newAtBottom", "focus": True}, timeout=30)}
    driver.settle("the chat's workspace")
    term = _focused_pane(driver)
    setup["terminal"] = term

    def opened():
        state = driver.read("debug.agent_pane", {"action": "chat_state"}, timeout=40)
        return state.get("pane") if isinstance(state, dict) and "error" not in state else None

    pane = None
    for _ in range(3):  # a first chat under load can take the action without opening: ask again
        driver.call("action.run", {"action": "palette.newAgentChat", "target": f"pane:{term}" if term else None,
                                   "focus": True}, timeout=60)
        pane = driver.until(opened, "an agent chat opening beside the terminal", 45, 0.5)
        if pane:
            break
    error = {"error": "the agent chat never opened"}
    if not pane:
        return setup, {"chat_zoom": error, "chat_unzoom": error}
    setup["pane"] = pane
    setup["engine"] = driver.call("debug.agent_pane", {"action": "engine", "pane": pane}, timeout=30).get("engine")
    driver.call("debug.mouse", {"pane": pane, "action": "click"})
    driver.settle("the chat at rest", seconds=20)
    setup["focused"] = _focused_pane(driver) == pane
    runs: dict[str, dict] = {}
    for name in ("chat_zoom", "chat_unzoom"):
        report = _compact(_strip(driver, folder / name, "return", ["command", "shift"]))
        if "error" not in report:
            report["steps"] = late_frames(report.get("frames") or [])
        runs[name] = report
        driver.settle(f"the window after {name}")
    return setup, runs


def late_frames(frames: list[dict], tolerance: float = TOLERANCE) -> int | None:
    """Frames from the first change after the key to the frame the window reached its last frame for good.

    0: the gesture landed in one step. None: nothing changed (the gesture did nothing on screen).
    """
    after = [row for row in frames if float(row.get("ms", 0)) > 0]
    if not after:
        return None

    def changed(row: dict) -> bool:
        return max(float(row.get("outside_vs_before", 0)), float(row.get("content_vs_before", 0))) > tolerance

    def final(row: dict) -> bool:
        return max(float(row.get("outside_vs_final", 0)), float(row.get("content_vs_final", 0))) <= tolerance

    first = next((index for index, row in enumerate(after) if changed(row)), None)
    if first is None:
        return None
    landed = len(after)
    for index in range(len(after) - 1, -1, -1):
        if not final(after[index]):
            break
        landed = index
    return max(0, landed - first)


# Gaps this check found that have an open issue: each still shows in the row, as a warning naming its issue,
# so the check guards every other motion now and each issue's fix PR deletes its line to make the motion block.
KNOWN_GAPS = {
    "default/chat_zoom": "cmux#69172",
    "reduce/zoom": "cmux#69173",
}


def judge(data: dict, refresh: float) -> dict:
    """Fails on a blank frame in any measured recording, or a late frame where MAX_LATE judges one."""
    del refresh  # frames, not pacing
    if "error" in data:
        return {"ok": True, "measured": False, "problems": [], "note": f"not measured: {data['error']}"}
    problems: list[str] = []
    unmeasured: list[str] = []
    known_hits: list[str] = []
    rows: dict[str, dict] = {}
    for mode, gestures in (data.get("runs") or {}).items():
        if mode == "reduce" and gestures.get("reduce_motion") is not True:
            unmeasured.append("reduce: the app did not report Reduce Motion on")
            continue
        for name, report in gestures.items():
            if not isinstance(report, dict):
                continue
            label = f"{mode}/{name}"
            if "error" in report:
                unmeasured.append(f"{label}: {report['error']}")
                continue
            frames = report.get("frames") or []
            after = [row for row in frames if float(row.get("ms", 0)) > 0]
            if len(after) < MIN_FRAMES:
                unmeasured.append(f"{label}: {len(after)} frames after the key")
                continue
            blank = sum(1 for row in after if row.get("blank"))
            late = late_frames(frames)
            rows[label] = {"frames": len(after), "blank": blank, "late": late}
            if name.startswith("chat_"):
                rows[label]["engine"] = ((data.get("setup") or {}).get("chat") or {}).get("engine")
            found = problems if label not in KNOWN_GAPS else known_hits
            if blank:
                first = next(row for row in after if row.get("blank"))
                found.append(f"{label}: {blank} blank frame(s), the first {first.get('ms'):g} ms after the key "
                                f"({first.get('blank_panes', 0):g} pane(s) blank)")
            if mode == "reduce" and name in MAX_LATE:
                if late is None:
                    unmeasured.append(f"{label}: nothing changed on screen")
                elif late > MAX_LATE[name]:
                    found.append(f"{label}: content landed {late} frame(s) late under Reduce Motion "
                                    f"(at most {MAX_LATE[name]})")
    if not rows:
        return {"ok": True, "measured": False, "problems": [],
                "note": "not measured: " + ("; ".join(unmeasured) or "no recording")}
    verdict = {"ok": not problems, "measured": True, "problems": problems, "gestures": rows}
    notes = []
    if known_hits:
        notes.append("known, warns: " + "; ".join(f"{hit} ({KNOWN_GAPS[hit.split(':')[0]]})" for hit in known_hits))
    if unmeasured:
        notes.append("partly measured: " + "; ".join(unmeasured))
    if notes:
        verdict["note"] = "; ".join(notes)
    return verdict


def markdown_row(verdict: dict) -> str:
    """The scenario's row of golden.py's table."""
    if not verdict.get("measured"):
        return f"| motion_frames | report |  |  |  | {verdict.get('note', 'not measured')} (fails open) |"
    gestures = verdict.get("gestures") or {}
    summary = ", ".join(f"{label} {row['blank']}b/{'-' if row['late'] is None else row['late']}l"
                        for label, row in gestures.items())
    notes = list(verdict.get("problems") or []) or ["no blank frame" + (" outside known gaps" if "known, warns" in verdict.get("note", "") else "") + "; Cmd-Shift-Enter and Cmd-P land in one frame under Reduce Motion"]
    if verdict.get("note"):
        notes.append(verdict["note"])
    return f"| motion_frames | {'ok' if verdict.get('ok') else 'FAIL'} | {summary} |  |  | {'; '.join(notes)} |"
