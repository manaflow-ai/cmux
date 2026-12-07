#!/usr/bin/env python3
"""Everyday pane and tab actions in a heavy session: how long each takes to show, and what the main thread did.

Reported 2026-12-03: opening a split, closing a tab, a new tab, zoom, pane focus and a switch between two browser
tabs lag in a session of about 1,200 workspaces and 900 terminals. scale-fixture-bench.py gates the sidebar at that
scale; this bench measures the actions themselves, in a session that has a lot of everything a person's has
(terminals, browser pages, workspaces, splits, columns, tabs), so a cost that grows with any of them shows.

One tagged bench app (bench_launch.py), one session, measured in three states. The measured workspaces are built
first and stay the same, so the difference between two states is what the rest of the session costs:

  The measured workspaces (perf-stress-session.py's builder, each tab made live in a shown workspace):
    grid    4 columns x 3 rows, two rows split once more: 14 panes, each with 6 tabs (terminal, page, page,
            WebKit page, agent chat, terminal): 84 tabs, 28 Chromium pages;
    strip   --strip-columns columns side by side (New Column), a terminal each, a page in two of them.
  The background (after the `light` state):
    --page-workspaces     workspaces with 2 Chromium pages each;
    --grid-workspaces     workspaces of 3 columns x 2 rows, --grid-terminals terminals per pane, 2 pages;
    --column-workspaces   workspaces of --strip-columns columns;
    --terminal-workspaces terminal workspaces (fewer when the Mac's terminal limit, kern.tty.ptmx_max, is near);
    --workspaces          agent chats, one workspace each (scale-fixture-bench.py's seed: Chiefs, a 160 KB cmux.json),
                          and --held Cloud starts in the making, as in a session with a Cloud chat.

States (--phases), each running every flow:
  light        the measured workspaces only;
  scale        after the background is open, quiet;
  scale_churn  as scale, while --busy-terminals terminals print a line every 20 ms (10 of them behind the grid's
               shown tabs, the rest in hidden workspaces) and --churn-lanes chats flip between working and idle
               four times a second: agents at work elsewhere, as in a real session.
With --sample the flows run once more in the last state under `sample` (phase `sampled`: its call graphs are in
--out, its numbers are not compared: the sampler slows the app).

Flows (every timed press goes through the app's own key path, `debug.key`, or the probe that wraps it):
  idle           5 s with no input                                (frames and stalls: the session's standing cost)
  tab            Cmd-T then Cmd-W on the New Tab page             (`debug.new_tab` bench_open / bench_close)
  terminal       Ctrl-` then Cmd-W on the new terminal            (bench_create new_terminal; close: the pane's tabs)
  split_right    Cmd-D then Cmd-W on the new pane                 (bench_create split_right; close: the pane count)
  split_down     Cmd-Shift-D then Cmd-W on the new pane
  zoom           Cmd-Shift-Return, twice per run, in the 14 panes (frames and stalls)
  pane_focus     Cmd-Option-Right / Down / Left / Up              (`debug.pane_focus`)
  tab_switch     Ctrl-Tab around the pane's 6 tabs                (`debug.tab_switch`, rows by the kind shown)
  browser_switch Ctrl-Tab / Ctrl-Shift-Tab between two Chromium pages
  workspace      goToWorkspace between the grid and the others    (`debug.workspace_switch`)
  new_workspace  Cmd-N                                            (bench_create new_workspace)
  sidebar_scroll the sidebar scrolled down and back with the wheel (`debug.sidebar_wheel`)
  column_focus   Cmd-Option-Right / Left across the strip's columns (`debug.pane_focus`)
  new_column     Ctrl-Cmd-X (New Column) then Cmd-W on it         (bench_create new_column; close: the pane count)

A flow whose timing hook this build does not have (new_column: `bench_create` without a `new_column` command) is
reported as {"not_measured": reason}, with no frame or stall numbers: never as zeros.

Per flow: p50/p95/max of each timed column (`visible_ms`: the first display frame that shows the result; for a new pane
(split_right, split_down, new_column) that is the layout's commit of it, `pane_ms` the first frame with any of it on
screen and `content_ms` the first with its terminal's own picture; `state_ms`:
the socket saw the result, read every 5 ms, an upper bound), the display frames (`debug.frames`: missed refreshes,
the main thread's busy time per frame), the main-thread stalls (`debug.hangs`: count, total, longest gap, and the
frames that stand in the most stall time).

Not a gate: it never fails on a number (exit 1 only when the app does not launch, the session cannot be built, or no
flow could run). Compare two reports of the same host:
  scale-interaction-bench.py compare BEFORE.json AFTER.json

Run on a GUI Mac that nobody uses (it opens over a thousand workspaces; never on a person's Mac). A Mac without a
1600 x 1000 display takes --vdisplay 120 (a virtual main display, as perf-stress-session.py):
  scale-interaction-bench.py run --app "<...>/cmux DEV <tag>.app" --out DIR --json DIR/report.json --vdisplay 120
"""

from __future__ import annotations

import argparse, importlib.util, json, os, signal, subprocess, sys, threading, time, traceback, uuid
from collections import Counter

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

# Columns of a timed row that are milliseconds or frame counts worth a p50/p95/max.
TIMED = ("visible_ms", "key_ms", "confirmed_ms", "committed_ms", "frames_to_visible", "state_ms", "call_ms",
         "apply_ms", "commit_ms", "commit_end_ms", "late_vsyncs", "late_end_vsyncs", "input_ms", "settled_ms",
         "chrome_ms", "page_ms", "cold_ms", "pane_ms", "content_ms")
# Frames of the watchdog's stack samples that say nothing about the cause (the run loop and the app's entry).
PLUMBING = ("start", "NSApplicationMain", "main", "-[NSApplication run]", "CFRunLoopRun", "__CFRunLoopRun",
            "__CFRunLoopDoObservers", "__CFRUNLOOP_IS_", "_DPSNextEvent", "RunCurrentEventLoopInMode",
            "ReceiveNextEventCommon", "_BlockUntilNextEventMatchingListInMode", "CFRunLoopRunSpecific",
            "-[NSApplication(NSEventRouting) _nextEventMatchingEventMask", "__CFRunLoopDoSources0",
            "__CFRunLoopDoSource0", "__CFRunLoopDoBlocks", "_dispatch_main_queue", "_dispatch_client_callout",
            "__CFRunLoopServiceMachPort", "static cmuxApp.main", "static App.main")
# A grid pane's tabs after the terminal it comes with: 6 in all, the last one shown.
GRID_MIX = ("chromium", "chromium", "webkit", "chat", "terminal")
PHASES = ("light", "scale", "scale_churn")


def load(name: str):
    """A sibling script as a module (its file name has hyphens)."""
    spec = importlib.util.spec_from_file_location(name.replace("-", "_"), os.path.join(HERE, name + ".py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def pct(values, q):
    values = sorted(v for v in values if isinstance(v, (int, float)) and not isinstance(v, bool))
    if not values:
        return None
    return round(values[min(len(values) - 1, int(round(q * (len(values) - 1))))], 2)


def stat(values) -> dict:
    """{n, missed, p50, p95, max} of a column where None is a run that never showed its result."""
    return {"n": len(values), "missed": sum(v is None for v in values), "p50": pct(values, .5), "p95": pct(values, .95),
            "max": pct(values, 1)}


def summarize_rows(rows: list) -> dict:
    """{op: {column: stat, errors}} of timed rows; a row's `op` names what it timed (default `run`)."""
    out: dict = {}
    for op in sorted({r.get("op", "run") for r in rows}):
        own = [r for r in rows if r.get("op", "run") == op]
        entry: dict = {"n": len(own)}
        for column in TIMED:
            if any(column in r for r in own):
                entry[column] = stat([r.get(column) for r in own])
        errors = sorted({str(r["error"])[:200] for r in own if r.get("error")})
        if errors:
            entry["errors"] = errors
        out[op] = entry
    return out


def frame_name(frame) -> str:
    """A stack frame of a `debug.hangs` record without its address and offset (`3  cmux  0x1… foo + 12` -> `foo`)."""
    text = str(frame)
    if " + " in text:
        text = text.rsplit(" + ", 1)[0]
    parts = text.split(" 0x", 1)
    if len(parts) == 2 and " " in parts[1]:
        text = parts[1].split(" ", 1)[1]
    return text.strip()[:160]


def stall_frames(records: list, limit: int = 30) -> list:
    """[[frame, ms, stalls]]: the frames that stand in the most stall time (each counted once per stall, the run
    loop's own frames left out). A frame near the top of this list with a cause's name in it is that cause's share."""
    time_in, seen_in = Counter(), Counter()
    for record in records:
        names = {frame_name(f) for f in record.get("frames") or []}
        for name in names:
            if name and not any(name.startswith(p) or p in name[:60] for p in PLUMBING):
                time_in[name] += record.get("duration_ms") or 0
                seen_in[name] += 1
    return [[name, round(ms, 1), seen_in[name]] for name, ms in time_in.most_common(limit)]


def summarize_stalls(reply: dict) -> dict:
    records = [r for r in reply.get("records") or [] if r.get("kind", "stall") == "stall"]
    worst = sorted(records, key=lambda r: -(r.get("duration_ms") or 0))[:3]
    return {"threshold_ms": reply.get("threshold_ms"), "count": reply.get("count"),
            "total_ms": round(reply.get("total_ms") or 0, 1), "max_ms": round(reply.get("max_ms") or 0, 1),
            "max_gap_ms": round(reply.get("max_gap_ms") or 0, 1), "frames_over_8_3ms": reply.get("frames_over_8_3ms"),
            "recorded": len(records), "frames": stall_frames(records),
            "worst": [{"duration_ms": round(r.get("duration_ms") or 0, 1), "cpu_ms": round(r.get("cpu_ms") or 0, 1),
                       "task": r.get("task"), "frames": [frame_name(f) for f in (r.get("frames") or [])[:40]]}
                      for r in worst]}


FRAME_KEYS = ("frames", "refresh_ms", "p50_ms", "p95_ms", "p99_ms", "max_ms", "over_16_7_ms", "missed", "main_p50_ms",
              "main_p95_ms", "main_max_ms", "main_total_ms", "main_over_8_3_ms", "missed_split")


def terminal_room() -> dict:
    """This Mac's terminal limit and the terminals in use: a shell past kern.tty.ptmx_max does not start."""
    try:
        limit = int(subprocess.run(["/usr/sbin/sysctl", "-n", "kern.tty.ptmx_max"], capture_output=True, text=True).stdout.strip())
    except (OSError, ValueError):
        limit = 511  # macOS's default
    try:
        used = sum(1 for name in os.listdir("/dev") if name.startswith("ttys"))
    except OSError:
        used = 0
    return {"limit": limit, "used": used}


def host_memory() -> dict:
    """This Mac's free memory share and swap in use: a state measured while the Mac swaps is not comparable."""
    out: dict = {}
    try:
        text = subprocess.run(["/usr/bin/memory_pressure", "-Q"], capture_output=True, text=True, timeout=20).stdout
        for line in text.splitlines():
            if "free percentage" in line:
                out["free_percent"] = int(line.rsplit(":", 1)[1].strip().rstrip("%"))
        swap = subprocess.run(["/usr/sbin/sysctl", "-n", "vm.swapusage"], capture_output=True, text=True, timeout=20).stdout
        out["swap"] = " ".join(swap.split()[:6])
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        out["error"] = str(error)[:120]
    return out


class Session:
    """The heavy session, built with perf-stress-session.py's builder (`module.Stress`): every tab is made in a shown
    workspace, aimed at its pane by id. Built before the chats are seeded: the builder reads the whole topology per
    step, which is cheap in a session of tens of workspaces only."""

    def __init__(self, module, rpc, app, opts, log):
        self.module, self.app, self.opts, self.log = module, app, opts, log
        self.stress = module.Stress(rpc, log=log, busy_where="elsewhere", allow_chat_fallback=True)
        self.page_kind = "chromium"  # webkit once a Chromium page did not open (a build without it)
        self.chats, self.chat_misses = True, 0
        self.made: Counter = Counter()
        self.notes: list = []
        self.grid = self.base_pane = self.strip = self.strip_pane = None
        self.grid_panes: list = []
        self.pages: list = []
        self.grids: list = []
        self.columns: list = []
        self.terminals: list = []
        self.chat_workspaces: list = []
        self.busy_grid: list = []  # terminal tabs behind the grid's shown tabs
        self.busy_hidden: list = []  # terminal tabs of hidden workspaces
        room = terminal_room()
        self.terminal_limit = max(0, room["limit"] - room["used"] - opts.terminal_reserve)
        self.room = room

    # ----- steps -----

    def note(self, text) -> None:
        text = str(text)[:300]
        if len(self.notes) < 20 and text not in self.notes:
            self.notes.append(text)
            self.log(f"scale-interaction: note: {text}")

    def terminals_left(self) -> int:
        return self.terminal_limit - self.made["terminal"]

    def panes(self, workspace) -> list:
        return [p["id"] for p in self.stress.panes(self.stress.workspace(workspace))]

    def workspace(self):
        """A new terminal workspace, shown; (workspace, its pane)."""
        workspace = self.stress.new_workspace()
        if not workspace:
            raise RuntimeError("a new workspace did not appear")
        self.stress.show(workspace)
        pane = self.module.wait(lambda: (self.panes(workspace) or [None])[0], 30, step=0.05)
        if not pane:
            raise RuntimeError(f"workspace {workspace} has no pane after 30 s")
        self.stress.record_first(workspace, pane)
        self.made["workspace"] += 1
        self.made["terminal"] += 1
        self.made["pane"] += 1
        return workspace, pane

    def tab(self, workspace, pane, kind) -> None:
        if kind == "chromium":
            kind = self.page_kind
        if kind == "chat" and not self.chats:
            return
        try:
            self.stress.add_tab(workspace, pane, kind)
        except RuntimeError as error:
            # One tab that did not open must not end a run of an hour: the counts say what the session has.
            self.made[f"missing_{kind}"] += 1
            self.note(f"a {kind} tab did not open: {error}")
            if kind == "chromium" and self.made["chromium"] == 0 and self.made["missing_chromium"] >= 2:
                self.page_kind = "webkit"
                self.note("Chromium pages do not open in this app: WebKit pages stand in from here")
            return
        asked, tab, fallback = (self.stress.made.get(pane) or [(None, None, False)])[-1]
        if kind == "chat":
            if asked != "chat" or tab is None:
                self.chat_misses += 1
                if self.chat_misses >= 2:
                    self.chats = False
                    self.note("agent chats do not open in this app: the later panes have no chat tab")
                return
            if fallback:
                self.made["chat_as_new_tab_page"] += 1
                return
        self.made[kind] += 1

    def split(self, workspace, pane, verb):
        made = self.stress.split(workspace, pane, verb)
        if made:
            self.made["terminal"] += 1
            self.made["pane"] += 1
        return made

    def column(self, workspace, pane):
        """New Column after `pane`'s column, aimed by id; the new pane, or None."""
        before = set(self.panes(workspace))
        made = None
        for _ in range(3):
            refused = len(self.stress.refusals)
            self.stress.action("newColumn", target=f"pane:{pane}")
            if len(self.stress.refusals) == refused:
                made = self.module.wait(lambda: next((p for p in self.panes(workspace) if p not in before), None), 15, step=0.1)
                break
            # Refused: a workspace shown a moment ago does not have its pane in the window yet. The focus waits
            # until the window has it; then the action is asked again.
            try:
                self.stress.focus_pane(pane)
            except self.module.StressShapeError:
                pass
        if not made:
            self.note(f"New Column made no pane in {workspace} (refusals: {self.stress.refusals[-2:]})")
            return None
        self.stress.record_first(workspace, made)
        self.made["terminal"] += 1
        self.made["pane"] += 1
        self.made["column"] += 1
        return made

    def terminal_tabs(self, workspace, first_only=False) -> list:
        out = []
        for pane in self.stress.panes(self.stress.workspace(workspace)):
            tabs = [t["id"] for t in pane.get("tabs") or [] if t.get("kind") == "terminal" and t.get("id")]
            out += tabs[:1] if first_only else tabs
        return out

    # ----- the two halves -----

    def build_measured(self) -> None:
        try:
            self.stress.size_window()
        except self.module.StressShapeError as error:
            self.note(f"window: {error}")
        # The grid: shown before its first split (a hidden workspace's split is not sized even).
        self.grid, self.base_pane = self.workspace()
        self.stress.build_grid(self.grid)
        self.grid_panes = self.panes(self.grid)
        extra = len(self.grid_panes) - 1
        self.made["terminal"] += extra
        self.made["pane"] += extra
        for index, pane in enumerate(self.grid_panes):
            self.stress.focus_pane(pane)
            for kind in GRID_MIX:
                self.tab(self.grid, pane, kind)
            self.log(f"scale-interaction: grid pane {index + 1}/{len(self.grid_panes)} has {len(self.stress.tabs(self.grid, pane))} tabs")
        # Each pane's first terminal is behind its shown tab: the grid's busy terminals in scale_churn.
        self.busy_grid = self.terminal_tabs(self.grid, first_only=True)[:10]
        # The strip of columns.
        self.strip, self.strip_pane = self.workspace()
        last = self.strip_pane
        for index in range(self.opts.strip_columns - 1):
            new = self.column(self.strip, last)
            if not new:
                break
            last = new
            if index in (0, 2):
                self.tab(self.strip, new, "chromium")
        self.stress.settle_pages("the measured workspaces' pages")

    def attempt(self, what, build) -> None:
        """One background workspace; a step of it that failed is a note, and the build goes on."""
        try:
            build()
        except RuntimeError as error:
            self.made["failed_workspace"] += 1
            self.note(f"{what}: {error}")

    def page_workspace(self) -> None:
        workspace, pane = self.workspace()
        self.pages.append(workspace)
        for _ in range(2):
            self.tab(workspace, pane, "chromium")

    def grid_workspace(self) -> None:
        workspace, first = self.workspace()
        self.grids.append(workspace)
        right = self.split(workspace, first, "splitRight")
        middle = self.split(workspace, first, "splitRight")
        for top in (first, middle, right):
            if top:
                self.split(workspace, top, "splitDown")
        self.stress.action("equalizeSplits", target=f"pane:{first}", settle=0.5)
        panes = self.panes(workspace)
        for pane in panes:
            for _ in range(self.opts.grid_terminals - 1):
                self.tab(workspace, pane, "terminal")
        self.tab(workspace, first, "chromium")
        self.tab(workspace, panes[-1], "webkit")
        self.busy_hidden += self.terminal_tabs(workspace, first_only=True)[:2]

    def column_workspace(self) -> None:
        workspace, last = self.workspace()
        self.columns.append(workspace)
        for _ in range(self.opts.strip_columns - 1):
            new = self.column(workspace, last)
            if not new:
                break
            last = new

    def build_background(self) -> None:
        opts = self.opts
        for index in range(opts.page_workspaces):
            self.attempt(f"page workspace {index}", self.page_workspace)
        self.log(f"scale-interaction: {len(self.pages)} page workspaces")
        per_grid = 6 * opts.grid_terminals
        for index in range(opts.grid_workspaces):
            if self.terminals_left() < per_grid:
                self.note(f"{index} of {opts.grid_workspaces} grid workspaces: this Mac's terminal limit "
                          f"({self.room['limit']}) is near")
                break
            self.attempt(f"grid workspace {index}", self.grid_workspace)
            if (index + 1) % 4 == 0:
                self.log(f"scale-interaction: {index + 1}/{opts.grid_workspaces} grid workspaces")
        for index in range(opts.column_workspaces):
            if self.terminals_left() < opts.strip_columns:
                self.note(f"{index} of {opts.column_workspaces} column workspaces: the terminal limit is near")
                break
            self.attempt(f"column workspace {index}", self.column_workspace)
        self.stress.settle_pages("the background's pages")
        # Terminal workspaces: no topology read per step (hundreds of them), the app's own New Workspace.
        count = min(opts.terminal_workspaces, max(0, self.terminals_left()))
        if count < opts.terminal_workspaces:
            self.note(f"{count} of {opts.terminal_workspaces} terminal workspaces: this Mac's terminal limit is "
                      f"{self.room['limit']} (kern.tty.ptmx_max), {self.room['used']} were in use before the app")
        for index in range(count):
            reply = self.app.action("newTab", focus=False, name=f"scale terminal {index:03d}")
            refs = [str(r) for r in (reply.get("created") or []) if str(r).startswith("ws_")]
            if refs:
                self.terminals.append(refs[0])
                self.made["workspace"] += 1
                self.made["terminal"] += 1
                self.made["pane"] += 1
            elif reply.get("error"):
                self.note(f"terminal workspace {index}: {reply['error']}")
        self.log(f"scale-interaction: {len(self.terminals)} terminal workspaces")

    def start_busy(self) -> int:
        tabs = (self.busy_grid + self.busy_hidden)[:self.opts.busy_terminals]
        for tab in tabs:
            self.stress.make_busy(tab)
        return len(tabs)

    def others(self) -> list:
        """Workspaces of each kind to switch to from the grid."""
        chats = self.chat_workspaces[::max(1, len(self.chat_workspaces) // 3)][:3]
        picks = [self.strip] + self.grids[:1] + self.grids[-1:] + self.pages[:2] + self.columns[:1] + chats + self.terminals[:2]
        return list(dict.fromkeys(p for p in picks if p))

    def summary(self) -> dict:
        return {"made": dict(self.made), "page_kind": self.page_kind, "grid_panes": len(self.grid_panes),
                "page_workspaces": len(self.pages), "grid_workspaces": len(self.grids),
                "column_workspaces": len(self.columns), "terminal_workspaces": len(self.terminals),
                "chat_workspaces": len(self.chat_workspaces), "terminal_limit": self.room,
                "chat_fallbacks": self.stress.chat_fallbacks, "notes": self.notes, "refusals": self.stress.refusals[:12]}


class Bench:
    """The flows, on one app. `app` is scale-fixture-bench's `App` (the control socket)."""

    def __init__(self, app, pid: int, out: str, opts, fixture, session: Session):
        self.app, self.pid, self.out, self.opts, self.fixture, self.session = app, pid, out, opts, fixture, session
        self.window = None
        self.sampling = False
        self.memory: dict = {}  # host memory at the start of each state
        # What `debug.focus` calls the measured workspaces and their first panes (read once, when each is shown).
        self.shown: dict = {}

    # ----- the app's state (the shown window only: no read of the whole session inside a flow) -----

    def call(self, method, params=None, timeout=60) -> dict:
        try:
            reply = self.app.call(method, params, timeout=timeout)
        except (OSError, ValueError) as error:
            return {"error": f"{method}: {error}"}
        return reply if isinstance(reply, dict) else {"error": f"{method}: no reply"}

    def focus(self) -> dict:
        windows = self.call("debug.focus").get("windows") or []
        return windows[0] if windows else {}

    def panes(self) -> list:
        return self.focus().get("topology") or []

    def focused_pane(self) -> dict:
        state = self.focus()
        panes, model = state.get("topology") or [], state.get("model") or {}
        # The layout's focused pane, or the focus model's (the same pane, by whichever id the topology lists).
        wanted = {state.get("layout_focused_pane"), model.get("pane"), model.get("resolved_pane")} - {None}
        for pane in panes:
            if pane.get("pane") in wanted:
                return pane
        return panes[0] if len(panes) == 1 else {}

    def wait(self, check, seconds, step=0.05):
        deadline = time.monotonic() + seconds
        while time.monotonic() < deadline:  # bench harness: a bounded poll of the app's socket
            try:
                value = check()
            except Exception:  # noqa: BLE001  the app may be mid-change
                value = None
            if value:
                return value
            time.sleep(step)  # bench harness: the poll interval
        return None

    def key(self, key, modifiers) -> dict:
        return self.call("debug.key", {"key": key, "modifiers": modifiers, "window": self.window}, timeout=20)

    def run_action(self, name, **args) -> dict:
        """An action as the person's, on what has focus."""
        return self.session.stress.action(name, args or None, timeout=30) or {}

    def missing_create(self, command) -> str | None:
        """Why this build cannot time `bench_create` `command`, or None when it can. The app answers a command it does
        not know with "command: one of ..." and does nothing, so asking with no command is a read with no effect."""
        error = str(self.call("debug.new_tab", {"action": "bench_create", "command": "", "window": 0}, timeout=20).get("error") or "")
        known = [c.strip() for c in error.split("one of", 1)[1].split(",")] if "one of" in error else []
        if not known or command in known:
            return None
        return f"not measured on this build: debug.new_tab bench_create has no {command} command (it has {', '.join(known)})"

    def created(self, command, **params) -> dict:
        row = self.call("debug.new_tab", {"action": "bench_create", "command": command, "window": 0, **params}, timeout=30)
        return {k: v for k, v in row.items() if k in TIMED or k == "error"}

    def timed(self, press, changed, what, seconds=3.0) -> dict:
        """`press()`, timed until `changed()` holds (the socket read every 5 ms: an upper bound of a few ms over
        the app's own time, no frame)."""
        start = time.monotonic()
        reply = press()
        call_ms = round((time.monotonic() - start) * 1000, 2)
        done = self.wait(changed, seconds, step=0.005)
        row = {"call_ms": call_ms, "state_ms": round((time.monotonic() - start) * 1000, 2) if done else None}
        if not done:
            row["error"] = f"no change within {seconds} s after {what}: {str(reply)[:120]}"
        return row

    def timed_key(self, key, modifiers, changed, seconds=3.0) -> dict:
        return self.timed(lambda: self.key(key, modifiers), changed, "+".join(modifiers + [key]), seconds)

    # ----- where a flow runs -----

    def learn(self, name, workspace, pane) -> None:
        """Shows `workspace` with `pane` focused (the builder's ids, through the whole topology: only before the
        session is large) and keeps what `debug.focus` calls them."""
        self.session.stress.show(workspace)
        self.session.stress.focus_pane(pane)
        time.sleep(0.5)  # the switch's own frames end
        state = self.focus()
        self.shown[name] = {"workspace": workspace, "pane": pane, "shown_as": state.get("workspace"),
                            "focused_as": state.get("layout_focused_pane"), "panes": len(state.get("topology") or [])}

    def go(self, name) -> bool:
        """The measured workspace `name` shown and its first pane focused, read from the shown window only."""
        place = self.shown[name]
        if self.focus().get("workspace") != place["shown_as"]:
            self.session.stress.action("goToWorkspace", {"workspace": place["workspace"]})
            self.wait(lambda: self.focus().get("workspace") == place["shown_as"], 15)
        if self.focus().get("layout_focused_pane") != place["focused_as"]:
            self.session.stress.action("pane.focus", target=f"pane:{place['pane']}")
            self.wait(lambda: self.focus().get("layout_focused_pane") == place["focused_as"], 10)
        time.sleep(0.6)  # the switch's own frames end before a flow starts
        state = self.focus()
        return state.get("workspace") == place["shown_as"] and state.get("layout_focused_pane") == place["focused_as"]

    # ----- one measured flow -----

    def measured(self, phase: str, name: str, body) -> dict:
        spins = [self.fixture.spin_ratio() for _ in range(self.fixture.CONTENTION_SPINS)]
        self.call("debug.hangs", {"clear": True, "limit": 0})
        time.sleep(0.3)  # the clear's own turn ends
        self.call("debug.hangs", {"clear": True, "limit": 0})
        sampler = None
        if self.sampling:
            path = os.path.join(self.out, f"sample-{phase}-{name}.txt")
            sampler = subprocess.Popen(["/usr/bin/sample", str(self.pid), "120", "2", "-file", path],
                                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            time.sleep(1.0)  # the sampler attaches before the flow starts
        self.call("debug.frames", {"action": "start"})
        started = time.monotonic()
        try:
            rows = body() or []
        except Exception as error:  # noqa: BLE001  one flow's failure must not lose the others' numbers
            rows = [{"op": "run", "error": f"{type(error).__name__}: {error}"}]
        time.sleep(0.8)  # the last action's frames and follow-up work land before the reads
        seconds = round(time.monotonic() - started, 2)
        frames = self.call("debug.frames", {"action": "stop"})
        stalls = summarize_stalls(self.call("debug.hangs", {"limit": 128}, timeout=120))
        if sampler:
            sampler.send_signal(signal.SIGINT)  # sample writes what it has when interrupted
            try:
                sampler.wait(90)
            except subprocess.TimeoutExpired:
                sampler.kill()
        spins += [self.fixture.spin_ratio() for _ in range(self.fixture.CONTENTION_SPINS)]
        result = {"seconds": seconds, "ops": summarize_rows(rows), "frames": {k: frames.get(k) for k in FRAME_KEYS if k in frames},
                  "stalls": stalls, "contention": self.fixture.contention_factor(spins), "rows": rows}
        ops = "; ".join(f"{op} " + ", ".join(f"{c} p50 {v['p50']} p95 {v['p95']}" for c, v in entry.items()
                                              if c in ("visible_ms", "state_ms", "commit_ms") and isinstance(v, dict))
                        for op, entry in result["ops"].items())
        main_ms = frames.get("main_total_ms")
        share = f" ({main_ms / (seconds * 10):.0f}% of the time)" if isinstance(main_ms, (int, float)) and seconds else ""
        print(f"scale-interaction: {phase}/{name}: {ops} | main {main_ms or 0:.0f} ms in {seconds} s{share}, "
              f"missed {frames.get('missed')}, stalls {stalls['count']} ({stalls['total_ms']} ms, gap {stalls['max_gap_ms']} ms)",
              flush=True)
        return result

    # ----- flows -----

    def flow_idle(self) -> list:
        time.sleep(5)  # the flow: no input
        return []

    def flow_tab(self) -> list:
        rows = []
        for _ in range(self.opts.runs):
            for op, action in (("open", "bench_open"), ("close", "bench_close")):
                row = self.call("debug.new_tab", {"action": action, "window": 0}, timeout=20)
                rows.append({"op": op, **{k: v for k, v in row.items() if k in TIMED or k == "error"}})
                time.sleep(0.35)  # the page settles before the next press
        return rows

    def flow_terminal(self) -> list:
        rows = []
        for _ in range(self.opts.runs):
            rows.append({"op": "open", **self.created("new_terminal")})
            time.sleep(0.5)  # the new terminal's shell starts
            pane = self.focused_pane()
            before, tabs = pane.get("selected"), pane.get("tab_count") or 0
            rows.append({"op": "close", **self.timed_key("w", ["command"], lambda: (lambda p: p.get("selected") != before
                                                         and (p.get("tab_count") or 0) < tabs)(self.focused_pane()))})
            time.sleep(0.35)  # the close's teardown before the next press
        return rows

    def flow_split(self, command: str) -> list:
        rows = []
        for _ in range(self.opts.runs):
            count = len(self.panes())
            rows.append({"op": "split", **self.created(command)})
            time.sleep(0.6)  # the split's motion ends and the shell starts
            if len(self.panes()) <= count:
                rows.append({"op": "close_pane", "state_ms": None, "error": "the split made no pane"})
                continue
            rows.append({"op": "close_pane", **self.timed_key("w", ["command"], lambda: len(self.panes()) <= count)})
            time.sleep(0.6)  # the close's motion ends
        return rows

    def flow_zoom(self) -> list:
        rows = []
        for _ in range(self.opts.runs):
            for op in ("zoom", "unzoom"):
                start = time.monotonic()
                reply = self.key("return", ["command", "shift"])
                row = {"op": op, "call_ms": round((time.monotonic() - start) * 1000, 2)}
                if reply.get("error"):
                    row["error"] = str(reply["error"])
                rows.append(row)
                time.sleep(0.6)  # the zoom's motion ends
        return rows

    def recorded(self, method: str, key: str, press, presses: int = 0) -> list:
        """Rows of a `SwitchFrameTimer` method (`debug.tab_switch`, ...) recorded while `press(i)` runs."""
        self.call(method, {"action": "start"})
        for index in range(presses or self.opts.runs * 2):
            press(index)
            time.sleep(0.25)  # each switch shows and commits before the next
        reply = self.call(method, {"action": "stop"})
        rows = [{"op": str(r.get("kind") or "run"), **{k: v for k, v in r.items() if k in TIMED}}
                for r in reply.get(key) or [] if isinstance(r, dict)]
        return rows or [{"op": "run", "commit_ms": None, "error": f"{method} recorded no row: {str(reply)[:160]}"}]

    def flow_pane_focus(self) -> list:
        # Right, down, left, up: around four panes and back to the first.
        keys = ("right", "down", "left", "up")
        return self.recorded("debug.pane_focus", "moves", lambda i: self.key(keys[i % 4], ["command", "option"]),
                             presses=-(-self.opts.runs * 2 // 4) * 4)

    def flow_tab_switch(self) -> list:
        # Whole turns of the pane's tabs: each kind is shown as often, and the pane ends on the tab it began on.
        tabs = int(self.focused_pane().get("tab_count") or 6)
        turns = -(-max(self.opts.runs * 2, tabs * 2) // tabs)
        return self.recorded("debug.tab_switch", "switches", lambda i: self.key("tab", ["control"]), presses=turns * tabs)

    def flow_browser_switch(self) -> list:
        # The pane shows its first page (tab 2): Ctrl-Tab shows the second page, Ctrl-Shift-Tab the first again.
        return self.recorded("debug.tab_switch", "switches",
                             lambda i: self.key("tab", ["control"] + (["shift"] if i % 2 else [])))

    def flow_workspace(self) -> list:
        grid = self.shown["grid"]["workspace"]
        targets = [ref for ref in self.session.others() if ref != grid] or [grid]
        return self.recorded("debug.workspace_switch", "switches", lambda i: self.session.stress.action(
            "goToWorkspace", {"workspace": grid if i % 2 else targets[(i // 2) % len(targets)]}))

    def flow_new_workspace(self) -> list:
        rows = []
        for _ in range(max(2, self.opts.runs // 2)):
            rows.append({"op": "new", **self.created("new_workspace")})
            time.sleep(0.6)  # the new workspace's terminal starts before the next press
        return rows

    def flow_sidebar_scroll(self) -> list:
        for dy in (-40, 40):
            for _ in range(30):
                self.call("debug.sidebar_wheel", {"x": 120, "y": 400, "dy": dy, "count": 3})
                time.sleep(0.05)  # the wheel's pace
        return []

    def flow_column_focus(self) -> list:
        # To the last column and back: the strip scrolls to show each.
        steps = max(1, self.shown["strip"]["panes"] - 1)
        keys = ["right"] * steps + ["left"] * steps
        return self.recorded("debug.pane_focus", "moves", lambda i: self.key(keys[i % len(keys)], ["command", "option"]),
                             presses=len(keys) * 2)

    def flow_new_column(self) -> list:
        rows = []
        for _ in range(max(2, self.opts.runs // 2)):
            count = len(self.panes())
            # The key through the app's key path, timed by display frames (`bench_create`), as the splits are: the socket's
            # pane count (`state_ms`) saw the model, never a frame.
            rows.append({"op": "new_column", **self.created("new_column")})
            time.sleep(0.7)  # the column's motion ends and the shell starts
            if len(self.panes()) <= count:
                continue
            rows.append({"op": "close_column", **self.timed_key("w", ["command"], lambda: len(self.panes()) <= count)})
            time.sleep(0.7)  # the close's motion ends
        return rows

    def phase(self, name: str) -> dict:
        flows: dict = {}
        only = set(filter(None, (self.opts.flows or "").split(",")))
        self.memory[name] = host_memory()
        print(f"scale-interaction: {name}: host memory {json.dumps(self.memory[name])}", flush=True)

        def run(flow, body, where="grid", before=None, after=None, needs=None):
            if only and flow not in only:
                return
            missing = self.missing_create(needs) if needs else None
            if missing:
                # No numbers at all: a flow that timed nothing must never read as a flow that cost nothing.
                flows[flow] = {"not_measured": missing}
                print(f"scale-interaction: {name}/{flow}: NOT MEASURED: {missing}", flush=True)
                return
            if not self.go(where):
                flows[flow] = {"error": f"the {where} workspace did not show with its first pane focused"}
                print(f"scale-interaction: {name}/{flow}: SKIPPED: {flows[flow]['error']}", flush=True)
                return
            if before:
                before()
            flows[flow] = self.measured(name, flow, body)
            if after:
                after()
            # A flow that left a pane or a zoom behind changes what the next flow measures: say so.
            flows[flow]["panes_after"] = len(self.panes())

        run("idle", self.flow_idle)
        run("tab", self.flow_tab)
        run("terminal", self.flow_terminal)
        run("split_right", lambda: self.flow_split("split_right"))
        run("split_down", lambda: self.flow_split("split_down"))
        run("zoom", self.flow_zoom)
        run("pane_focus", self.flow_pane_focus)
        run("tab_switch", self.flow_tab_switch)
        if not self.opts.no_browser:
            # Tab 9 is the pane's last tab (selectSurfaceByNumber): the terminal the grid shows.
            run("browser_switch", self.flow_browser_switch,
                before=lambda: (self.run_action("selectSurfaceByNumber", index=2), time.sleep(0.8)),
                after=lambda: (self.run_action("selectSurfaceByNumber", index=9), time.sleep(0.5)))
        run("workspace", self.flow_workspace)
        run("new_workspace", self.flow_new_workspace)
        run("sidebar_scroll", self.flow_sidebar_scroll)
        run("column_focus", self.flow_column_focus, where="strip")
        run("new_column", self.flow_new_column, where="strip", needs="new_column")
        return flows


def run(opts) -> dict:
    from bench_launch import BenchApp, LaunchError

    fixture, module = load("scale-fixture-bench"), load("perf-stress-session")
    log = lambda line: print(line, flush=True)  # noqa: E731
    report: dict = {"host": os.uname().nodename, "app": opts.app, "runs": opts.runs, "churn_lanes": opts.churn_lanes,
                    "wanted": {k: getattr(opts, k) for k in ("workspaces", "terminal_workspaces", "page_workspaces",
                                                             "grid_workspaces", "grid_terminals", "column_workspaces",
                                                             "strip_columns", "busy_terminals", "held", "vdisplay")},
                    "phases": {}}
    display = None
    if opts.vdisplay:
        try:
            display = module.start_vdisplay(opts.vdisplay, opts.out, opts.vdisplay_hold)
        except module.StressShapeError as error:
            report["error"] = str(error)
            return report
    bench_app = BenchApp(opts.app, out=opts.out, config=fixture.big_config(opts.config_bytes),
                         log_name="app-scale-interaction.log", window=(40, 40, 1440, 900),
                         env={"CMUX_NEXT_HANG_THRESHOLD_MS": str(opts.stall_threshold_ms)})
    try:
        bench_app.launch(timeout=240)
    except LaunchError as error:
        report["error"] = f"app did not launch: {error.reason}: {error.report.get('detail', '')}"
        if display:
            display.terminate()  # the helper this script started, by its process
        return report
    session = None
    try:
        app = fixture.App(bench_app.socket)
        session = Session(module, module.socket_rpc(bench_app.socket), app, opts, log)
        bench = Bench(app, bench_app.process.pid, opts.out, opts, fixture, session)
        bench.window = ((app.call("debug.windows").get("windows") or [{}])[0]).get("id")
        started = time.monotonic()
        session.build_measured()
        bench.learn("strip", session.strip, session.strip_pane)
        bench.learn("grid", session.grid, session.base_pane)
        report["measured"] = {"seconds": round(time.monotonic() - started, 1), "shown": bench.shown}
        report["session"] = session.summary()
        print(f"scale-interaction: measured workspaces built: {json.dumps(report['session']['made'])}", flush=True)
        time.sleep(3)  # the build's own work settles
        phases = [p for p in opts.phases.split(",") if p]
        if "light" in phases:
            report["phases"]["light"] = bench.phase("light")
        if set(phases) & {"scale", "scale_churn"}:
            started = time.monotonic()
            session.build_background()
            mixed_s = round(time.monotonic() - started, 1)
            sessions = [str(uuid.uuid4()) for _ in range(opts.workspaces)]
            seeded = {"chiefs": opts.chiefs, "sessions": sessions, "held": opts.held}
            report["fixture_lanes"] = app.call("debug.scale_fixture", seeded)
            chat_start = time.monotonic()
            session.chat_workspaces, errors = fixture.open_workspaces(app, sessions, chat_start + opts.seed_timeout)
            report["seed"] = {"chat_workspaces": len(session.chat_workspaces), "errors": errors, "mixed_seconds": mixed_s,
                              "chat_seconds": round(time.monotonic() - chat_start, 1)}
            report["fixture"] = app.call("debug.scale_fixture", seeded)
            report["session"] = session.summary()
            print(f"scale-interaction: seeded {json.dumps(report['seed'])} {json.dumps(report['session']['made'])}", flush=True)
            time.sleep(8)  # the seed's own flushes settle before the first flow
            if "scale" in phases:
                report["phases"]["scale"] = bench.phase("scale")
            stop = threading.Event()
            thread = None
            if "scale_churn" in phases:
                report["busy_terminals"] = session.start_busy()

                def churn():
                    while not stop.wait(0.25):  # four flips a second until the run ends
                        try:
                            app.call("debug.scale_fixture", {"tick": opts.churn_lanes}, timeout=30)
                        except (OSError, ValueError):
                            pass

                if opts.churn_lanes > 0:
                    thread = threading.Thread(target=churn, daemon=True)
                    thread.start()
                time.sleep(2)  # the terminals' loops start
            try:
                if "scale_churn" in phases:
                    report["phases"]["scale_churn"] = bench.phase("scale_churn")
                if opts.sample:
                    bench.sampling = True
                    report["phases"]["sampled"] = bench.phase("sampled")
            finally:
                stop.set()
                if thread:
                    thread.join(5)
        elif opts.sample:
            bench.sampling = True
            report["phases"]["sampled"] = bench.phase("sampled")
        report["host_memory"] = bench.memory
        return report
    except Exception as error:  # noqa: BLE001  the report keeps what was measured before the failure
        report["error"] = f"{type(error).__name__}: {error}"
        report["traceback"] = traceback.format_exc()[-3000:]
        if session:
            report["session"] = session.summary()
        return report
    finally:
        if session:
            session.stress.close()
        bench_app.stop()
        if display:
            display.terminate()  # the helper this script started, by its process


# ----- compare -----

def headline(flow: dict) -> dict:
    """The numbers of one flow that a comparison shows: {label: value}."""
    out: dict = {}
    if flow.get("not_measured"):
        return {"not measured on this build": "yes"}
    for op, entry in (flow.get("ops") or {}).items():
        for column in ("visible_ms", "state_ms", "commit_ms", "page_ms"):
            if isinstance(entry.get(column), dict):
                out[f"{op} {column} p50"] = entry[column]["p50"]
                out[f"{op} {column} p95"] = entry[column]["p95"]
    frames, stalls = flow.get("frames") or {}, flow.get("stalls") or {}
    seconds, main_ms = flow.get("seconds"), frames.get("main_total_ms")
    # The main thread's busy share of the flow's time: flows of different lengths compare.
    out["main thread busy %"] = round(main_ms / (seconds * 10), 1) if isinstance(main_ms, (int, float)) and seconds else None
    out["main max ms/frame"] = round(frames["main_max_ms"], 1) if isinstance(frames.get("main_max_ms"), (int, float)) else None
    out["missed refreshes"] = frames.get("missed")
    out["stalls"] = stalls.get("count")
    out["stall ms"] = stalls.get("total_ms")
    out["longest gap ms"] = stalls.get("max_gap_ms")
    return out


def compare(before: dict, after: dict) -> str:
    lines = ["| | before | after |", "| --- | --- | --- |"]
    for key in ("made", "page_kind", "chat_workspaces", "terminal_workspaces", "notes"):
        x, y = (before.get("session") or {}).get(key), (after.get("session") or {}).get(key)
        lines.append(f"| session {key} | {json.dumps(x)} | {json.dumps(y)} |")
    lines.append(f"| host memory | {json.dumps(before.get('host_memory'))} | {json.dumps(after.get('host_memory'))} |")
    names = list(dict.fromkeys(list(before.get("phases") or {}) + list(after.get("phases") or {})))
    for phase in names:
        if phase == "sampled":
            continue  # under the sampler: call graphs, no numbers
        a, b = (before.get("phases") or {}).get(phase), (after.get("phases") or {}).get(phase)
        lines.append(f"\n## {phase}\n")
        lines.append("| flow | metric | before | after | change |")
        lines.append("| --- | --- | ---: | ---: | ---: |")
        for flow in list(dict.fromkeys(list(a or {}) + list(b or {}))):
            left, right = headline((a or {}).get(flow) or {}), headline((b or {}).get(flow) or {})
            for label in list(dict.fromkeys(list(left) + list(right))):
                x, y = left.get(label), right.get(label)
                change = ""
                if isinstance(x, (int, float)) and isinstance(y, (int, float)) and x:
                    change = f"{(y - x) / x * 100:+.0f}%"
                lines.append(f"| {flow} | {label} | {'' if x is None else x} | {'' if y is None else y} | {change} |")
    return "\n".join(lines)


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    sub = ap.add_subparsers(dest="command", required=True)
    runp = sub.add_parser("run")
    runp.add_argument("--app", required=True)
    runp.add_argument("--tag", help="unused: the app's own name gives the tag (the fleet entry passes it)")
    runp.add_argument("--out", required=True)
    runp.add_argument("--json", required=True)
    runp.add_argument("--workspaces", type=int, default=1100, help="agent chats, one workspace each")
    runp.add_argument("--terminal-workspaces", type=int, default=150)
    runp.add_argument("--page-workspaces", type=int, default=10, help="workspaces with 2 Chromium pages each")
    runp.add_argument("--grid-workspaces", type=int, default=12, help="workspaces of 3 columns x 2 rows")
    runp.add_argument("--grid-terminals", type=int, default=3, help="terminals per pane of a grid workspace")
    runp.add_argument("--column-workspaces", type=int, default=4)
    runp.add_argument("--strip-columns", type=int, default=6, help="columns of the strip and of each column workspace")
    runp.add_argument("--terminal-reserve", type=int, default=40,
                      help="terminals left free under kern.tty.ptmx_max for the flows' own")
    runp.add_argument("--held", type=int, default=1, help="Cloud starts in the making (debug.scale_fixture held)")
    runp.add_argument("--chiefs", type=int, default=5)
    runp.add_argument("--config-bytes", type=int, default=160_000)
    runp.add_argument("--seed-timeout", type=float, default=900)
    runp.add_argument("--runs", type=int, default=8, help="timed runs of each action per phase")
    runp.add_argument("--busy-terminals", type=int, default=30, help="terminals that print in scale_churn")
    runp.add_argument("--churn-lanes", type=int, default=50, help="chats flipped four times a second in scale_churn")
    runp.add_argument("--stall-threshold-ms", type=int, default=33, help="the watchdog samples a stall from this long")
    runp.add_argument("--phases", default=",".join(PHASES))
    runp.add_argument("--flows", help="only these flows, comma separated")
    runp.add_argument("--no-browser", action="store_true", help="skip the Chromium flow")
    runp.add_argument("--sample", action="store_true",
                      help="the flows once more in the last state under `sample` (call graphs in --out)")
    runp.add_argument("--vdisplay", type=float, default=0,
                      help="first make a 1920 x 1200 virtual main display at this refresh (Hz)")
    runp.add_argument("--vdisplay-hold", type=float, default=10800, help="the virtual display's own lifetime (s)")
    cmp = sub.add_parser("compare")
    cmp.add_argument("before")
    cmp.add_argument("after")
    opts = ap.parse_args(argv)
    if opts.command == "compare":
        with open(opts.before) as a, open(opts.after) as b:
            print(compare(json.load(a), json.load(b)))
        return 0
    os.makedirs(opts.out, exist_ok=True)
    # A cancel or a dropped connection ends through run()'s finally: the app and the virtual display end with it.
    for number in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(number, lambda signum, _frame: sys.exit(128 + signum))
    report = run(opts)
    with open(opts.json, "w") as f:
        json.dump(report, f, indent=1)
    measured = sum(1 for flows in report["phases"].values() for flow in flows.values() if "ops" in flow)
    print(f"SCALE-INTERACTION {json.dumps({'phases': list(report['phases']), 'flows': measured, 'seed': report.get('seed'), 'made': (report.get('session') or {}).get('made'), 'error': report.get('error')})}",
          flush=True)
    if report.get("error"):
        print(f"scale-interaction: ERROR: {report['error']}\n{report.get('traceback', '')}", flush=True)
        return 1
    return 0 if measured else 1


if __name__ == "__main__":
    sys.exit(main())
