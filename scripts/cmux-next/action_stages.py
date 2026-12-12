#!/usr/bin/env python3
"""Action stages: each shortcut and layout action timed stage by stage, from the key to the pixels of its result.

Aziz, 2026-12-06: every shortcut and every workspace, pane and tab layout action is "blazing fast at all times, even
when the app is under stress". The large-session check counts each action's work and its call time; this module times
the stages inside one action with the app's own `debug.action_stages` (bench builds, `ActionStageRun`):

  input_wait  the request's wait for the main thread (what a key pressed during a stall waits in the event queue)
  dispatched  the registry started the action
  handler     the synchronous dispatch returned
  local       the app's own state held the result (`local_in_turn`: when the handler returned; `local_in_pass`: by the
              end of the action's own run loop pass; either way nothing was awaited)
  commit      the end of the first main run loop pass after which the state held it (the action's own turn)
  chrome      the first display frame at which the state held it: the frame that shows the new pane, tab or workspace
  work_done   the tasks the handlers reported ended (the daemon answered)
  ack         the daemon's objects replaced the stand-ins
  content     the content was ready: a terminal's prompt drawn, a browser's page painted, a chat's page ready
  focus       the keyboard was where the action leaves it
  live        no picture stood in for the content any more (a kept picture of what showed before, a launch image:
              `stand_ins` says which and when; they are the app's own and never a miss)

`measure(arm, phase)` runs every row of ROWS in the bench workspace of a large-session arm and returns
{row: summary}; `summary` holds each stage's p50, p95 and max over the rounds, the stage the time went to, and the
target's check. The target (stated, never a gate): the result applied in the action's own pass, the chrome of every layout action shows in the next frame, with at
most TARGET_MAIN_MS of main-thread time for the action's own turn, whatever the session's size and whether agents
stream. Content-ready times are reported apart, with the terminal's own marks (`terminal_ms`) where it is a terminal.
A workspace switch row adds `switch_ms`: where the switch's own turn went, from the app's switch timer for the same
switch (`debug.workspace_switch`: the end of each part of the window's `show`, since the intent).

`measure_launch(arm, began)` is the same for the first two minutes after a relaunch on the saved session, while the
agents reconnect (Aziz's recording of 2026-12-06 23:32: 42% of the first 186 s stalled, layout keys visibly late).

More rows (the sidebar, pane focus, tab strip, workspace rows, a group's fold, the palette, and the slow ones: full
screen and a new window) are action_stage_rows.py; `--stage-rows core` leaves them out, `all` adds the slow ones.

Used by large-session-bench.py (its `stages` phase, quiet and while the mock chats stream; after its relaunch). It drives only the app the
bench launched, through its control socket.
"""

from __future__ import annotations

import time

# The action's own turn (key to the end of the run loop pass that committed its result) may take this long.
TARGET_MAIN_MS = 20.0
# The chrome shows in the next frame: at most this many display frames after the key (the frame in progress and the next).
TARGET_FRAMES = 2
STAGES = ("dispatched", "handler", "local", "commit", "chrome", "work_done", "ack", "content", "focus", "live")
# A row stops early after this many rounds that missed a stage: each such round waited its whole timeout.
MAX_MISSES = 2
TIMEOUT_MS = 8000
# The evicted switch's rounds, its own number (not the run's --rounds): each one first shows EVICTED_CROWD other
# workspaces, more than the app keeps parked, so a round costs about 3 s whatever the row itself takes.
EVICTED_ROUNDS = 10
EVICTED_CROWD = 12


def number(value):
    return float(value) if isinstance(value, (int, float)) and not isinstance(value, bool) else None


def pct(values, q):
    values = sorted(v for v in values if number(v) is not None)
    return round(values[min(len(values) - 1, int(round(q * (len(values) - 1))))], 2) if values else None


def applied(reply) -> bool:
    """Whether a staged run's result held in the app (its `local` stage was reached): only then is there something for
    the action that undoes it to undo (pure)."""
    return isinstance(reply, dict) and number((reply.get("stages_ms") or {}).get("local")) is not None


def made(row: dict) -> int:
    """How many of a row's rounds applied (pure)."""
    return int((((row or {}).get("stages_ms") or {}).get("local") or {}).get("n") or 0)


def said(reply) -> str:
    """Why a call did not do its work, in the app's own words; "" when it did (pure). An `action.run` that was
    rejected carries `error` (text, or {code, message}); a staged run that did not run carries `refused`, with the
    action's own `refusal` or the key dispatch's answer; one whose result never held names the stages it is `missing`."""
    if not isinstance(reply, dict):
        return f"no reply ({type(reply).__name__})"
    error = reply.get("error")
    if isinstance(error, dict):
        return f"{error.get('code')}: {error.get('message') or error}"[:240]
    if error:
        return str(error)[:240]
    if reply.get("ran") is False:
        return f"not run: {str(reply)[:200]}"
    if reply.get("refused"):
        dispatch = reply.get("dispatch") if isinstance(reply.get("dispatch"), dict) else {}
        reason = reply.get("refusal") or dispatch.get("error") or dispatch.get("refused_action")
        return f"refused: {reason}"[:240] if reason else "refused"
    if "stages_ms" in reply and not applied(reply):
        return f"the result never held (missing: {', '.join(reply.get('missing') or []) or 'local'})"
    return ""


def no_rounds(error: str) -> dict:
    """The row of a setup that failed: no round was run, and it says why (pure). Never a time."""
    return {"rounds": 0, "ran": 0, "error": str(error)[:240]}


# The rows that run in a pane showing a Chromium page.
CHROMIUM_ROWS = ("chromium_split_right", "chromium_split_down", "chromium_close_split")


def chromium_beside(opened, moved) -> str | None:
    """Why the Chromium rows may not run; None when the focused pane is a Chromium page in a split of its own (pure).
    `opened` is the reply of the `openBrowser.chromium` that made the tab, `moved` the staged `tab.moveToNewSplit` that
    put it beside the bench pane: its `content_kind` is the app's own name for what the focused pane then shows."""
    if said(opened):
        return f"openBrowser.chromium: {said(opened)}"
    if said(moved):
        return f"tab.moveToNewSplit: {said(moved)}"
    kind = moved.get("content_kind")
    if kind != "chromium":
        return f"the focused pane shows {kind or 'no content'}, not a Chromium page"
    return None


def spread(values) -> dict | None:
    """{p50, p95, max, n} of the numbers in `values`, None when there is none (pure)."""
    values = [v for v in values if number(v) is not None]
    return {"p50": pct(values, .5), "p95": pct(values, .95), "max": pct(values, 1), "n": len(values)} if values else None


def dominant(stages: dict, input_wait) -> dict | None:
    """The step the time went to: over the stages in the order they were reached (their p50), with the wait for the
    main thread first, the largest step from one to the next. {"stage", "ms", "after"} (pure)."""
    reached = sorted(((name, row["p50"]) for name, row in stages.items() if row and number(row.get("p50")) is not None),
                     key=lambda item: (item[1], STAGES.index(item[0])))
    best, last, at = None, "key", 0.0
    wait = number((input_wait or {}).get("p50"))
    if wait is not None and wait > 0:
        best = {"stage": "input_wait", "ms": round(wait, 2), "after": "sent"}
    for name, ms in reached:
        step = ms - at
        if best is None or step > best["ms"]:
            best = {"stage": name, "ms": round(step, 2), "after": last}
        last, at = name, ms
    return best


# Columns of a `debug.workspace_switch` row that are no part of the switch's turn: the display's refresh, the age of
# the event the app was handling (a run through the socket has none of its own) and a recording's own clock.
NOT_SWITCH_MARKS = ("refresh_ms", "input_ms", "at_ms")


def switch_marks(row: dict) -> dict:
    """The times of one `debug.workspace_switch` row, ms since the switch's intent, without the `_ms` (pure)."""
    return {name[:-3]: value for name, value in row.items() if name.endswith("_ms") and name not in NOT_SWITCH_MARKS and number(value) is not None}


def summary(replies: list, at_frame: bool = False) -> dict:
    """One row's summary from its rounds' `debug.action_stages` replies (pure). `at_frame`: the action's result is
    read from the view, which the app lays out at the next frame on purpose (a divider's new place), so applying
    after the handler returned is not a wait."""
    ran = [r for r in replies if isinstance(r, dict) and isinstance(r.get("stages_ms"), dict)]
    out: dict = {"rounds": len(replies), "ran": len(ran)}
    failed = [r for r in replies if not (isinstance(r, dict) and isinstance(r.get("stages_ms"), dict))]
    if failed:
        out["refused"] = len(failed)
        out["first_failure"] = str(failed[0])[:240]
    if not ran:
        out["error"] = out.get("first_failure") or "no round ran"
        return out
    stages = {name: spread([r["stages_ms"].get(name) for r in ran]) for name in STAGES}
    out["stages_ms"] = stages
    out["input_wait_ms"] = spread([r.get("input_wait_ms") for r in ran])
    out["action_commit_ms"] = spread([r.get("action_commit_ms") for r in ran])
    out["frames_to_chrome"] = spread([r.get("frames_to_chrome") for r in ran])
    out["local_in_turn"] = sum(1 for r in ran if r.get("local_in_turn") is True)
    # In the action's own run loop pass (the handler, or a block it left for the same pass): an older app says only in_turn.
    out["local_in_pass"] = sum(1 for r in ran if r.get("local_in_pass", r.get("local_in_turn")) is True)
    out["missed"] = sorted({name for r in ran for name in r.get("missing") or []})
    out["timed_out"] = sum(1 for r in ran if r.get("timed_out"))
    kinds = sorted({str(r.get("content_kind")) for r in ran if r.get("content_kind")})
    if kinds:
        out["content_kinds"] = kinds
    actions = sorted({str(r.get("action")) for r in ran if r.get("action")})
    if actions:
        out["actions"] = actions  # what the app's action budget says ran: a key's row names the action its key reached
    stand_ins = sorted({f"{when}:{r[key]}" for r in ran for when, key in (("chrome", "stand_in_at_chrome"), ("end", "stand_in_at_end")) if r.get(key)})
    if stand_ins:
        # A picture the app keeps on purpose stood where content belongs (what showed before, a launch image): reported,
        # never a miss (Aziz, 2026-12-07: the pictures cmux shows today stay; no new ones). `live` is the time without one.
        out["stand_ins"] = stand_ins
    failures = sorted({str(r.get("work_failure"))[:160] for r in ran if r.get("work_failure")})
    if failures:
        out["work_failures"] = failures[:3]
    terminal = [r["terminal_ms"] for r in ran if isinstance(r.get("terminal_ms"), dict)]
    if terminal:
        out["terminal_ms"] = {name: (spread([t.get(name) for t in terminal]) or {}).get("p50") for name in terminal[0]}
    chat = [r["chat_ms"] for r in ran if isinstance(r.get("chat_ms"), dict)]
    if chat:
        marks = {name: (spread([c.get(name) for c in chat]) or {}).get("p50") for name in chat[0]}
        out["chat_ms"] = dict(sorted(((k, v) for k, v in marks.items() if v is not None), key=lambda item: item[1]))
        out["chat_engines"] = sorted({str(r.get("chat_engine")) for r in ran if r.get("chat_engine")})
    switch = [r["switch_ms"] for r in ran if isinstance(r.get("switch_ms"), dict)]
    if switch:
        # Each mark is since the switch's intent, so in the order of their times they are the parts of the turn in order.
        marks = {name: (spread([s.get(name) for s in switch]) or {}).get("p50") for name in sorted({name for s in switch for name in s})}
        out["switch_ms"] = dict(sorted(((k, v) for k, v in marks.items() if v is not None), key=lambda item: item[1]))
        out["switch_timed"] = len(switch)
        out["switch_kinds"] = sorted({str(r.get("switch_kind")) for r in ran if r.get("switch_kind")})
    spans: dict = {}
    for r in ran:
        for span in r.get("spans") or []:
            if isinstance(span, dict) and number(span.get("ms")):
                spans.setdefault(str(span.get("name")), []).append(span["ms"])
    out["spans_ms"] = dict(sorted(((name, round(sum(v) / len(ran), 2)) for name, v in spans.items()), key=lambda i: -i[1])[:12])
    out["dominant"] = dominant(stages, out["input_wait_ms"])
    out["target"] = target(out, at_frame=at_frame)
    return out


def target(row: dict, at_frame: bool = False) -> dict:
    """The stated target of one row: applied locally in the handler's turn every round, the turn within
    TARGET_MAIN_MS (p95), the chrome within TARGET_FRAMES display frames (p95). {"ok", "why": [...]} (pure)."""
    why = []
    ran = row.get("ran") or 0
    held = row.get("local_in_pass", row.get("local_in_turn", 0))
    if ran and held < ran and not at_frame:
        why.append(f"applied after the action's own pass in {ran - held} of {ran} rounds (it waited for something)")
    commit = ((row.get("stages_ms") or {}).get("commit") or {}).get("p95")
    if commit is None:
        why.append("the result never held (no commit)")
    elif commit > TARGET_MAIN_MS:
        why.append(f"the action's own turn took {commit:g} ms at p95 (target {TARGET_MAIN_MS:g})")
    frames = (row.get("frames_to_chrome") or {}).get("p95")
    if frames is not None and frames > TARGET_FRAMES:
        why.append(f"the chrome showed {frames:g} display frames after the key at p95 (target {TARGET_FRAMES})")
    return {"ok": not why, "why": why}


def compare(small: dict, large: dict) -> list:
    """One line per row both arms ran: each arm's turn and chrome p50 and whether the large arm meets the target (pure)."""
    rows = []
    for name in small:
        a, b = small.get(name) or {}, large.get(name) or {}
        if not a.get("stages_ms") or not b.get("stages_ms"):
            continue
        get = lambda row, stage: ((row["stages_ms"].get(stage) or {}).get("p50"))  # noqa: E731
        rows.append({"row": name, "small_commit_ms": get(a, "commit"), "large_commit_ms": get(b, "commit"),
                     "small_chrome_ms": get(a, "chrome"), "large_chrome_ms": get(b, "chrome"),
                     "small_content_ms": get(a, "content"), "large_content_ms": get(b, "content"),
                     "small_live_ms": get(a, "live"), "large_live_ms": get(b, "live"),
                     "small_input_wait_ms": (a.get("input_wait_ms") or {}).get("p50"),
                     "large_input_wait_ms": (b.get("input_wait_ms") or {}).get("p50"),
                     "large_dominant": (b.get("dominant") or {}).get("stage"), "large_target_ok": (b.get("target") or {}).get("ok")})
    return rows


# ---------------------------------------------------------------- the rows (they drive the app)

def uptime_clock(clocks=time) -> int:
    """The clock of the app's own stamps (key events, a page's first paint): macOS's `CLOCK_UPTIME_RAW`. Where
    `clocks` has none (the unit tests on Linux; no app runs there to compare with) the monotonic clock stands in."""
    return getattr(clocks, "CLOCK_UPTIME_RAW", clocks.CLOCK_MONOTONIC)


def uptime() -> float:
    """Seconds since boot on the clock of key events (`uptime_clock`): the request's `sent_at`."""
    return time.clock_gettime(uptime_clock())


class Driver:
    """The rows on one arm of the large-session check (`arm.call`, `arm.act`, the bench and far workspaces)."""

    def __init__(self, arm, rounds: int):
        self.arm, self.rounds = arm, max(1, rounds)
        self.rows: dict = {}
        self.left_out = ""  # why the added rows (action_stage_rows.py) were not attempted on this build, if they were not

    def stage(self, row: str, expect: str, run: str | None = None, key=None, content: str | None = None,
              target: str | None = None, focus: bool = True, in_window: int | None = None, key_target: str | None = None,
              **args) -> dict:
        """One staged run. `target` (`kind:id`) names what a `run` acts on; `focus=False` leaves the keyboard's place
        out of the stages (a setup step, or an action that moves no focus). `in_window` is the main window it runs in
        (its index; the first without it), `key_target` where a key goes when not to the window (`palette`)."""
        params = {"id": row, "expect": expect, "timeout_ms": TIMEOUT_MS, "sent_at": uptime()}
        if key:
            params["key"], params["modifiers"] = key[0], list(key[1:])
        else:
            params["run"] = run
        if args:
            params["args"] = args
        if content:
            params["content"] = content
        if target:
            params["target"] = target
        if not focus:
            params["focus"] = False
        if in_window is not None:
            params["window"] = in_window
        if key_target:
            params["key_target"] = key_target
        return self.arm.call("debug.action_stages", params, timeout=60)

    # What the bench workspace holds, read from the app's own topology: a row's setup is undone against it.

    def panes(self):
        """The ids of the bench workspace's panes; None when the app's topology can not be read."""
        view = self.arm.view(self.arm.bench_ws)
        return [pane["id"] for pane in view["panes"]] if view else None

    def focused_tab(self):
        """The tab the window's focused pane shows, by the app's topology (None when it can not be read)."""
        topology = self.arm.topo()
        focus = topology.get("focus") or {}
        view = self.arm.view(self.arm.bench_ws, topology)
        shown = next((pane.get("selected_tab") for pane in view.get("panes") or [] if pane["id"] == focus.get("pane")), None)
        return focus.get("tab") or shown

    def shows(self, tab, tries: int = 20) -> bool:
        """Whether the focused pane shows `tab`, read up to `tries` times 0.1 s apart (the topology follows the
        window a moment later)."""
        for index in range(tries):
            if self.focused_tab() == tab:
                return True
            if index + 1 < tries:
                time.sleep(0.1)
        return False

    def close_panes_since(self, before) -> list:
        """Closes each pane of the bench workspace that `before` (an earlier `panes()`) does not hold, by its id:
        what a row's setup or a round that was cut short left. The refusals, in the app's words."""
        now = self.panes()
        if before is None or now is None:
            return ["the bench workspace's panes could not be read"]
        refused = []
        for pane in now:
            if pane not in before:
                reply = self.arm.act("closePane", target=f"pane:{pane}", focus=False)
                if said(reply):
                    refused.append(f"closePane pane:{pane}: {said(reply)}")
        return refused

    def chat_stage(self) -> dict:
        """A new agent chat tab, with the app's own chat-open trace around it (`debug.chat_open_trace`: the page's
        steps from its window to its first paint), so the row says where the time to a ready chat goes: `chat_ms`."""
        armed = self.arm.call("debug.chat_open_trace", {"action": "arm"}, timeout=20).get("armed") is True
        reply = self.stage("new_chat_tab", "tab", run="new.agentChat.tab")
        if armed:
            trace = self.arm.call("debug.chat_open_trace", {"action": "finish"}, timeout=20)
            if isinstance(reply, dict) and isinstance(trace.get("marks_ms"), dict):
                reply["chat_ms"] = trace["marks_ms"]
                reply["chat_engine"] = trace.get("engine")
        return reply

    def switch_stage(self, row: str, run: str, **args) -> dict:
        """A staged workspace switch with the app's own switch timer around it (`debug.workspace_switch`), so the row
        says where the switch's turn goes, `switch_ms`: the end of each part of the window's `show` since the intent
        (`park`, which holds the claim of the workspace, `content`, `sidebar`, `root`, `theme`, `did_show`), then
        `apply` (shown) and its `commit`. Kept only when the timer recorded this one switch; `switch_kind` is what
        the app showed it from (`warm`, `prewarmed`, `reserved`, `cold`). The timer is on for the round it times: a
        few marks and one commit probe in the switch's turn."""
        timing = self.arm.call("debug.workspace_switch", {"action": "start"}, timeout=20).get("recording") is True
        reply = self.stage(row, "workspace", run=run, **args)
        if timing:
            timed = self.arm.call("debug.workspace_switch", {"action": "stop"}, timeout=20).get("switches") or []
            if isinstance(reply, dict) and len(timed) == 1 and isinstance(timed[0], dict):
                reply["switch_ms"] = switch_marks(timed[0])
                reply["switch_kind"] = timed[0].get("kind")
        return reply

    def row(self, name: str, body, rounds: int | None = None, before=None, after=None, at_frame: bool = False):
        """`body()` (one staged run) `rounds` times, each between `before()` and `after()` (plain actions)."""
        replies, misses = [], 0
        for _ in range(rounds or self.rounds):
            if before:
                before()
                time.sleep(0.4)
            reply = body()
            replies.append(reply)
            time.sleep(0.4)  # the action's follow-up work lands before the next one starts
            if after:
                after()
                time.sleep(0.3)
            if not isinstance(reply, dict) or reply.get("missing") or reply.get("refused") or reply.get("error"):
                misses += 1
                if misses >= MAX_MISSES:
                    break
        self.rows[name] = summary(replies, at_frame=at_frame)
        row = self.rows[name]
        get = lambda stage: ((row.get("stages_ms") or {}).get(stage) or {}).get("p50")  # noqa: E731
        self.arm.say(f"stages {name}: wait {(row.get('input_wait_ms') or {}).get('p50')} ms, turn {get('commit')} ms, chrome {get('chrome')} ms, "
                     f"ack {get('ack')} ms, content {get('content')} ms, focus {get('focus')} ms, dominant {(row.get('dominant') or {}).get('stage')}"
                     + (f", missed {row['missed']}" if row.get("missed") else "") + (f" ERROR {row['error']}" if row.get("error") else ""))

    def run(self) -> dict:
        arm, act, stage, row = self.arm, self.arm.act, self.stage, self.row
        go = lambda ref: act("goToWorkspace", workspace=ref)  # noqa: E731
        bench, far = arm.bench_ws, arm.far_ws
        go(bench)
        time.sleep(1)
        # Tabs of the bench workspace's focused pane.
        row("new_tab", lambda: stage("new_tab", "tab", key=("t", "command")))
        row("close_tab", lambda: stage("close_tab", "tab_removed", key=("w", "command")))
        row("new_terminal_tab", lambda: stage("new_terminal_tab", "tab", run="newSurface", content="prompt"))
        row("switch_tab", lambda: stage("switch_tab", "tab", run="nextSurface"), rounds=self.rounds * 2)
        for _ in range(made(self.rows["new_terminal_tab"])):  # only the tabs that row made
            act("closeTab")
        time.sleep(0.5)
        row("new_browser_tab", lambda: stage("new_browser_tab", "tab", run="openBrowser", url=arm.pages.url()), after=lambda: act("closeTab"))
        if arm.report["agents"].get("chats"):
            row("new_chat_tab", lambda: self.chat_stage(), after=lambda: act("closeTab"))
        # Panes.
        row("split_right", lambda: stage("split_right", "pane_added", key=("d", "command")), after=lambda: act("closePane"))
        row("split_down", lambda: stage("split_down", "pane_added", key=("d", "command", "shift")), after=lambda: act("closePane"))
        # Its content is the terminal's first drawn frame: the prompt trace follows only a tab the pane itself asks for.
        row("split_terminal_right", lambda: stage("split_terminal_right", "pane_added", run="new.terminal.right"),
            after=lambda: act("closePane"))
        row("close_pane", lambda: stage("close_pane", "pane_removed", run="closePane"), before=lambda: act("splitRight"))
        act("splitRight")
        time.sleep(1)
        flip = iter(["resizePaneRight", "resizePaneLeft"] * self.rounds)
        row("resize_divider", lambda: stage("resize_divider", "resized", run=next(flip), content="none"), at_frame=True)
        row("zoom_pane", lambda: stage("zoom_pane", "zoom", run="toggleSplitZoom", content="none"), rounds=self.rounds + self.rounds % 2)
        if made(self.rows["zoom_pane"]) % 2:  # a row cut short left the pane zoomed
            act("toggleSplitZoom")
        row("move_tab", lambda: stage("move_tab", "pane_added", run="tab.moveToNewSplit"), before=lambda: act("newSurface"),
            after=lambda: act("closePane"))
        act("closePane")
        time.sleep(0.5)
        names = iter(f"stages {index}" for index in range(10_000))
        row("rename", lambda: stage("rename", "name", run="renameWorkspace", content="none", name=next(names)))
        act("renameWorkspace", name="bench")
        # Workspaces: a new one and its close, then switches to one never shown (cold), back to one parked a moment
        # ago (warm), and back after more workspaces were shown than the app keeps parked (evicted).
        row("new_workspace", lambda: stage("new_workspace", "workspace", key=("n", "command")),
            after=lambda: self.close_workspace())
        go(bench)
        time.sleep(1)
        # A person switches with the sidebar's own shortcuts (`goToWorkspace` as a person's run opens the palette):
        # Cmd-number to a workspace this window never showed (cold), the previous and next workspace back and forth
        # (warm: parked a moment ago), and back to the bench workspace after more were shown than the app keeps parked.
        others = [ref for ref in getattr(arm, "created", []) if ref not in (bench, far)]
        for index in range(1, self.rounds + 1):
            self.row_once("switch_workspace_cold", lambda index=index: self.switch_stage("switch_workspace_cold", "selectWorkspaceByNumber", index=index))
            go(bench)
            time.sleep(0.4)
        beside = stage("switch_workspace_warm_setup", "workspace", run="prevSidebarTab")  # not a row: it shows the neighbour once
        neighbour = beside.get("workspace") if applied(beside) else None
        if neighbour and neighbour != bench:
            for _ in range(self.rounds):
                self.row_once("switch_workspace_warm", lambda: self.switch_stage("switch_workspace_warm", "nextSidebarTab"))
                self.row_once("switch_workspace_warm", lambda: self.switch_stage("switch_workspace_warm", "prevSidebarTab"))
            crowd = others[:EVICTED_CROWD]
            if len(crowd) >= 10:
                for _ in range(EVICTED_ROUNDS):
                    for ref in crowd:
                        go(ref)
                    go(neighbour)
                    time.sleep(0.5)
                    self.row_once("switch_workspace_evicted", lambda: self.switch_stage("switch_workspace_evicted", "nextSidebarTab"))
                    go(neighbour)
                    time.sleep(0.4)
        self.close_rows()
        go(bench)
        time.sleep(1)
        self.chromium()
        # The rows added on 2026-12-07 (action_stage_rows.py), unless the run asked for the older rows only.
        which = getattr(arm.opts, "stage_rows", "default")
        if which != "core":
            import action_stage_rows
            self.left_out = action_stage_rows.Rows(self).run(which) or ""
        return self.rows

    def chromium(self):
        """Splits and closes in a workspace that holds a Chromium pane (Aziz's recording of 2026-12-06 23:32: Cmd-D,
        Shift-Cmd-D and Cmd-W beside a chat, browser panes and New Tab pages were visibly slow): a Chromium page to the
        right of the bench pane, then, from that page's pane, each split and the Cmd-W that closes what it made.

        The page is a Chromium tab (`openBrowser.chromium`) moved to a split of its own (`tab.moveToNewSplit`, staged:
        its reply names the kind of content the focused pane then shows). Unless that kind is `chromium` and the
        focused tab is the one opened here, no round runs and each row is `no_rounds` with the app's own words. Each
        round starts from that tab again: a close that left the keyboard elsewhere is followed by `tab.focus`, and a
        tab that can not be focused ends the rows with an `error`."""
        arm, stage = self.arm, self.stage
        before = self.panes()
        opened = arm.act("openBrowser.chromium", url=arm.pages.url())
        tab = next((str(item) for item in (opened.get("created") or []) if str(item).startswith("tab_")), None)
        moved = None
        if not said(opened):
            time.sleep(2)  # the page loaded: the rows measure the layout beside a live page, not its first load
            moved = stage("chromium_setup", "pane_added", run="tab.moveToNewSplit", target=f"tab:{tab}" if tab else None, focus=False)
        error = chromium_beside(opened, moved)
        if not error and not tab:
            error = f"openBrowser.chromium named no tab it made: {str(opened)[:160]}"
        if not error and not self.shows(tab):
            error = f"the focused tab is {self.focused_tab()}, not the Chromium tab this setup opened ({tab})"
        if error:
            if tab and not applied(moved):  # still a tab of the bench pane
                arm.act("closeTab", target=f"tab:{tab}", focus=False)
            self.close_panes_since(before)
            for name in CHROMIUM_ROWS:
                self.rows[name] = no_rounds(error)
            arm.say(f"stages chromium rows: no round ran: {error}")
            return
        time.sleep(0.5)
        drift = None
        for index in range(self.rounds):
            for name, key in (("chromium_split_right", ("d", "command")), ("chromium_split_down", ("d", "command", "shift"))):
                # The close runs only on a split that applied: else Cmd-W would close what was there before.
                if not applied(self.row_once(name, lambda name=name, key=key: stage(name, "pane_added", key=key))):
                    continue
                closed = self.row_once("chromium_close_split", lambda: stage("chromium_close_split", "tab_removed", key=("w", "command")))
                if closed.get("content_kind") != "chromium":  # the next round must start in the Chromium pane again
                    arm.act("tab.focus", target=f"tab:{tab}")
                    if not self.shows(tab):
                        drift = (f"after round {index + 1} of {name} the focused pane showed {closed.get('content_kind') or 'no content'} "
                                 f"and the Chromium tab could not be focused again")
                        break
            if drift:
                break
        self.close_rows()
        left = self.close_panes_since(before)
        for name in CHROMIUM_ROWS:
            row = self.rows.get(name)
            if row is None:
                continue
            row["beside"] = "chromium"
            if drift or left:
                row["error"] = (drift or f"the panes this row made were not all closed: {left[0]}")[:240]

    # A row whose rounds are interleaved with another row's keeps its replies until `close_rows`.

    def row_once(self, name: str, body):
        reply = body()
        self.rows.setdefault("_open", {}).setdefault(name, []).append(reply)
        time.sleep(0.4)
        return reply

    def close_rows(self):
        for name, replies in (self.rows.pop("_open", None) or {}).items():
            self.rows[name] = summary(replies)
            row = self.rows[name]
            get = lambda stage, row=row: ((row.get("stages_ms") or {}).get(stage) or {}).get("p50")  # noqa: E731
            self.arm.say(f"stages {name}: turn {get('commit')} ms, chrome {get('chrome')} ms, content {get('content')} ms, "
                         f"focus {get('focus')} ms, dominant {(row.get('dominant') or {}).get('stage')}"
                         + (f", missed {row['missed']}" if row.get("missed") else ""))

    def close_workspace(self):
        """The staged close of the workspace Cmd-N just made (the one the window shows), kept as its own row."""
        self.rows.setdefault("_open", {}).setdefault("close_workspace", []).append(
            self.stage("close_workspace", "workspace", run="closeWorkspace", confirm=True))


# (the row, what it expects, its key, the row of the Cmd-W that undoes it)
LAUNCH_ROWS = (("launch_split_right", "pane_added", ("d", "command"), "launch_close_split"),
               ("launch_split_down", "pane_added", ("d", "command", "shift"), "launch_close_split"),
               ("launch_new_tab", "tab", ("t", "command"), "launch_close_tab"))


def timeline(replies: list) -> list:
    """[seconds since the launch, input wait, turn, chrome] of each round that ran, in order (pure)."""
    out = []
    for r in replies:
        if isinstance(r, dict) and isinstance(r.get("stages_ms"), dict):
            out.append([r.get("since_launch_s"), r.get("input_wait_ms"), r["stages_ms"].get("commit"), r["stages_ms"].get("chrome")])
    return out


def measure_launch(arm, began: float, seconds: float = 120.0) -> dict:
    """Layout actions in the first `seconds` after a relaunch on the saved session (`began`: time.monotonic() when the
    launch started), while the session comes back and its agents reconnect: Cmd-D, Shift-Cmd-D, Cmd-T and the Cmd-W
    that undoes each, round after round until the window ends. {row: summary + timeline}, or {"error"}."""
    if not getattr(arm, "bench_ws", None):
        return {"error": "no bench workspace"}
    driver = Driver(arm, 1)
    arm.act("goToWorkspace", workspace=arm.bench_ws)
    replies: dict = {}
    misses = 0
    while time.monotonic() - began < seconds and misses < 6:
        for name, expect, key, undo in LAUNCH_ROWS:
            steps = [(name, expect, key)]
            while steps:
                row, wanted, press = steps.pop(0)
                reply = driver.stage(row, wanted, key=press)
                if isinstance(reply, dict):
                    reply["since_launch_s"] = round(time.monotonic() - began, 1)
                if not isinstance(reply, dict) or reply.get("refused") or reply.get("error") or reply.get("missing"):
                    misses += 1
                replies.setdefault(row, []).append(reply)
                time.sleep(0.3)
                # The Cmd-W runs only on a create that applied: else it would close what was there before.
                if row == name and applied(reply):
                    steps.append((undo, "tab_removed", ("w", "command")))
    rows = {name: dict(summary(values), timeline=timeline(values)) for name, values in replies.items()}
    for name, row in rows.items():
        get = lambda stage, row=row: ((row.get("stages_ms") or {}).get(stage) or {})  # noqa: E731
        arm.say(f"stages {name}: {row.get('ran')} rounds in the first {seconds:g} s, wait p50 {(row.get('input_wait_ms') or {}).get('p50')} "
                f"max {(row.get('input_wait_ms') or {}).get('max')} ms, turn p50 {get('commit').get('p50')} max {get('commit').get('max')} ms, "
                f"chrome p50 {get('chrome').get('p50')} max {get('chrome').get('max')} ms")
    return rows


def measure(arm, rounds: int, notes: dict | None = None) -> dict:
    """Every row on `arm` (a large-session Arm after its actions phase): {row: summary}, or {"error"}. `notes`, when
    given, gets `not_run`: why the added rows were not attempted on this build (they are no rows then)."""
    if not getattr(arm, "bench_ws", None):
        return {"error": "no bench workspace"}
    probe = arm.call("debug.action_stages", {"expect": "tab"}, timeout=30)
    if "expect and one of run, key" not in str(probe.get("error") or ""):
        return {"error": f"this build has no debug.action_stages: {str(probe)[:200]}"}
    driver = Driver(arm, rounds)
    try:
        rows = driver.run()
    except Exception as error:  # noqa: BLE001  the rows so far are still the report
        driver.close_rows()
        rows = dict(driver.rows, error=f"{type(error).__name__}: {error}")
    driver.close_rows()
    if notes is not None and driver.left_out:
        notes["not_run"] = driver.left_out
    return rows
