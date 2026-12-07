#!/usr/bin/env python3
"""The large-session check's `stages` lane: each shortcut and layout action timed stage by stage, key to pixels.

`large-session-bench.py` runs every `large_session_lane_<name>.py` beside it in each arm, while the session and its mock
agents are up, and keeps the result as `arms.<arm>.competitors.stages`. This lane is action_stages.py on that arm (the
app's own `debug.action_stages`): every row once with the session quiet, then again while the mock chats stream.

`chrome_next_frame` is the bench's pass line "action chrome in the next frame": true only when every row of both
phases met the target (applied in the handler's turn, a turn of at most 20 ms, the chrome within two display frames). `misses` names each row that did not, and why.

`after_relaunch` (the bench runs it on the relaunched session; the result is `competitors.stages.after_relaunch`) is
the same keys round after round for the first two minutes after the launch, while the saved session comes back and the
mock chats take turns again.
"""

from __future__ import annotations

import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import action_stages  # noqa: E402


def misses(phases: dict) -> list:
    """One line per row of `phases` ({phase: {row: summary}}) that missed the target or did not run (pure)."""
    out = []
    for phase, rows in phases.items():
        if not isinstance(rows, dict):
            continue
        if rows.get("error") and not any(isinstance(row, dict) for row in rows.values()):
            out.append(f"{phase}: {rows['error']}")
            continue
        for name, row in rows.items():
            if not isinstance(row, dict):
                continue
            if row.get("error"):
                out.append(f"{phase} {name}: did not run ({str(row['error'])[:120]})")
            elif not (row.get("target") or {}).get("ok"):
                out.append(f"{phase} {name}: " + "; ".join((row.get("target") or {}).get("why") or ["no target"]))
    return out


def chrome_next_frame(phases: dict):
    """True when every row of every phase met the target, False when one missed, None when no row ran (pure)."""
    rows = [row for rows in phases.values() if isinstance(rows, dict) for row in rows.values() if isinstance(row, dict)]
    if not any(row.get("target") for row in rows):
        return None
    return not misses(phases)


def run(arm) -> dict:
    rounds = getattr(arm.opts, "rounds", 5)
    phases = {"quiet": action_stages.measure(arm, rounds)}
    driver, log = arm.start_turns(1800, "stages")
    turns = None
    if driver:
        time.sleep(3)  # the first turns have started
        try:
            phases["streaming"] = action_stages.measure(arm, rounds)
        finally:
            turns = arm.end_turns(driver, log, wait=5)
    out = dict(phases, turns=turns, misses=misses(phases), target={"main_ms": action_stages.TARGET_MAIN_MS, "frames": action_stages.TARGET_FRAMES})
    verdict = chrome_next_frame(phases)
    if verdict is not None:
        out["chrome_next_frame"] = verdict
    return out


def after_relaunch(arm, began: float) -> dict:
    """Layout keys round after round for the first two minutes after the relaunch (action_stages.measure_launch), while
    the mock chats take turns again (this lane starts and ends that driver itself, by its PID)."""
    driver, log = arm.start_turns(240, "stages-after-relaunch")
    try:
        rows = action_stages.measure_launch(arm, began)
    finally:
        turns = arm.end_turns(driver, log, wait=5)
    return dict(rows, turns=turns, misses=misses({"after_relaunch": rows}))
