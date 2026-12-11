#!/usr/bin/env python3
"""Lane `input` of the large-session check: a held next-workspace key, and typing, in the seeded session, once while it
is quiet and again while the mock chats stream.

held_next_workspace  Ctrl-Cmd-] goes down and stays down for REPEATS auto-repeats, as a person holds it. The keys are
    real key events in the app's own event queue (`debug.key {"sequence"}`): the first repeat comes after the host's
    key-repeat delay and the rest at its key-repeat interval, both as the app reads them (`debug.burst`:
    `NSEvent.keyRepeatDelay` and `NSEvent.keyRepeatInterval`, the account's InitialKeyRepeat and KeyRepeat settings),
    and the result says which interval was used and where it came from (`key_repeat`). Reported: the key-downs sent,
    how many ran the action and how many of those the window showed, the workspace the window ends on against the
    one the same number of single steps reaches, each run's own turn, and the frames the app got and missed while
    the key was down. It starts from the far workspace, in the middle of the list (the bench workspace is made at
    its bottom, where a next can run out of rows), and the streaming phase goes on from where the quiet one ended,
    so both walk workspaces the window had not just shown.

typing  LETTERS letters, one every LETTER_GAP_MS, into a new terminal tab of the bench workspace, timed by
    `perf.input_latency`. The tab is closed after.

What each number's two ends are, and on what clock, is in the result (`clocks`). The rows report; nothing here is a
gate, and the lane never sets `chrome_next_frame` or `content_ready`. Every scenario carries its own `seconds`, goes
back to the bench workspace and says whether the window then shows it (`returned`). One whose setup or verb failed has
`error`, in the app's words, and no numbers.

Runs by default: about 45 s an arm (each phase: the hold and its reference walk 10 s, typing 8 s; 3 s for the
chats to start and up to 5 s for them to stop).
"""

from __future__ import annotations

import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import large_session_frames as frames  # noqa: E402
from action_stages import Driver, spread  # noqa: E402

DEFAULT = True

ACTION = "nextSidebarTab"
REPEATS = 30
# Virtual key codes (a US keyboard's), as `debug.key {"sequence"}` takes them.
KEY = {"control": 59, "command": 55, "]": 30}
ANSI = {"a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14,
        "r": 15, "y": 16, "t": 17, "o": 31, "u": 32, "i": 34, "p": 35, "l": 37, "j": 38, "k": 40, "n": 45, "m": 46}
ALPHABET = "abcdefghijklmnopqrstuvwxyz"
# AppKit's own key repeat (0.5 s, then every 83 ms), used only when the app could not say the host's.
APPKIT_REPEAT_MS = (500.0, 83.0)
LETTERS = 30
LETTER_GAP_MS = 100.0  # wider than one echo's round trip, so each key has its own frame
LETTER_HOLD_MS = 20.0
SETTLE_S = 0.5  # the workspace just shown has its content: the scenario starts from rest
TAIL_S = 0.6  # the last key's commit and its frames
# The benchmark's own target for an action's turn (action_stages.TARGET_MAIN_MS); reported beside the rows, no gate.
TARGET_MAIN_MS = 20.0

CLOCKS = {
    "held_next_workspace": (
        "own_turn_ms: debug.action_budget commit_ms, from the start of the action's run to the Core Animation commit "
        "that ended its main-thread turn; input_wait_ms: from the key event's own time (the press time the sequence "
        "gave it, seconds since boot) to the start of that run; switch_commit_ms: debug.workspace_switch, from the "
        "switch's intent to the commit that carries the shown workspace; frames: debug.frames, the display link's "
        "ticks on the main thread from the sequence's start (base_s) to its last key plus the tail. All on the app's "
        "uptime clock (CACurrentMediaTime, the clock of NSEvent.timestamp)."),
    "typing": (
        "perf.input_latency. Start: the key event's own time (NSEvent.timestamp, the press time the sequence gave it). "
        "key_to_turn_end_ms ends at the end of the main run-loop turn that dispatched the key, after its Core "
        "Animation commit; key_to_frame_ms ends at the display time of the first display-link frame whose callback "
        "ran after that turn. Both ends are the app's, on one clock (CACurrentMediaTime, seconds since boot). The "
        "end is the first frame the key's turn could be in, not the glyph: a terminal draws the echo after the pty "
        "answers, off the main thread, and this probe does not see it. `delivery` addressed means no window could be "
        "key (the app is never activated): the keys then pass the app's dispatch and are timed, and AppKit hands a "
        "letter to no view, so `typed` is false and the time has no terminal work in it."),
}


def key_repeat(facts) -> dict:
    """The held key's repeat: {delay_ms, interval_ms, source} from the app's `debug.burst` facts, AppKit's defaults when
    the app gave none or gave one no keyboard repeats at (pure)."""
    facts = facts if isinstance(facts, dict) else {}
    delay, interval = frames.number(facts.get("key_repeat_delay_s")), frames.number(facts.get("key_repeat_interval_s"))
    if delay is not None and interval is not None and 0.05 <= delay <= 5 and 0.005 <= interval <= 2:
        return {"delay_ms": round(delay * 1000, 1), "interval_ms": round(interval * 1000, 1),
                "source": "the host's key repeat as the app reads it (debug.burst: NSEvent.keyRepeatDelay and "
                          "NSEvent.keyRepeatInterval, this account's InitialKeyRepeat and KeyRepeat)"}
    return {"delay_ms": APPKIT_REPEAT_MS[0], "interval_ms": APPKIT_REPEAT_MS[1],
            "source": f"AppKit's defaults: the app gave no usable key repeat ({frames.why(facts) or f'delay {delay} s, interval {interval} s'})"}


def held_steps(repeats: int, delay_ms: float, interval_ms: float) -> list:
    """Ctrl and Cmd go down, then `]` goes down and stays down: `repeats` auto-repeats follow, the first after the
    key-repeat delay and the others at its interval, and the keys come up (pure)."""
    steps = [{"key_code": KEY["control"], "down": True}, {"key_code": KEY["command"], "down": True, "after_ms": 5},
             {"key_code": KEY["]"], "down": True, "after_ms": 10}]
    for index in range(repeats):
        steps.append({"key_code": KEY["]"], "down": True, "repeat": True, "after_ms": delay_ms if index == 0 else interval_ms})
    return steps + [{"key_code": KEY["]"], "down": False, "after_ms": 8}, {"key_code": KEY["command"], "down": False, "after_ms": 2},
                    {"key_code": KEY["control"], "down": False, "after_ms": 2}]


def typing_steps(count: int, gap_ms: float, hold_ms: float = LETTER_HOLD_MS):
    """`count` lowercase letters, a key-down every `gap_ms` and its key-up `hold_ms` later: (steps, the text typed).
    Letters only: never Return, a modifier or a shortcut (pure)."""
    steps, text = [], ""
    for index in range(count):
        letter = ALPHABET[index % len(ALPHABET)]
        steps.append({"key_code": ANSI[letter], "down": True, "after_ms": 0 if index == 0 else max(0.0, gap_ms - hold_ms)})
        steps.append({"key_code": ANSI[letter], "down": False, "after_ms": hold_ms})
        text += letter
    return steps, text


def newest(budget) -> int:
    """The sequence number of the newest run in a `debug.action_budget` reply, 0 with none (pure)."""
    rows = budget.get("recent") if isinstance(budget, dict) else None
    return max([int(frames.number(r.get("sequence")) or 0) for r in rows or [] if isinstance(r, dict)] + [0])


def runs(budget, after: int, action: str) -> list:
    """The runs of `action` newer than `after` in a `debug.action_budget` reply, oldest first (pure)."""
    rows = budget.get("recent") if isinstance(budget, dict) else None
    mine = [r for r in rows or [] if isinstance(r, dict) and r.get("id") == action and int(frames.number(r.get("sequence")) or 0) > after]
    return sorted(mine, key=lambda r: r["sequence"])


def held_summary(keys: int, ran, switches, stats, base_s, duration_ms) -> dict:
    """One hold's numbers (pure). `ran`: its runs from the action budget, None when the budget could not be read;
    `switches`: the rows of `debug.workspace_switch`, None when it could not be read; `stats`: the raw `debug.frames`
    reply; `base_s` and `duration_ms`: the key sequence's start and length.

    keys_sent     key-downs: the press and its repeats
    ran           how many started the action; refused: the key-downs that started none (the app counts no refusal
                  of its own for a key sequence: this is the difference)
    applied       switches the window showed and committed
    own_turn_ms   each run's turn, start to its Core Animation commit (runs that ended at a commit only);
                  over_target: how many took longer than the benchmark's target for an action's turn
    frames        the app's frames while the key was down: got, missed, the longest"""
    out = {"keys_sent": keys, "repeats_sent": keys - 1, "ran": None, "refused": None,
           "applied": len(switches) if isinstance(switches, list) else None}
    if isinstance(ran, list):
        committed = [r.get("commit_ms") for r in ran if r.get("outcome") == "committed"]
        outcomes: dict = {}
        for row in ran:
            outcomes[str(row.get("outcome"))] = outcomes.get(str(row.get("outcome")), 0) + 1
        out.update({"ran": len(ran), "refused": max(0, keys - len(ran)), "outcomes": outcomes,
                    "ran_by": sorted({str(r.get("entrypoint")) for r in ran}),
                    "own_turn_ms": spread(committed),
                    "over_target": {"main_ms": TARGET_MAIN_MS, "runs": sum(1 for v in committed if (frames.number(v) or 0) > TARGET_MAIN_MS)},
                    "input_wait_ms": spread([r.get("input_age_ms") for r in ran if (frames.number(r.get("input_age_ms")) or -1) >= 0])})
    if isinstance(switches, list):
        out["switch_commit_ms"] = spread([s.get("commit_ms") for s in switches if isinstance(s, dict)])
        out["switch_late_frames"] = spread([s.get("late_vsyncs") for s in switches if isinstance(s, dict)])
    base, length = frames.number(base_s), frames.number(duration_ms)
    hold = frames.window(stats, base, base + length / 1000.0 + TAIL_S) if base is not None and length is not None else frames.window(None, None, None)
    out["frames"] = dict(hold, refresh_ms=frames.recording(stats)["refresh_ms"])
    return out


def latency(reply):
    """A `perf.input_latency` reply as the row's numbers, None when it timed no key (pure). The percentiles are the
    app's own; it gives no p95 of the turn's end."""
    if not isinstance(reply, dict):
        return None
    keys = int(frames.number(reply.get("keys")) or 0)
    if keys <= 0:
        return None

    def ms(key):
        value = frames.number(reply.get(key))
        return round(value, 2) if value is not None else None

    return {"key_to_frame_ms": {"p50": ms("frame_p50_ms"), "p95": ms("frame_p95_ms"), "p99": ms("frame_p99_ms"), "max": ms("frame_max_ms"), "n": keys},
            "key_to_turn_end_ms": {"p50": ms("dispatch_p50_ms"), "p99": ms("dispatch_p99_ms"), "max": ms("dispatch_max_ms"), "n": keys},
            "frames_over_50_ms": int(frames.number(reply.get("frame_over_50_ms")) or 0),
            "turns_over_a_frame": int(frames.number(reply.get("dispatch_over_refresh")) or 0),
            "unfinished": int(frames.number(reply.get("pending")) or 0), "dropped": int(frames.number(reply.get("overflow")) or 0),
            "refresh_ms": ms("refresh_ms")}


def typed(surfaces, workspace: str, text: str):
    """Whether the focused terminal of `workspace` shows the letters typed (`debug.surfaces {"text": true}`): True,
    False, or None when the report has no text for that pane (pure). A line may wrap: white space does not count, and
    the first dozen letters are enough."""
    if not isinstance(surfaces, dict) or not text:
        return None
    for window in surfaces.get("windows") or []:
        for pane in (window.get("panes") if isinstance(window, dict) else None) or []:
            if isinstance(pane, dict) and pane.get("workspace") == workspace and pane.get("focused") and isinstance(pane.get("text"), str):
                return text[:12] in "".join(pane["text"].split())
    return None


def applied(reply) -> bool:
    """Whether a staged run's result held in the app (its `local` stage was reached)."""
    return isinstance(reply, dict) and frames.number((reply.get("stages_ms") or {}).get("local")) is not None


# ----- the app


def played(arm, limit_s: float = 10.0) -> bool:
    """Waits until the app says its key sequence no longer plays (`debug.burst` status); False when it still does
    after `limit_s` (a main thread that far behind)."""
    deadline = time.monotonic() + limit_s
    while time.monotonic() < deadline:
        if arm.call("debug.burst", {"action": "status"}, timeout=30).get("sequence_playing") is not True:
            return True
        time.sleep(0.1)  # a poll of the app's own state, after the sequence's schedule ended
    return False


def send(arm, steps: list):
    """One key sequence into the app's event queue, addressed to the shell window when no window can be key; waits
    out its schedule. (the reply, "") or (the reply, why it was not sent)."""
    sent = arm.call("debug.key", {"sequence": steps, "key_window": "shell", "address_when_inactive": True}, timeout=30)
    if frames.why(sent) or frames.number(sent.get("base_s")) is None:
        return sent, f"debug.key sequence: {frames.why(sent) or str(sent)[:200]}"
    # The keys' own schedule: no call while they play (a poll would add main-thread work to what is measured).
    time.sleep((frames.number(sent.get("duration_ms")) or 0) / 1000.0 + 0.2)  # the key sequence's schedule
    sent["played"] = played(arm)
    time.sleep(TAIL_S)  # the last key's commit and frames
    return sent, ""


def reference(arm, start: str, steps: int):
    """The workspace `steps` single runs of the action reach from `start`: (workspace, "") or (None, why not)."""
    went = arm.go(start)
    if went.get("error"):
        return None, went["error"]
    for _ in range(steps):
        reply = arm.act(ACTION)
        if frames.why(reply):
            return None, f"{ACTION}: {frames.why(reply)}"
    time.sleep(0.3)  # the last step's switch is shown before the topology is read
    return arm.focused().get("workspace"), ""


def held(arm, starts: list, repeat: dict) -> dict:
    start, why_not = None, "no workspace to start from"
    for candidate in [s for s in starts if s]:
        went = arm.go(candidate)
        if not went.get("error"):
            start = candidate
            break
        why_not = went["error"]
    if not start:
        return {"error": why_not}
    time.sleep(SETTLE_S)  # the workspace's content landed before the hold
    bound = arm.call("debug.key", {"key": "]", "modifiers": ["control", "command"], "target": "shell", "dry_run": True}, timeout=30)
    if frames.why(bound) or bound.get("action") != ACTION:
        return {"error": f"Ctrl-Cmd-] does not run {ACTION} here: {frames.why(bound) or bound.get('decision')}", "start": start}
    budget = arm.call("debug.action_budget", {"limit": 4}, timeout=30)
    before = newest(budget)
    hangs = arm.hang_window()
    timer = arm.call("debug.workspace_switch", {"action": "start"}, timeout=30)
    probe = arm.call("debug.frames", {"action": "start"}, timeout=30)
    time.sleep(0.2)  # a few frames at rest before the first key
    keys = REPEATS + 1
    sent, refused = send(arm, held_steps(REPEATS, repeat["delay_ms"], repeat["interval_ms"])) if not frames.why(probe) else ({}, f"debug.frames: {frames.why(probe)}")
    stats = arm.call("debug.frames", {"action": "stop", "raw": True}, timeout=60)
    switched = arm.call("debug.workspace_switch", {"action": "stop"}, timeout=60)
    after = arm.call("debug.action_budget", {"limit": 128}, timeout=60)
    stalls = frames.stalls(arm.hang_close(hangs))
    if refused:
        return {"error": refused, "start": start}
    ended = arm.focused().get("workspace")
    switches = switched.get("switches") if not frames.why(timer) and not frames.why(switched) and isinstance(switched.get("switches"), list) else None
    ran = runs(after, before, ACTION) if not frames.why(budget) and not frames.why(after) else None
    out = held_summary(keys, ran, switches, stats, sent.get("base_s"), sent.get("duration_ms"))
    expected, walk_error = reference(arm, start, keys)
    out.update({"start": start, "ended_on": ended, "expected": expected, "as_expected": (ended == expected) if expected else None,
                "moved": ended != start, "delivery": sent.get("delivery"), "sequence_ms": sent.get("duration_ms"),
                "played": sent.get("played"), "stalls": stalls})
    for name, reply in (("budget_error", after), ("switch_timer_error", switched if not frames.why(timer) else timer), ("frames_error", stats)):
        if frames.why(reply):
            out[name] = frames.why(reply)
    if walk_error:
        out["expected_error"] = walk_error
    return out


def typing(arm) -> dict:
    bench = arm.bench_ws
    went = arm.go(bench)
    if went.get("error"):
        return {"error": went["error"]}
    tabs = arm.count("tabs", bench)
    made = Driver(arm, 1).stage("input_typing_tab", "tab", run="newSurface", content="prompt")
    if not applied(made):
        return {"error": f"no terminal tab to type in: {frames.why(made) or 'newSurface did not apply: ' + str(made)[:200]}"}
    try:
        if "content" in (made.get("missing") or []):
            out = {"error": f"the new terminal's prompt did not show (missing {made.get('missing')})"}
        else:
            out = typing_measure(arm, bench)
    finally:
        closed = arm.act("closeTab")
        time.sleep(0.4)  # the close is shown before the tabs are counted
        left = arm.count("tabs", bench)
    if frames.why(closed) or left != tabs:
        out["restore_error"] = f"the bench workspace had {tabs} tabs and has {left} ({frames.why(closed) or 'closeTab ran'})"
    return out


def typing_measure(arm, bench: str) -> dict:
    # The probes' gate: `actions` opened it for an hour, and this lane can run later than that.
    enabled = arm.call("perf.probes.enable", {"on": True, "ttl_s": 3600}, timeout=30)
    if frames.why(enabled):
        return {"error": f"perf.probes.enable: {frames.why(enabled)}"}
    started = arm.call("perf.input_latency", {"action": "start"}, timeout=30)
    if frames.why(started):
        return {"error": f"perf.input_latency: {frames.why(started)}"}
    hangs = arm.hang_window()
    steps, text = typing_steps(LETTERS, LETTER_GAP_MS)
    sent, refused = send(arm, steps)
    read = arm.call("perf.input_latency", {"action": "stop"}, timeout=60)
    stalls = frames.stalls(arm.hang_close(hangs))
    if refused or frames.why(read):
        return {"error": refused or f"perf.input_latency: {frames.why(read)}"}
    shown = typed(arm.call("debug.surfaces", {"text": True}, timeout=60), bench, text)
    numbers = latency(read)
    if numbers is None:
        return {"error": f"perf.input_latency timed none of the {LETTERS} keys (delivery {sent.get('delivery')}, pending {read.get('pending')})",
                "delivery": sent.get("delivery"), "typed": shown}
    return dict(numbers, keys_sent=LETTERS, interval_ms=LETTER_GAP_MS, delivery=sent.get("delivery"), typed=shown,
                played=sent.get("played"), stalls=stalls)


def timed(arm, name: str, body) -> dict:
    """One scenario: its row with `seconds`, back in the bench workspace (`returned`)."""
    began = time.monotonic()
    try:
        row = body()
    except Exception as error:  # noqa: BLE001  one scenario's failure must not lose the lane
        row = {"error": f"{type(error).__name__}: {error}"}
    went = arm.go(arm.bench_ws)
    row["returned"] = not went.get("error")
    if went.get("error"):
        row["return_error"] = went["error"]
    row["seconds"] = round(time.monotonic() - began, 1)
    arm.say(f"input {name}: {str({k: v for k, v in row.items() if k not in ('stalls',)})[:260]}")
    return row


def phase(arm, starts: list, repeat: dict) -> dict:
    return {"held_next_workspace": timed(arm, "held_next_workspace", lambda: held(arm, starts, repeat)),
            "typing": timed(arm, "typing", lambda: typing(arm))}


def run(arm) -> dict:
    if not getattr(arm, "bench_ws", None):
        return {"error": "no bench workspace"}
    repeat = key_repeat(arm.call("debug.burst", {"action": "status"}, timeout=30))
    far = getattr(arm, "far_ws", None)
    out = {"key_repeat": repeat, "repeats": REPEATS, "clocks": CLOCKS, "quiet": phase(arm, [far, arm.bench_ws], repeat)}
    driver, log = arm.start_turns(600, "input")
    if not driver:
        out["streaming"] = {"skipped": "no mock chat in this arm"}
        return out
    time.sleep(3)  # the first turns have started
    try:
        # On from where the quiet hold ended: workspaces the window did not just show.
        out["streaming"] = phase(arm, [out["quiet"]["held_next_workspace"].get("ended_on"), far, arm.bench_ws], repeat)
    finally:
        out["turns"] = arm.end_turns(driver, log, wait=5)
    return out
