"""The terminal Codex: an inline TUI drawn as Codex draws it, and the hooks Codex fires.

What cmux reads from a terminal Codex, this does too:

- the hooks cmux's `codex` shim hands it (`hooks.py`), each event with Codex's payload, in order:
  SessionStart, UserPromptSubmit, PreToolUse, PermissionRequest, PostToolUse, SubagentStart,
  SubagentStop, PreCompact, PostCompact, Stop and SessionEnd;
- the OSC title: a braille spinner while it works, `Action Required` while it asks, else the folder;
- the screen: the `›` composer, `• Working (12s • esc to interrupt)` above it, `•`/`└` history
  cells, the approval prompt ending in `Press enter to confirm or esc to cancel`;
- the `notify` program of its config (`agent-turn-complete` JSON as its last argument), and OSC 9
  notifications when `tui.notifications` is on.

History scrolls in a region above a fixed live area (status, composer, footer). Without a
terminal (`exec`, tests) the same cells print as plain lines.
"""
from __future__ import annotations

import codecs
import json
import os
import re
import signal
import subprocess
import sys
import time

from . import content, hooks, rollout, scenarios
from .core import Answer, log
from .engine import Engine
from .turns import CONTEXT_WINDOW, VERSION, shell_script

SPINNER = "⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏"
ANSI = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]|\x1b\][^\x07]*\x07")
BOLD, DIM, ITALIC, RESET = "\x1b[1m", "\x1b[2m", "\x1b[3m", "\x1b[0m"
GREEN, RED, CYAN, MAGENTA, YELLOW = "\x1b[32m", "\x1b[31m", "\x1b[36m", "\x1b[35m", "\x1b[33m"
INTERRUPTED = ("Conversation interrupted - tell the model what to do differently. Something went wrong? "
               "Hit `/feedback` to report the issue.")


def visible(s):
    return ANSI.sub("", s)


def wrap(text, width, first="", rest=""):
    """Word-wrapped lines of `text`, the first behind `first` and the others behind `rest`."""
    out = []
    for para in (text or "").split("\n"):
        prefix = first if not out else rest
        room = max(10, width - len(visible(prefix)))
        if not para:
            out.append(prefix.rstrip())
            continue
        line = ""
        for word in para.split(" "):
            while len(word) > room:
                if line:
                    out.append(prefix + line)
                    prefix, room, line = rest, max(10, width - len(visible(rest))), ""
                out.append(prefix + word[:room])
                prefix, room = rest, max(10, width - len(visible(rest)))
                word = word[room:]
            if not line:
                line = word
            elif len(line) + 1 + len(word) <= room:
                line += " " + word
            else:
                out.append(prefix + line)
                prefix, room, line = rest, max(10, width - len(visible(rest))), word
        out.append(prefix + line)
    return out


def elapsed_text(secs):
    secs = int(secs)
    if secs < 60:
        return "%ds" % secs
    if secs < 3600:
        return "%dm %02ds" % (secs // 60, secs % 60)
    return "%dh %02dm %02ds" % (secs // 3600, secs % 3600 // 60, secs % 60)


def home_path(p):
    home = os.path.expanduser("~")
    return "~" + p[len(home):] if p == home or p.startswith(home + "/") else p


class Screen:
    """Codex's inline viewport: history above, the live area pinned to the bottom rows."""

    def __init__(self, loop, plain, fd=1):
        self.fd = fd
        self.plain = plain
        self.out = []
        self.live = []
        self.cursor = None  # (row in live, column) for the composer caret
        self.filled = 0
        self.w, self.h = self.size()
        self.region = self.h
        self.title_text = None
        loop.flushers.append(self.flush)

    def size(self):
        try:
            s = os.get_terminal_size(self.fd)
            if not s.columns or not s.lines:
                return 80, 24  # a pty nobody sized yet: what a terminal starts as
            return max(20, s.columns), max(6, s.lines)
        except OSError:
            return 100, 30

    def write(self, s):
        self.out.append(s)

    def flush(self):
        if not self.out:
            return
        data = "".join(self.out).encode("utf-8", "replace")
        self.out = []
        try:
            while data:
                n = os.write(self.fd, data)
                data = data[n:]
        except BlockingIOError:
            pass
        except OSError:
            pass

    def start(self):
        if self.plain:
            return
        self.write("\x1b[?1049l\x1b[2J\x1b[H")
        self.layout(self.live, self.cursor, force=True)

    def stop(self):
        if self.plain:
            return
        self.write("\x1b[r\x1b[?25h\x1b[%d;1H\r\n" % self.h)
        self.flush()

    def history(self, lines):
        if self.plain:
            for line in lines:
                self.write(visible(line) + "\n")
            return
        for line in lines:
            if self.filled < self.region:
                self.filled += 1
                self.write("\x1b[%d;1H\x1b[2K%s%s" % (self.filled, line, RESET))
            else:
                self.write("\x1b[%d;1H\n\r\x1b[2K%s%s" % (self.region, line, RESET))
        self.place_cursor()

    def layout(self, live, cursor=None, force=False):
        """Redraw the live area; a taller one first scrolls history up to make room."""
        self.live, self.cursor = list(live), cursor
        if self.plain:
            return
        w, h = self.size()
        resized = (w, h) != (self.w, self.h)
        self.w, self.h = w, h
        region = max(1, h - len(self.live))
        if region < self.region and self.filled > region:
            shift = self.filled - region
            self.write("\x1b[1;%dr\x1b[%d;1H" % (self.region, self.region) + "\n" * shift)
            self.filled = region
        if region > self.region:
            # A shorter live area leaves its old top rows to history: blank them, or the last
            # status line stays on screen after the turn ends.
            for i in range(self.region + 1, region + 1):
                self.write("\x1b[%d;1H\x1b[2K" % i)
        if region != self.region or force or resized:
            self.region = region
            self.write("\x1b[1;%dr" % region)
            self.filled = min(self.filled, region)
        for i in range(self.region + 1, h + 1):
            k = i - self.region - 1
            line = self.live[k] if k < len(self.live) else ""
            self.write("\x1b[%d;1H\x1b[2K%s%s" % (i, line, RESET))
        self.place_cursor()

    def place_cursor(self):
        if self.plain:
            return
        if self.cursor is None:
            self.write("\x1b[?25l")
            return
        row, col = self.cursor
        self.write("\x1b[%d;%dH\x1b[?25h" % (self.region + 1 + row, col + 1))

    def title(self, text):
        if text == self.title_text:
            return
        self.title_text = text
        if not self.plain:
            self.write("\x1b]0;%s\x07" % text)

    def osc9(self, text):
        if not self.plain:
            self.write("\x1b]9;%s\x07" % text.replace("\x07", " ").replace("\x1b", " ")[:240])


class Modal:
    """An approval or a question at the bottom, as Codex asks it."""

    def __init__(self, turn, rid, kind, lines, options, thread):
        self.turn, self.rid, self.kind, self.lines, self.options = turn, rid, kind, lines, options
        self.thread = thread
        self.selected = 0


class Tui(Engine):
    def __init__(self, loop, opts, argv_info):
        Engine.__init__(self, loop, opts)
        self.info = argv_info
        self.interactive = bool(opts.get("interactive")) and os.isatty(0) and os.isatty(1)
        self.plain = not os.isatty(1) or bool(opts.get("plain"))
        self.screen = Screen(loop, self.plain)
        self.cwd = os.path.realpath(opts.get("cwd") or os.getcwd())
        self.project = os.path.basename(self.cwd) or self.cwd
        self.config = hooks.load_config(self.home, argv_info.get("overrides", []), argv_info.get("enable", []),
                                        argv_info.get("disable", []))
        self.configure(self.config)
        self.hooks = hooks.Runner(loop, hooks.load_hooks(self.config, self.home), self.cwd)
        self.thread = None
        self.composer = ""
        self.modal = None
        self.queue_prompts = []
        self.stream = {}  # agent message id -> [pending text, lines shown]
        self.reasoning = {}
        self.label = "Working"
        self.frame = 0
        self.busy_since = None
        self.tick_timer = None
        self.ctrl_c_at = 0.0
        self.closing = False
        self.exit_code = 0
        self.stop_hook_active = False
        self.turns_done = 0
        self.notified = []
        self.decoder = codecs.getincrementaldecoder("utf-8")("replace")
        self.saved_tty = None
        self.fps = max(0.5, float(os.environ.get("CODEX_EMU_FPS") or 2))
        self.notifications = bool(hooks.get(self.config, "tui.notifications")) or os.environ.get("CODEX_EMU_OSC9") == "1"
        self.approve_after = opts.get("approve_after")
        self.json_events = bool(opts.get("json"))
        self.wake_r = None

    # The status timer stops while Codex waits on the person (an approval or a question).
    @property
    def modal(self):
        return getattr(self, "_modal", None)

    @modal.setter
    def modal(self, m):
        now = time.monotonic()
        old = getattr(self, "_modal", None)
        if m is not None and old is None:
            self.paused_at = now
        elif m is None and old is not None and getattr(self, "paused_at", None) is not None:
            if self.busy_since is not None:
                self.busy_since += now - self.paused_at
            self.paused_at = None
        self._modal = m

    def busy_elapsed(self):
        end = getattr(self, "paused_at", None) or time.monotonic()
        return max(0.0, end - (self.busy_since or end))

    # -- startup and exit ------------------------------------------------------------------------
    def start(self, first_prompt=None, source="startup"):
        model = hooks.get(self.config, "model") or self.opts.get("model")
        self.thread = self.new_thread(self.cwd, model)
        # `codex exec` never stops to ask (its default policy is `never`); the TUI asks on request.
        default = "never" if not self.opts.get("interactive") else "on-request"
        self.thread.approval = self.info.get("approval") or hooks.get(self.config, "approval_policy") or default
        if self.interactive:
            self.raw_mode()
            self.loop.reader(0, self.on_input)
        self.signals()
        self.screen.start()
        self.header()
        self.redraw()
        self.event({"type": "thread.started", "thread_id": self.thread.id})
        self.fire("SessionStart", {"source": source})
        if first_prompt:
            self.loop.later(0.05, lambda: self.submit(first_prompt))

    def raw_mode(self):
        try:
            import termios
            import tty
            self.saved_tty = termios.tcgetattr(0)
            tty.setraw(0)
            attrs = termios.tcgetattr(0)
            attrs[1] |= termios.OPOST | termios.ONLCR
            termios.tcsetattr(0, termios.TCSANOW, attrs)
        except Exception as e:
            log("raw mode unavailable: %s" % e)
            self.saved_tty = None

    def restore_tty(self):
        if self.saved_tty is not None:
            try:
                import termios
                termios.tcsetattr(0, termios.TCSADRAIN, self.saved_tty)
            except Exception:
                pass
            self.saved_tty = None

    def signals(self):
        r, w = os.pipe()
        os.set_blocking(r, False)
        os.set_blocking(w, False)
        self.wake_r = r
        try:
            signal.set_wakeup_fd(w)
        except (ValueError, OSError):
            return
        self.pending_signals = []
        for sig in (signal.SIGWINCH, signal.SIGTERM, signal.SIGHUP, signal.SIGINT):
            try:
                signal.signal(sig, lambda n, f: self.pending_signals.append(n))
            except (ValueError, OSError):
                pass
        self.loop.reader(r, self.on_signal)

    def on_signal(self):
        try:
            os.read(self.wake_r, 512)
        except OSError:
            pass
        sigs, self.pending_signals = self.pending_signals, []
        for n in sigs:
            if n == signal.SIGWINCH:
                self.redraw()
            elif n == signal.SIGINT:
                self.key_ctrl_c()
            else:
                self.quit(0)

    def quit(self, code=0):
        if self.closing:
            return
        self.closing = True
        self.exit_code = code
        if self.thread and self.thread.turn:
            self.cancel(self.thread)
        self.modal = None
        self.redraw()
        self.fire("SessionEnd", {"reason": "exit"}, done=lambda outs: self.finish())
        self.loop.later(4.0, self.finish)

    def finish(self):
        if getattr(self, "_finished", False):
            return
        self._finished = True
        self.screen.title("")
        self.screen.stop()
        self.restore_tty()
        if self.thread and self.thread.rollout and not self.plain:
            sys.stderr.write("To continue this session, run codex resume %s\n" % self.thread.id)
        self.loop.stop()

    # -- hooks -------------------------------------------------------------------------------------
    def base_payload(self, event, turn=None, thread=None):
        t = thread or self.thread
        p = {"session_id": t.id, "transcript_path": t.rollout.path if t.rollout else None, "cwd": t.cwd,
             "hook_event_name": event, "model": t.model,
             "permission_mode": "bypassPermissions" if t.approval == "never" else "default"}
        if turn is not None:
            p["turn_id"] = turn.id
        return p

    def fire(self, event, fields, turn=None, done=None, tool=None, thread=None):
        p = self.base_payload(event, turn, thread)
        p.update(fields)
        self.hooks.fire(event, p, done, tool)

    def hook_wait(self, turn, event, fields, tool=None):
        """Fire `event` for a turn task, which waits (`Answer`) until every hook answered."""
        self.next_token = getattr(self, "next_token", 0) + 1
        token = "hook-%d" % self.next_token
        self.fire(event, fields, turn=turn, tool=tool,
                  done=lambda outs: turn.task and turn.task.answer(outs, token))
        return token

    def tool_call(self, item):
        """(tool_name, tool_input) of an item as Codex names it in hooks."""
        kind = item.get("type")
        if kind == "commandExecution":
            return "Bash", {"command": shell_script(item.get("command") or "")}
        if kind == "fileChange":
            return "apply_patch", {"command": patch_text(item, self.cwd)}
        if kind == "mcpToolCall":
            return "mcp__%s__%s" % (item.get("server"), item.get("tool")), item.get("arguments") or {}
        return None, None

    def pre_tool(self, ctx, item):
        if ctx.thread is not self.thread or not self.hooks.has("PreToolUse"):
            return None
        name, args = self.tool_call(item)
        if not name:
            return None
        token = self.hook_wait(ctx.turn, "PreToolUse", {"tool_name": name, "tool_input": args, "tool_use_id": item["id"]},
                               tool=name)
        outputs = yield Answer(token)
        for o in outputs or []:
            hso = o.get("hookSpecificOutput") or {}
            if hso.get("permissionDecision") == "deny" or o.get("decision") == "block":
                return hso.get("permissionDecisionReason") or o.get("reason") or "Blocked by a PreToolUse hook"
        return None

    def post_tool(self, ctx, item):
        if ctx.thread is not self.thread or not self.hooks.has("PostToolUse"):
            return None
        name, args = self.tool_call(item)
        if not name:
            return None
        response = {"output": item.get("aggregatedOutput"), "exit_code": item.get("exitCode")} if name == "Bash" else \
            {"success": item.get("status") == "completed"}
        token = self.hook_wait(ctx.turn, "PostToolUse", {"tool_name": name, "tool_input": args, "tool_use_id": item["id"],
                                                         "tool_response": response}, tool=name)
        yield Answer(token)
        return None

    def notify_program(self, turn):
        argv = hooks.get(self.config, "notify")
        if not isinstance(argv, list) or not argv or not all(isinstance(a, str) for a in argv):
            return
        payload = json.dumps({"type": "agent-turn-complete", "thread-id": turn.thread.id, "turn-id": turn.id,
                              "cwd": turn.thread.cwd, "input-messages": [turn.prompt],
                              "last-assistant-message": turn.last_message or None})
        try:
            proc = subprocess.Popen(argv + [payload], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                    stderr=subprocess.DEVNULL, start_new_session=True, close_fds=True)
            self.notified = [p for p in self.notified if p.poll() is None] + [proc]
        except OSError as e:
            log("notify program did not start: %s" % e)

    # -- input -------------------------------------------------------------------------------------
    def on_input(self):
        try:
            data = os.read(0, 4096)
        except (BlockingIOError, InterruptedError):
            return
        except OSError:
            data = b""
        if not data:
            self.loop.drop_reader(0)
            return
        text = self.decoder.decode(data)
        i = 0
        while i < len(text):
            c = text[i]
            if c == "\x1b":
                seq = text[i + 1:i + 3]
                if seq in ("[A", "OA"):
                    self.key_move(-1)
                    i += 3
                    continue
                if seq in ("[B", "OB"):
                    self.key_move(1)
                    i += 3
                    continue
                if seq[:1] in ("[", "O"):
                    j = i + 2
                    while j < len(text) and not text[j].isalpha() and text[j] != "~":
                        j += 1
                    i = j + 1
                    continue
                self.key_esc()
            elif c in ("\r", "\n"):
                self.key_enter()
            elif c in ("\x7f", "\x08"):
                if not self.modal:
                    self.composer = self.composer[:-1]
            elif c == "\x03":
                self.key_ctrl_c()
            elif c == "\x04":
                if not self.composer and not self.modal:
                    self.quit(0)
            elif c == "\x15":
                self.composer = ""
            elif c >= " ":
                if self.modal:
                    self.key_modal(c)
                else:
                    self.composer += c
            i += 1
        self.redraw()

    def key_move(self, d):
        if self.modal:
            self.modal.selected = (self.modal.selected + d) % len(self.modal.options)

    def key_esc(self):
        if self.modal:
            return self.answer_modal(self.modal.options[-1][2], esc=True)
        if self.thread.turn is not None:
            self.cancel(self.thread)

    def key_enter(self):
        if self.modal:
            return self.answer_modal(self.modal.options[self.modal.selected][2])
        text, self.composer = self.composer.strip(), ""
        if text:
            self.submit(text)

    def key_ctrl_c(self):
        if self.modal:
            return self.answer_modal(self.modal.options[-1][2], esc=True)
        if self.composer:
            self.composer = ""
        elif self.thread.turn is not None:
            self.cancel(self.thread)
        elif time.monotonic() - self.ctrl_c_at < 2.0:
            self.quit(0)
        else:
            self.ctrl_c_at = time.monotonic()
        self.redraw()

    def key_modal(self, c):
        for i, (_, key, _) in enumerate(self.modal.options):
            if c.lower() == key or c == str(i + 1):
                return self.answer_modal(self.modal.options[i][2])

    # -- prompts and turns ------------------------------------------------------------------------
    def submit(self, text):
        t = self.thread
        if text.startswith("/"):
            if self.command(text):
                return
        self.user_cell(text)
        if t.turn is not None:
            # Enter during a turn steers it (Codex reads the input at its next step).
            self.steer(t, text)
            return
        self.fire("UserPromptSubmit", {"prompt": text}, turn=None,
                  done=lambda outs: self.prompt_accepted(text, outs))
        self.busy_since = time.monotonic()
        self.label = "Working"
        self.ticking()
        self.redraw()

    def prompt_accepted(self, text, outputs):
        for o in outputs or []:
            if o.get("decision") == "block":
                self.busy_since = None
                self.cells(["%s■ %s%s" % (RED, o.get("reason") or "The prompt was blocked by a hook.", RESET)])
                self.redraw()
                return self.after_turn(None)
        if self.thread.turn is None and not self.closing:
            self.begin(self.thread, text)

    def command(self, text):
        name, _, rest = text[1:].partition(" ")
        if name in ("quit", "exit"):
            self.quit(0)
            return True
        if name == "status":
            u = self.thread.usage()
            self.cells(["• %sStatus%s" % (BOLD, RESET),
                        "  └ model %s · session %s · %s tokens used · %d%% context left" % (
                            self.thread.model, self.thread.id, u["total"]["totalTokens"], self.context_left())])
            return True
        if name in ("help", "scenarios"):
            self.cells(["• %sScenarios%s" % (BOLD, RESET)] + ["  " + line for line in scenarios.help_text().splitlines()])
            return True
        if name == "new":
            self.thread = self.new_thread(self.cwd, self.thread.model)
            self.cells(["", "%s• New session %s%s" % (DIM, self.thread.id, RESET)])
            self.fire("SessionStart", {"source": "clear"})
            return True
        if name == "goal" and rest:
            if rest in ("clear", "pause", "resume"):
                if self.thread.goal:
                    self.set_goal(self.thread, None if rest == "clear" else {"status": "paused" if rest == "pause" else "active"})
                    if rest == "resume" and self.thread.turn is None:
                        self.begin(self.thread, self.thread.goal["objective"], kind="goal")
                return True
            self.set_goal(self.thread, {"objective": rest, "status": "active"})
            if self.thread.turn is None:
                self.busy_since = time.monotonic()
                self.begin(self.thread, rest, kind="goal")
            return True
        if name == "compact":
            if self.thread.turn is None:
                self.busy_since = time.monotonic()
                self.begin(self.thread, "compact", kind="command", scenario="compact")
            return True
        return False

    def turn_started(self, turn):
        if self.busy_since is None:
            self.busy_since = time.monotonic()
        self.label = "Working"
        self.final_shown = False
        self.event({"type": "turn.started"})
        self.ticking()
        self.redraw()

    def turn_completed(self, turn):
        for item_id in list(self.stream):
            self.flush_stream(item_id, final=True)
        if turn.status == "interrupted":
            self.cells(["%s■ %s%s" % (RED, INTERRUPTED, RESET)])
            self.event({"type": "turn.failed", "error": {"message": "interrupted"}})
            return self.idle(turn, stop=False)
        if turn.status == "failed":
            f = turn.failure or {}
            self.cells(wrap(f.get("message") or "The turn failed.", self.screen.w, RED + "■ ", RED + "  "))
            self.event({"type": "turn.failed", "error": {"message": f.get("message")}})
        else:
            self.event({"type": "turn.completed", "usage": {"input_tokens": turn.thread.total["inputTokens"],
                                                            "cached_input_tokens": turn.thread.total["cachedInputTokens"],
                                                            "output_tokens": turn.thread.total["outputTokens"]}})
        if turn.kind == "command":
            return self.idle(turn, stop=False)
        # Codex's Stop: a hook may keep the turn going with its reason.
        self.fire("Stop", {"stop_hook_active": self.stop_hook_active,
                           "last_assistant_message": turn.last_message or None}, turn=turn,
                  done=lambda outs: self.stopped(turn, outs))

    def stopped(self, turn, outputs):
        for o in outputs or []:
            if o.get("decision") == "block" and o.get("reason") and not self.closing:
                self.stop_hook_active = True
                self.cells(["%s• Stop hook: %s%s" % (DIM, o["reason"], RESET)])
                self.begin(self.thread, o["reason"])
                return
        self.stop_hook_active = False
        self.idle(turn, stop=True)

    def idle(self, turn, stop):
        if self.thread.turn is not None:
            return
        self.busy_since = None
        self.redraw()
        if turn.status == "completed":
            self.notify_program(turn)
            if self.notifications:
                self.screen.osc9("Agent turn complete: %s" % (turn.last_message or "")[:200])
        if turn.kind in ("prompt", "goal"):
            self.after_turn(turn)

    def after_turn(self, turn):
        """Scripted runs: the next prompt after `--idle` seconds, or exit after the last."""
        self.turns_done += 1
        script = self.opts.get("script")
        if not script:
            return
        if self.turns_done < script["turns"]:
            self.loop.later(script["idle"], lambda: self.thread.turn is None and not self.closing and self.submit(script["prompt"]))
        elif script["exit"]:
            self.loop.later(min(1.0, script["idle"]), lambda: self.quit(0 if turn is None or turn.status == "completed" else 1))

    # -- what the turn says, as history cells -----------------------------------------------------
    def cells(self, lines):
        if self.json_events:
            return  # `codex exec --json` prints its events and nothing else
        self.screen.history(lines)

    def header(self):
        w = min(self.screen.w, 72) - 2
        rows = [" >_ Codex (v%s) · emulated" % VERSION, "",
                " model:     %s %s   /model to change" % (self.thread.model, self.thread.effort or "medium"),
                " directory: %s" % home_path(self.cwd)]
        lines = ["╭" + "─" * w + "╮"]
        for r in rows:
            lines.append("│" + (BOLD + r + RESET if r.startswith(" >_") else r)[:w + 20] + " " * max(0, w - len(r)) + "│")
        lines.append("╰" + "─" * w + "╯")
        lines += ["", "  %sTo get started, describe a task or try one of these commands:%s" % (DIM, RESET),
                  "  /status - show current session configuration",
                  "  /goal - set a goal to keep pursuing",
                  "  /scenarios - what a prompt can make this Codex do", ""]
        self.cells(lines)

    def user_cell(self, text):
        self.cells([""] + wrap(text, self.screen.w, DIM + "› " + RESET, "  ") + [""])

    def event(self, obj):
        if self.json_events:
            self.screen.write(json.dumps(obj) + "\n")

    def exec_item(self, item):
        """An item as `codex exec --json` prints it (exec_events.rs: snake_case, `item_N` ids), or None."""
        ids = self.__dict__.setdefault("exec_ids", {})
        if item.get("id") not in ids:
            ids[item.get("id")] = "item_%d" % len(ids)
        base = {"id": ids[item.get("id")]}
        kind = item.get("type")
        status = {"inProgress": "in_progress"}.get(item.get("status"), item.get("status") or "completed")
        if kind == "agentMessage":
            return dict(base, type="agent_message", text=item.get("text") or "")
        if kind == "reasoning":
            return dict(base, type="reasoning", text="\n\n".join(item.get("summary") or []))
        if kind == "commandExecution":
            return dict(base, type="command_execution", command=item.get("command"),
                        aggregated_output=item.get("aggregatedOutput") or "", exit_code=item.get("exitCode"),
                        status=status)
        if kind == "fileChange":
            return dict(base, type="file_change", status="failed" if status == "declined" else status,
                        changes=[{"path": c.get("path"), "kind": (c.get("kind") or {}).get("type", "update")}
                                 for c in item.get("changes") or []])
        if kind == "mcpToolCall":
            return dict(base, type="mcp_tool_call", server=item.get("server"), tool=item.get("tool"),
                        arguments=item.get("arguments"), result=item.get("result"), error=item.get("error"),
                        status=status)
        if kind == "webSearch":
            return dict(base, type="web_search", query=item.get("query") or "")
        if kind == "collabAgentToolCall":
            return dict(base, type="collab_tool_call", tool=item.get("tool"), sender_thread_id=item.get("senderThreadId"),
                        receiver_thread_ids=item.get("receiverThreadIds") or [], prompt=item.get("prompt"),
                        status=status)
        return None

    def root_item(self, thread):
        return thread is self.thread

    def w_item_started(self, turn, thread, item):
        if self.json_events and self.root_item(thread) and item.get("type") in (
                "commandExecution", "mcpToolCall", "collabAgentToolCall", "fileChange"):
            e = self.exec_item(dict(item, status="inProgress"))
            self.event({"type": "item.started", "item": e})
        if item.get("type") == "contextCompaction" and self.root_item(thread):
            self.fire("PreCompact", {"trigger": "manual" if turn.kind == "command" else "auto",
                                     "custom_instructions": None}, turn=turn)
        if self.root_item(thread) and item.get("type") == "commandExecution":
            self.label = "Running %s" % shell_script(item["command"]).split("\n")[0][:60]
            self.redraw()
        if item.get("type") == "agentMessage" and item.get("phase") == "final_answer" and self.root_item(thread) \
                and not getattr(self, "final_shown", False) and self.busy_since:
            self.final_shown = True
            secs = self.busy_elapsed()
            if secs >= 1:
                label = "─ Worked for %s " % elapsed_text(secs)
                self.cells(["", DIM + label + "─" * max(0, min(self.screen.w, 100) - len(label)) + RESET])

    def w_item_completed(self, turn, thread, item):
        kind = item.get("type")
        if not self.root_item(thread):
            return
        e = self.exec_item(item) if self.json_events else None
        if e is not None:
            self.event({"type": "item.completed", "item": e})
        w = self.screen.w
        if kind == "agentMessage":
            self.flush_stream(item["id"], final=True, text=item.get("text"))
        elif kind == "reasoning":
            self.reasoning.pop(item["id"], None)
            out = []
            for part in item.get("summary") or []:
                head, _, body = part.partition("\n\n")
                out += wrap(head.replace("**", ""), w, DIM + ITALIC + "• ", DIM + ITALIC + "  ")
                if body:
                    out += wrap(body, w, DIM + ITALIC + "  ", DIM + ITALIC + "  ")
            if out:
                self.cells(out + [""])
        elif kind == "commandExecution":
            self.label = "Working"
            self.cells(self.exec_cell(item, w) + [""])
        elif kind == "fileChange":
            self.cells(self.patch_cell(item, w) + [""])
        elif kind == "mcpToolCall":
            args = json.dumps(item.get("arguments") or {}, separators=(",", ":"))
            res = " ".join(b.get("text", "") for b in ((item.get("result") or {}).get("content") or []))
            err = (item.get("error") or {}).get("message")
            self.cells(wrap("%s.%s(%s)" % (item.get("server"), item.get("tool"), args), w, "• " + BOLD + "Called" + RESET + " ", "  ")
                       + ["  " + DIM + "└ " + (RED + err if err else res)[:w - 6] + RESET, ""])
        elif kind == "webSearch":
            self.cells(["• %sSearched%s %s" % (BOLD, RESET, item.get("query") or ""), ""])
        elif kind == "collabAgentToolCall":
            self.cells(self.collab_cell(item, w) + [""])
        elif kind == "contextCompaction":
            self.fire("PostCompact", {"trigger": "manual" if turn.kind == "command" else "auto"}, turn=turn)
            self.cells(["• %sContext compacted%s" % (BOLD, RESET), ""])

    def exec_cell(self, item, w):
        script = shell_script(item.get("command") or "")
        actions = item.get("commandActions") or []
        if item.get("status") == "declined":
            return wrap(script, w, "%s✗ %sDeclined%s " % (RED, BOLD, RESET), "    ") + (
                ["  " + DIM + "└ " + item["aggregatedOutput"] + RESET] if item.get("aggregatedOutput") else [])
        if len(actions) == 1 and actions[0].get("type") in ("read", "search", "listFiles"):
            a = actions[0]
            what = {"read": "Read %s" % a.get("name"), "search": "Search %s in %s" % (a.get("query"), a.get("path")),
                    "listFiles": "List %s" % a.get("path")}[a["type"]]
            return ["• %sExplored%s" % (BOLD, RESET), "  %s└ %s%s" % (DIM, RESET, what)]
        mark = "" if item.get("exitCode") in (0, None) else RED
        lines = wrap(script, w, "• %s%sRan%s " % (mark, BOLD, RESET), "  │ ")
        out = (item.get("aggregatedOutput") or "").rstrip("\n").split("\n")
        out = [o for o in out if o.strip()] or ["(no output)"]
        shown = out if len(out) <= 5 else out[:2] + ["… +%d lines" % (len(out) - 4)] + out[-2:]
        for i, line in enumerate(shown):
            lines.append("  " + DIM + ("└ " if i == 0 else "  ") + line[:w - 6] + RESET)
        return lines

    def patch_cell(self, item, w):
        changes = item.get("changes") or []
        if item.get("status") == "declined":
            return ["%s✗ %sPatch declined%s (%d file%s)" % (RED, BOLD, RESET, len(changes), "" if len(changes) == 1 else "s")]
        stats = []
        for c in changes:
            diff = (c.get("diff") or "").splitlines()
            stats.append((c, sum(1 for d in diff if d.startswith("+")), sum(1 for d in diff if d.startswith("-"))))
        adds, dels = sum(s[1] for s in stats), sum(s[2] for s in stats)
        rel = lambda p: os.path.relpath(p, self.cwd) if p.startswith(self.cwd + "/") else p
        if len(stats) == 1:
            c = stats[0][0]
            verb = "Added" if (c.get("kind") or {}).get("type") == "add" else "Edited"
            lines = ["• %s%s%s %s (%s+%d%s %s-%d%s)" % (BOLD, verb, RESET, rel(c["path"]), GREEN, adds, RESET, RED, dels, RESET)]
        else:
            lines = ["• %sEdited%s %d files (%s+%d%s %s-%d%s)" % (BOLD, RESET, len(stats), GREEN, adds, RESET, RED, dels, RESET)]
        for c, a, d in stats:
            if len(stats) > 1:
                lines.append("  └ %s (%s+%d%s %s-%d%s)" % (rel(c["path"]), GREEN, a, RESET, RED, d, RESET))
            n = 0
            for d_line in (c.get("diff") or "").splitlines():
                if d_line.startswith("@@"):
                    m = re.match(r"@@ -(\d+)", d_line)
                    n = int(m.group(1)) if m else 1
                    continue
                color = GREEN if d_line.startswith("+") else RED if d_line.startswith("-") else DIM
                lines.append("    %s%4d %s%s" % (color, n, d_line[:w - 12], RESET))
                if not d_line.startswith("-"):
                    n += 1
        return lines

    def collab_cell(self, item, w):
        tool = item.get("tool")
        names = []
        for cid in item.get("receiverThreadIds") or []:
            c = self.threads.get(cid)
            names.append(c.nickname if c and c.nickname else cid[:8])
        if tool == "spawnAgent":
            return (["• %sSpawned%s %s %s[%s]%s" % (BOLD, RESET, ", ".join(names) or "agent", DIM, item.get("model") or "", RESET)]
                    + wrap(item.get("prompt") or "", w, "  " + DIM + "└ ", "    " + DIM))
        states = item.get("agentsStates") or {}
        if tool == "wait":
            return ["• %sFinished waiting%s" % (BOLD, RESET)] + [
                "  %s└ %s: %s%s" % (DIM, n, (states.get(cid) or {}).get("status", "running"), RESET)
                for n, cid in zip(names, item.get("receiverThreadIds") or [])]
        if tool == "closeAgent":
            return ["• %sClosed%s %s" % (BOLD, RESET, ", ".join(names))]
        return ["• %s%s%s %s" % (BOLD, tool, RESET, ", ".join(names))]

    def delta(self, turn, thread, kind, item_id, text, extra):
        if not self.root_item(thread):
            return
        if kind == "agentMessage":
            buf = self.stream.setdefault(item_id, ["", 0])
            buf[0] += text
            if "\n" in buf[0]:
                self.flush_stream(item_id)
        elif kind == "reasoning":
            buf = self.reasoning.setdefault(item_id, "") + text
            self.reasoning[item_id] = buf
            m = re.match(r"\*\*(.+?)\*\*", buf)
            if m:
                self.label = m.group(1)[:60]

    def flush_stream(self, item_id, final=False, text=None):
        buf = self.stream.get(item_id)
        if buf is None:
            if final and text:
                buf = self.stream[item_id] = [text, 0]
            else:
                return
        pending = buf[0]
        if final:
            done, buf[0] = pending, ""
        else:
            cut = pending.rfind("\n")
            done, buf[0] = pending[:cut], pending[cut + 1:]
        if done or final:
            lines = []
            for para in done.split("\n"):
                first = "• " if buf[1] == 0 and not lines else "  "
                styled = render_md(para)
                lines += wrap(styled, self.screen.w, first, "  ")
            if lines:
                buf[1] += len(lines)
                self.cells(lines)
        if final:
            self.stream.pop(item_id, None)
            self.cells([""])

    def plan(self, turn, thread, plan, explanation):
        if not self.root_item(thread):
            return
        if self.json_events:  # exec's to-do list item: started on the first plan, then updated
            first = getattr(turn, "exec_plan", None) is None
            turn.exec_plan = self.exec_item({"id": "plan-%s" % turn.id, "type": "agentMessage"})["id"]
            self.event({"type": "item.started" if first else "item.updated",
                        "item": {"id": turn.exec_plan, "type": "todo_list",
                                 "items": [{"text": st["step"], "completed": st["status"] == "completed"} for st in plan]}})
        lines = ["• %sUpdated Plan%s" % (BOLD, RESET)]
        if explanation:
            lines += wrap(explanation, self.screen.w, "  └ " + ITALIC + DIM, "    " + ITALIC + DIM)
        for i, step in enumerate(plan):
            lead = "  └ " if i == 0 and not explanation else "    "
            if step["status"] == "completed":
                lines.append("%s%s✔ %s%s" % (lead, DIM, step["step"], RESET))
            elif step["status"] == "inProgress":
                lines.append("%s%s□ %s%s" % (lead, CYAN + BOLD, step["step"], RESET))
            else:
                lines.append("%s□ %s" % (lead, step["step"]))
        self.cells(lines + [""])

    def w_usage(self, turn, thread):
        if self.root_item(thread):
            self.redraw()

    def context_left(self):
        used = self.thread.context if self.thread else 0
        return max(0, int(100 - 100.0 * used / CONTEXT_WINDOW))

    def goal_changed(self, thread):
        if not self.root_item(thread):
            return
        g = thread.goal
        if g is None:
            self.cells(["%s• Goal cleared%s" % (DIM, RESET), ""])
        else:
            self.cells(["• %sGoal %s%s: %s" % (BOLD, g.get("status"), RESET, g.get("objective")), ""])

    def w_child_started(self, turn, parent, child, task):
        self.fire("SubagentStart", {"agent_id": child.id, "agent_type": child.role, "agent_nickname": child.nickname,
                                    "parent_agent_id": parent.id if parent is not self.thread else None,
                                    "root_session_id": self.thread.id, "prompt": task,
                                    "agent_transcript_path": child.rollout.path if child.rollout else None}, turn=turn)

    def w_child_ended(self, turn, child, status, message):
        parent = self.threads.get(child.parent)
        self.fire("SubagentStop", {"agent_id": child.id, "agent_type": child.role, "agent_nickname": child.nickname,
                                   "parent_agent_id": child.parent if parent is not self.thread else None,
                                   "root_session_id": self.thread.id, "stop_hook_active": False, "status": status,
                                   "last_assistant_message": message,
                                   "agent_transcript_path": child.rollout.path if child.rollout else None}, turn=turn)

    def error_notice(self, turn, thread, message, details, will_retry):
        if self.root_item(thread) and will_retry:
            self.event({"type": "error", "message": message})
            self.cells(["%s⚠ %s%s%s" % (YELLOW, message, (" (%s)" % details) if details else "", RESET)])

    def rate_limits(self, used, resets_at=None):
        return

    # -- approvals and questions ------------------------------------------------------------------
    def request_approval(self, turn, thread, kind, item, reason):
        self.next_token = getattr(self, "next_token", 0) + 1
        rid = "ask-%d" % self.next_token
        name, args = self.tool_call(item)
        who = "" if thread is self.thread else " (%s)" % thread.nickname
        if kind == "fileChange":
            changes = item.get("changes") or []
            lines = ["", "  %sWould you like to make the following edits?%s%s" % (BOLD, RESET, who), ""]
            lines += ["  %sReason:%s %s" % (DIM, RESET, reason), ""]
            lines += ["  %s" % os.path.relpath(c["path"], self.cwd) for c in changes[:6]] + [""]
            options = [("Yes, proceed", "y", "accept"),
                       ("Yes, and don't ask again for these files", "a", "acceptForSession"),
                       ("No, and tell Codex what to do differently", "esc", "cancel")]
            args = dict(args, description=reason)
        else:
            script = shell_script(item.get("command") or "")
            lines = ["", "  %sWould you like to run the following command?%s%s" % (BOLD, RESET, who), ""]
            lines += ["  %sReason:%s %s" % (DIM, RESET, reason), ""]
            lines += wrap(script, self.screen.w, "  $ ", "    ") + [""]
            prefix = " ".join(script.split()[:2])
            options = [("Yes, proceed", "y", "accept"),
                       ("Yes, and don't ask again for commands that start with `%s`" % prefix, "p", "acceptForSession"),
                       ("No, and tell Codex what to do differently", "esc", "cancel")]
            args = dict(args, description=reason)
        self.ask(turn, thread, rid, "approval", lines, options, "PermissionRequest",
                 {"tool_name": name, "tool_input": args, "tool_use_id": item.get("id")},
                 "Approval requested: %s" % (shell_script(item.get("command") or "") if kind != "fileChange" else "edit files"))
        return rid

    def request_permissions(self, turn, thread, reason):
        self.next_token = getattr(self, "next_token", 0) + 1
        rid = "ask-%d" % self.next_token
        lines = ["", "  %sWould you like to grant these permissions?%s" % (BOLD, RESET), "",
                 "  %sReason:%s %s" % (DIM, RESET, reason), "", "  network access", ""]
        options = [("Yes, for this turn", "y", "accept"), ("Yes, for this session", "a", "acceptForSession"),
                   ("No, and tell Codex what to do differently", "esc", "decline")]
        self.ask(turn, thread, rid, "approval", lines, options, "PermissionRequest",
                 {"tool_name": "request_permissions", "tool_input": {"network": {"enabled": True}, "description": reason}},
                 "Approval requested: network access")
        return rid

    def request_question(self, turn, thread, question, choices):
        self.next_token = getattr(self, "next_token", 0) + 1
        rid = "ask-%d" % self.next_token
        questions = [{"id": "q1", "header": "Pick one", "question": question, "isOther": False,
                      "options": [{"label": c, "description": "Start with the %s list" % c.lower()} for c in choices]}]
        lines = ["", "  %s%s%s" % (BOLD, question, RESET), ""]
        options = [(c, str(i + 1), c) for i, c in enumerate(choices)]
        self.ask(turn, thread, rid, "question", lines, options, "PreToolUse",
                 {"tool_name": "request_user_input", "tool_input": {"questions": questions}, "tool_use_id": rid},
                 "Question: %s" % question)
        return rid

    def ask(self, turn, thread, rid, kind, lines, options, event, fields, note):
        def shown(outputs):
            for o in outputs or []:
                d = ((o.get("hookSpecificOutput") or {}).get("decision") or {}).get("behavior")
                if d in ("allow", "deny") and kind == "approval":
                    return self.loop.later(0, lambda: turn.task and turn.task.answer(
                        "accept" if d == "allow" else "decline", rid))
            if turn.task is None or turn.task.done:
                return
            self.modal = Modal(turn, rid, kind, lines, options, thread)
            if self.plain:  # no live area to draw it in: the ask goes into the log as it would show
                self.cells(list(lines) + ["  %d. %s" % (i + 1, o[0]) for i, o in enumerate(options)] + [""])
            if self.notifications:
                self.screen.osc9(note)
            if self.approve_after is not None and kind == "approval":
                self.loop.later(float(self.approve_after), lambda: self.modal and self.modal.rid == rid and self.answer_modal("accept"))
            elif self.approve_after is not None:
                self.loop.later(float(self.approve_after), lambda: self.modal and self.modal.rid == rid and self.answer_modal(options[0][2]))
            self.redraw()

        self.fire(event, fields, turn=turn, tool=fields.get("tool_name"), done=shown)

    def answer_modal(self, decision, esc=False):
        m, self.modal = self.modal, None
        if m is None:
            return
        if m.kind == "question":
            self.cells(["%s• %s%s → %s" % (DIM, visible(m.lines[1]).strip(), RESET, decision if not esc else "(dismissed)"), ""])
            m.turn.task and m.turn.task.answer(None if esc else decision, m.rid)
        else:
            grant = m.lines[1:2] and "grant these permissions" in m.lines[1]
            said = {"accept": "%s✔ You %s this time%s" % (GREEN, "granted the permissions" if grant else
                                                           "approved Codex to run", RESET),
                    "acceptForSession": "%s✔ You %s for this session%s" % (GREEN, "granted the permissions" if grant
                                                                            else "approved Codex", RESET)}.get(
                decision, "%s✗ You did not approve the request%s" % (RED, RESET))
            self.cells([said, ""])
            m.turn.task and m.turn.task.answer(decision, m.rid)
            if decision == "cancel" and self.thread.turn is m.turn:
                self.cancel(self.thread)
        self.redraw()

    def cancel(self, thread):
        if self.modal and self.modal.turn.thread is thread:
            self.modal = None
        Engine.cancel(self, thread)

    # -- the live area -----------------------------------------------------------------------------
    def ticking(self):
        if self.tick_timer is None and self.busy_since is not None:
            self.tick_timer = self.loop.later(1.0 / self.fps, self.tick)

    def tick(self):
        self.tick_timer = None
        if self.busy_since is None:
            return self.redraw()
        self.frame += 1
        self.redraw()
        self.ticking()

    def redraw(self):
        w = self.screen.w
        if self.modal:
            self.screen.title("Action Required · %s" % self.project)
            m = self.modal
            live = list(m.lines)
            for i, (label, key, _) in enumerate(m.options):
                mark = "› " if i == m.selected else "  "
                live.append("%s%s%d. %s (%s)%s" % (mark, CYAN if i == m.selected else "", i + 1, label, key, RESET))
            live += ["", "  " + DIM + ("Press enter to confirm or esc to cancel" if m.kind == "approval"
                                       else "enter to submit answer · esc to dismiss") + RESET]
            return self.screen.layout([visible_cut(x, w) for x in live], None)
        live = []
        if self.busy_since is not None:
            spin = SPINNER[self.frame % len(SPINNER)]
            self.screen.title("%s %s" % (spin, self.project))
            live.append("%s•%s %s%s%s %s(%s • esc to interrupt)%s" % (CYAN, RESET, BOLD, self.label, RESET, DIM,
                                                                      elapsed_text(self.busy_elapsed()), RESET))
        else:
            self.screen.title(self.project)
        live.append("")
        if self.composer:
            text = self.composer[-(w - 4):]
            live.append("› " + text)
            cursor = (len(live) - 1, 2 + len(text))
        else:
            live.append("› " + DIM + "Ask Codex to do anything" + RESET)
            cursor = (len(live) - 1, 2)
        live.append("")
        hint = "ctrl + c again to quit" if time.monotonic() - self.ctrl_c_at < 2.0 else "? for shortcuts"
        right = "%d%% context left" % self.context_left()
        live.append("  " + DIM + hint + " " * max(1, w - 4 - len(hint) - len(right)) + right + RESET)
        self.screen.layout([visible_cut(x, w) for x in live], cursor if self.interactive else None)


def visible_cut(s, w):
    if len(visible(s)) <= w:
        return s
    out, n, i = [], 0, 0
    while i < len(s) and n < w - 1:
        m = ANSI.match(s, i)
        if m:
            out.append(m.group(0))
            i = m.end()
            continue
        out.append(s[i])
        n += 1
        i += 1
    return "".join(out) + "…"


def render_md(line):
    """A markdown line as Codex's TUI styles it: headings bold, `code` cyan, **bold**."""
    if line.startswith("#"):
        return BOLD + line.lstrip("#").strip() + RESET
    line = re.sub(r"\*\*(.+?)\*\*", BOLD + r"\1" + RESET, line)
    line = re.sub(r"`([^`]+)`", CYAN + r"\1" + RESET, line)
    return line


def patch_text(item, cwd):
    """The apply_patch envelope Codex's hooks carry as the tool's `command`."""
    out = ["*** Begin Patch"]
    for c in item.get("changes") or []:
        kind = (c.get("kind") or {}).get("type", "update")
        path = os.path.relpath(c["path"], cwd) if c["path"].startswith(cwd + "/") else c["path"]
        out.append("*** %s File: %s" % ({"add": "Add", "delete": "Delete"}.get(kind, "Update"), path))
        out += [line for line in (c.get("diff") or "").splitlines()]
    out.append("*** End Patch")
    return "\n".join(out)


def emulator_home_note():
    home = rollout.emulator_home()
    return home or "(none: set CODEX_HOME to an emulator home to keep rollouts)"


__all__ = ["Tui", "content"]
