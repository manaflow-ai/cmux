#!/usr/bin/env python3
"""Quit gamut (CMUX-630): every way cmux NEXT ends, on a published build.

Leo, 2026-11-16: "What about this? Have we ran the gamut? Tested settled ui fast?". One fresh home per run
(fresh_home_launch_smoke.py's environment); each round sets up one STATE, ends the app by one PATH, opens it again
into the same HOME and reads three things:

  survives   the state's workspaces come back after the reopen.
  first      ms from the relaunched process's start to its first window frame (`first_window_frame_committed`).
  settled    ms from the process's start to the last launch region shown (`reveal.sidebar`, `reveal.tabs` and
             `reveal.pane`). A region shown by its deadline instead of its data (`reveal.<region>.by_deadline`) is
             pop-in: the round says so.
The agent-chat states (stream, idle, midturn, queued, tool, long) and their prior-chat-live number are gone with the
agent chats they drove (`cmux agents chat` is not available in this build).

PATHs (only release control methods and the OS, so a NIGHTLY runs it):
  dock       the quit Apple event NSRunningApplication.terminate sends, as the Dock's Quit and Cmd-Q reach
             QuitCoordinator (origin .interactive)
  cmdq       Cmd-Q pressed in the app's key window (a CGEvent, needs this process to hold Accessibility); when it
             cannot be posted the round says so and is not counted
  scripted   `action.run quit`, the CLI's `cmux app quit` (origin scripted)
  update     Quit and Keep Sessions (the updater's .explicit(.keep)), the bundle swapped in place for --update-dmg's
             app while it is gone, as Sparkle's installer does, then the new app opened: a version handoff
  sparkle-update  the update as a person gets it (CMUX-119): the round starts on --update-dmg's older build with
             automatic downloads and install on quit on (the home's cmux-next.json), asks for an update
             (palette.checkForUpdates) until Sparkle has staged one (updates.status phase "installing") and the
             staged update's launch pre-warm has run, makes the round's STATE, then Quit and Keep Sessions: Sparkle's
             installer replaces the bundle after the app ends, and the newer build Sparkle installed (the feed's
             newest) is opened by the harness, never by Sparkle. The round keeps the updater log's "launch pre-warm"
             lines (prewarm_log). A second round of the same STATE then quits and reopens that build the same way
             with no update (launch "second"), and the first round's first_over_second holds first/second for
             first_window_ms and settled_ms
  kill       SIGKILL of the app (a crash)
  term       SIGTERM (origin .signal)
Startup paths (startup_paths.py; Leo, 2026-11-17: "i mean across all startups we shoudl be fast ofc"):
  fresh-install  a new user's first launch: a quarantined copy of the DMG, the app copied out and `open`ed with a new
                 HOME, the first-launch prompt answered; --fresh-rounds rows (state first-run), before the gamut boots
  cold-cache     the scripted quit, the disk cache purged (`sudo -n purge`, else a fresh bundle copy), the reopen:
                 a reboot's cold start, approximated (a fleet step cannot reboot)
  loaded         the scripted quit, then the reopen under a fixed synthetic CPU and IO load (the row's `load`)
  after-run      the app left running AFTER_RUN_S (60 s) from its start, the scripted quit, the reopen: a launch after
                 a full run, whose executable pages may have been dropped (back-to-back launches hide this)
STATEs:
  many       --many workspaces with a terminal each (made once), the newest terminal in front

  quit_gamut_check.py --dmg DMG [--update-dmg DMG] [--paths dock,scripted,kill,term,update] [--states many]
      [--out DIR] [--video STATE,...]
Prints one GAMUT-ROUND {json} per round (and GAMUT-RATIO {json} per sparkle-update state) and GAMUT {json} at
the end; writes gamut.json and gamut.md to --out. sparkle-update is not in the default paths (each round downloads
and stages a real update): ask for it with --paths sparkle-update.
--video records the screen (screencapture -v) from the quit to 8 s after the reopen for the named states.
--sample runs /usr/bin/sample on the reopened app for its first SAMPLE_S (9 s) in the named states: a launch gap with
no marks in it (dock idle: frame.loop_3 5491 ms to frame.loop_4 7634 ms, startup-matrix 2026-11-29) is named by the
main thread's stacks in <round>.sample.txt.
Exit 0 when every counted round passed, 1 when one failed, 3 when the run could not start.
"""
from __future__ import annotations

import argparse
import json
import os
import plistlib
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import fresh_home_launch_smoke as smoke  # noqa: E402
import relaunch_restore_check as l5  # noqa: E402
import stable_next_ui_journey as ui  # noqa: E402
import startup_paths as startup  # noqa: E402

PATHS = ("dock", "cmdq", "scripted", "update", "sparkle-update", "kill", "term",
         "fresh-install", "cold-cache", "loaded", "after-run")
REOPEN_PATHS = ("cold-cache", "loaded", "after-run")  # a scripted quit, then a reopen changed by the path
AFTER_RUN_S = 60.0
KEEP_SESSIONS = ("update", "sparkle-update")
# What a person who keeps automatic updates has in their own file (downloadAutomatically is user-only over the
# socket): post-update-hitches.py's settings.
SPARKLE_SETTINGS = {"app": {"quitBehavior": "keep"}, "updates": {"installOnQuit": True, "automatic": "download"}}
STAGE_S = 900.0
PREWARM_S = 120.0
INSTALL_S = 300.0
RATIO_KEYS = ("first_window_ms", "settled_ms")
STATES = ("many",)
REOPEN_S = 45.0
SAMPLE_S = 9  # --sample: seconds of /usr/bin/sample after the reopen (the dock gap ends near 8 s)


def log(message: str) -> None:
    print(message, file=sys.stderr, flush=True)


# ---- the app ---------------------------------------------------------------------------------

class App:
    """The app this run launches: its process, control socket, launch marks and CLI (l5.Instance)."""

    def __init__(self, bundle: Path, env: dict, root: Path):
        self.bundle, self.env, self.root = bundle, env, root
        self.sock = env["CMUX_NEXT_SOCKET_PATH"]
        self.inst = l5.Instance(self.sock, str(bundle), env["HOME"])
        self.process: subprocess.Popen | None = None
        self.marks: dict[str, float] = {}
        self._marks_fd = -1
        self._partial = b""
        self.started_at = 0.0

    def start(self) -> float:
        if os.path.exists(self.sock):
            os.remove(self.sock)
        self.marks, self._partial = {}, b""
        self.process, self._marks_fd, _ = l5.launch(self.bundle, self.env, self.root / "app.log")
        self.started_at = time.monotonic()
        return time.monotonic()

    def drain(self) -> dict[str, float]:
        try:
            while chunk := os.read(self._marks_fd, 1 << 16):
                self._partial += chunk
        except (BlockingIOError, OSError):
            pass
        whole, _, self._partial = self._partial.rpartition(b"\n")
        for line in whole.decode(errors="replace").splitlines():
            name, _, ms = line.rpartition(" ")
            try:
                self.marks.setdefault(name, round(float(ms)))
            except ValueError:
                pass
        return self.marks

    def close_marks(self) -> None:
        if self._marks_fd >= 0:
            os.close(self._marks_fd)
            self._marks_fd = -1

    def answers(self) -> bool:
        return bool(self.inst.topology())

    def cli(self, *argv: str, timeout: float = 30.0):
        return l5.unwrap(self.inst.cmux(*argv, timeout=timeout))


def quit_app(app: App, path: str) -> tuple[str | None, int | None]:
    """(why it could not be asked, ms from asking to the process gone)."""
    process = app.process
    asked = time.monotonic()
    path = "scripted" if path in REOPEN_PATHS else path
    if path == "dock":
        # NSRunningApplication.terminate sends the quit Apple event the Dock sends; it needs no Automation consent.
        # (JXA calls an ObjC method with no arguments on property access, as in `$.NSString.alloc`; the round
        # still fails below when the app does not end, so an event that was never sent cannot pass.)
        script = (f'ObjC.import("AppKit"); var a = $.NSRunningApplication.runningApplicationWithProcessIdentifier({process.pid}); '
                  'if (a.isNil()) { "gone" } else { var sent = a.terminate; sent ? "sent" : "refused" }')
        done = subprocess.run(["osascript", "-l", "JavaScript", "-e", script], capture_output=True, text=True, timeout=20)
        if "sent" not in done.stdout:
            return f"the quit Apple event was not sent: {(done.stdout + done.stderr).strip()[:200]}", None
    elif path == "cmdq":
        why = press_cmd_q(app)
        if why:
            return why, None
        app.quit_confirm = None
        try:
            process.wait(timeout=CONFIRM_LOOK_S)
        except subprocess.TimeoutExpired:
            # cmux asks before it quits (app.confirmQuit defaults to always), so a person's Cmd-Q is Cmd-Q then
            # Quit in that sheet: every cmdq row of startup-matrix 2026-11-29 (step 45f7688f) sat 20 s on it.
            if startup.cua_argv():
                app.quit_confirm = answer_quit_confirm(process.pid, round((time.monotonic() - asked) * 1000))
    elif path == "scripted" or path in KEEP_SESSIONS:
        action = "quit" if path == "scripted" else "quitKeepSessions"
        reply = l5.call(app.sock, "action.run", {"action": action}, timeout=10)
        # A quit may end the app before its answer (the update run: "did not finish within 1999 ms", not_run), so
        # an error is the round's only when the app is still running 20 s later.
        if reply.get("error"):
            try:
                process.wait(timeout=20)
            except subprocess.TimeoutExpired:
                return f"action.run {action}: {reply['error']}", None
            app.close_marks()
            return None, round((time.monotonic() - asked) * 1000)
    elif path == "kill":
        os.kill(process.pid, signal.SIGKILL)
    elif path == "term":
        os.kill(process.pid, signal.SIGTERM)
    try:
        process.wait(timeout=20)
    except subprocess.TimeoutExpired:
        # Asked and not ended is a failed quit, never a round that did not run. Name what was on screen first (a
        # sheet or dialog that holds the quit): the cmdq idle round of startup-matrix 2026-11-28 pressed Cmd-Q,
        # ran 20 s and was killed with no word of why.
        held = what_holds(process.pid) if startup.cua_argv() else ""
        process.kill()
        process.wait(timeout=10)
        app.close_marks()
        raise QuitFailed(f"the app did not end within 20 s of the {path} quit" + (f"; on screen: {held}" if held else ""))
    app.close_marks()
    return None, round((time.monotonic() - asked) * 1000)


class QuitFailed(Exception):
    pass


def press_cmd_q(app: App) -> str | None:
    """Cmd-Q to the app, activated first: a CGEvent posted to its pid. None when posted."""
    pid = app.process.pid
    script = (
        'ObjC.import("AppKit"); ObjC.import("CoreGraphics"); ObjC.import("ApplicationServices");'
        f'var app = $.NSRunningApplication.runningApplicationWithProcessIdentifier({pid});'
        # 2 is NSApplicationActivateIgnoringOtherApps, 1 kCGEventSourceStateHIDSystemState, 12 the Q key,
        # 1048576 kCGEventFlagMaskCommand.
        'if (app.isNil()) { "gone" } else if (!$.AXIsProcessTrusted()) { "untrusted" } else {'
        ' app.activateWithOptions(2); delay(0.6);'
        ' var src = $.CGEventSourceCreate(1);'
        ' var down = $.CGEventCreateKeyboardEvent(src, 12, true); $.CGEventSetFlags(down, 1048576);'
        ' var up = $.CGEventCreateKeyboardEvent(src, 12, false); $.CGEventSetFlags(up, 1048576);'
        f' $.CGEventPostToPid({pid}, down); $.CGEventPostToPid({pid}, up); "posted" }}')
    done = subprocess.run(["osascript", "-l", "JavaScript", "-e", script], capture_output=True, text=True, timeout=20)
    if "posted" in done.stdout:
        return None
    if "untrusted" in done.stdout and startup.cua_argv():
        # A fleet measure step lacks the Accessibility grant (every cmdq row not run, startup-matrix gamut
        # 2026-11-28); the console's CuaDriver holds it, as for the first-launch prompt's Open.
        return cua_cmd_q(pid)
    return f"Cmd-Q could not be pressed: {(done.stdout + done.stderr).strip()[:200]} (this process lacks Accessibility)"


FOCUS_HELD = re.compile(r'window_id (\d+) ("[^"]*" )?of the same app holds focus')


def quit_window(wins: list[dict]) -> dict:
    """The window a person presses Cmd-Q in: the focused or main one, else the largest on screen. The largest of
    every window was an off-screen one (startup-matrix 2026-11-28: CuaDriver refused it, "window_id 25333 of the
    same app holds focus", so the stream and long rows never ran)."""
    area = lambda w: (w.get("bounds") or {}).get("width", 0) * (w.get("bounds") or {}).get("height", 0)
    shown = [w for w in wins if w.get("is_on_screen", True)] or wins
    keyed = [w for w in shown if any(w.get(k) for k in ("is_focused", "is_key", "is_main", "focused", "main"))]
    return max(keyed or shown, key=area)


def cua_cmd_q(pid: int) -> str | None:
    """Cmd-Q through CuaDriver to the app's focused window, delivered with the app frontmost (as a person presses
    it). A refusal that names the window holding focus is pressed once more there. None when pressed."""
    wins = startup.walk(startup.cua("list_windows", {"pid": pid}), lambda o: isinstance(o, dict) and "window_id" in o)
    if not wins:
        return "Cmd-Q could not be pressed: CuaDriver lists no window of the app (this process lacks Accessibility)"
    target = quit_window(wins)["window_id"]
    reply = {}
    for _ in range(2):
        reply = startup.cua("hotkey", {"pid": pid, "window_id": target, "keys": ["cmd", "q"],
                                       "delivery_mode": "foreground"})
        held = FOCUS_HELD.search(str(reply.get("error") or ""))
        if not held or int(held.group(1)) == target:
            break
        target = int(held.group(1))
    if reply.get("error"):
        return f"Cmd-Q could not be pressed: CuaDriver hotkey: {str(reply['error'])[:200]}"
    return None


CONFIRM_LOOK_S = 1.5


def answer_quit_confirm(pid: int, shown_ms: int) -> dict:
    """Press Quit in the app's quit confirmation (a window with both Quit and Cancel). What was pressed, or why not."""
    wins = startup.walk(startup.cua("list_windows", {"pid": pid}), lambda o: isinstance(o, dict) and "window_id" in o)
    untitled = []
    for win in [w for w in wins if w.get("is_on_screen", True)][:6]:
        state = startup.cua("get_window_state", {"pid": pid, "window_id": win["window_id"], "include_screenshot": False,
                                                 "include_accessibility_tree": True, "max_depth": 30,
                                                 "max_elements": 400})
        hit, labels = startup.open_button(state, "Quit")
        if hit is None or not any(label.endswith(":Cancel") for label in labels):
            if not str(win.get("title") or win.get("name") or "").strip():
                untitled.append(f'{win["window_id"]}: {ax_outline(state)}')
            continue
        reply = startup.press_element(pid, win["window_id"], hit)
        if reply.get("error"):
            return {"looked_ms": shown_ms, "error": f"Quit in the confirmation not pressed: {reply['error'][-200:]}"}
        return {"looked_ms": shown_ms, "pressed": "Quit", "window_id": win["window_id"]}
    # The untitled windows' AX outline tells a question shown with no AX buttons (the app-wide dialog panel) from
    # no question at all (startup-matrix cmdq rows 2026-11-30, step ab09f657: 3 untitled windows, buttons=none).
    return {"looked_ms": shown_ms, "error": "no quit confirmation on screen",
            "untitled": "; ".join(untitled)[:UNTITLED_DUMP_BYTES]}


UNTITLED_DUMP_BYTES = 2048


def ax_outline(state: dict, depth: int = 3) -> str:
    """Role, subrole and children to DEPTH of a get_window_state reply: element objects, or the text tree's lines."""
    def node(element: dict, level: int) -> str:
        role = f'{element.get("role", "?")}/{element.get("subrole") or "-"}'
        kids = [k for k in element.get("children") or [] if isinstance(k, dict)]
        if level >= depth or not kids:
            return role
        return f'{role}[{",".join(node(k, level + 1) for k in kids[:8])}]'
    roots = [o for o in (state.get("tree"), state.get("accessibility_tree"), state.get("root"), state.get("elements"))
             if o]
    for root in roots:
        if isinstance(root, dict):
            return node(root, 0)
        if isinstance(root, list):
            return ",".join(node(r, 0) for r in root[:8] if isinstance(r, dict))
        if isinstance(root, str):
            return " | ".join(line.strip() for line in root.splitlines()[:12])
    return f"no tree ({','.join(sorted(state)[:6])})"


def what_holds(pid: int) -> str:
    """Each on-screen window of the app with its title and buttons, for a quit that did not end it."""
    wins = startup.walk(startup.cua("list_windows", {"pid": pid}), lambda o: isinstance(o, dict) and "window_id" in o)
    parts = []
    for win in [w for w in wins if w.get("is_on_screen", True)][:4]:
        state = startup.cua("get_window_state", {"pid": pid, "window_id": win["window_id"], "include_screenshot": False,
                                                 "include_accessibility_tree": True, "max_depth": 30,
                                                 "max_elements": 400})
        _, labels = startup.open_button(state)
        title = str(win.get("title") or win.get("name") or "")[:60]
        parts.append(f'{win["window_id"]} "{title}" buttons={",".join(labels[:8]) or "none"}')
    return "; ".join(parts)[:600]


def self_test() -> int:
    wins = [{"window_id": 1, "is_on_screen": False, "bounds": {"width": 4000, "height": 4000}},
            {"window_id": 25333, "is_on_screen": True, "bounds": {"width": 1200, "height": 800}},
            {"window_id": 7, "is_on_screen": True, "bounds": {"width": 300, "height": 200}, "is_main": False}]
    assert quit_window(wins)["window_id"] == 25333
    assert quit_window(wins + [{"window_id": 9, "is_on_screen": True, "is_focused": True}])["window_id"] == 9
    assert quit_window([{"window_id": 3}])["window_id"] == 3
    calls, real = [], startup.cua
    refusal = ('hotkey failed: exact target window did not become focused for foreground HID delivery: window_id 25333 '
               '"cmux - g2-stream" of the same app holds focus (an open dialog or panel)')
    def fake(tool, args):
        calls.append((tool, args.get("window_id")))
        if tool == "list_windows":
            return {"windows": [{"window_id": 1, "bounds": {"width": 9, "height": 9}}]}
        if tool == "get_window_state":
            return {"tree": '[2] AXButton "Quit"\n[3] AXButton "Cancel"'}
        return {"error": refusal} if args.get("window_id") != 25333 else {"ok": True}
    startup.cua = fake
    try:
        assert cua_cmd_q(42) is None and calls[-1] == ("hotkey", 25333), calls
        assert what_holds(42) == '1 "" buttons=AXButton:Quit,AXButton:Cancel', what_holds(42)
        calls.clear()
        startup.cua = lambda tool, args: (calls.append((tool, args.get("window_id"))) or
                                          {"list_windows": {"windows": [{"window_id": 1}]},
                                           "get_window_state": {"tree": '[2] AXButton "Cancel"\n[3] AXButton "Quit"'}}
                                          .get(tool, {"ok": True}))
        pressed = answer_quit_confirm(42, 1500)
        assert pressed == {"looked_ms": 1500, "pressed": "Quit", "window_id": 1}, pressed
        assert calls[-1] == ("click", 1), calls
        panel = {"role": "AXWindow", "subrole": "AXSystemDialog", "children": [{"role": "AXGroup", "children": [
            {"role": "AXStaticText"}]}]}
        startup.cua = lambda tool, args: {"list_windows": {"windows": [{"window_id": 6286, "title": ""}]},
                                          "get_window_state": {"tree": panel}}.get(tool, {"ok": True})
        missed = answer_quit_confirm(42, 900)
        assert missed["untitled"] == "6286: AXWindow/AXSystemDialog[AXGroup/-[AXStaticText/-]]", missed
    finally:
        startup.cua = real
    sock = "/var/folders/x/T/cmux-tui-501-fd1b36f3/cmux-app-nightly.sock"
    unreachable = {"error": json.dumps({"code": "socket.unreachable", "details": {"socket": sock}, "message": "no"})}
    assert unreachable_socket(unreachable) == sock
    assert unreachable_socket({"error": {"code": "socket.unreachable", "details": {"socket": sock}}}) == sock
    assert unreachable_socket({"workspace_id": "w1"}) is None
    assert unreachable_socket({"error": "not json"}) is None and unreachable_socket(None) is None
    print("quit_gamut_check self-test: ok")
    return 0


SETUP_OWNER_WAIT_S = 60


def unreachable_socket(answer) -> str | None:
    """The socket a CLI answer of `socket.unreachable` names (no owner there yet), else None."""
    error = answer.get("error") if isinstance(answer, dict) else None
    if isinstance(error, str):
        try:
            error = json.loads(error)
        except ValueError:
            return None
    if not isinstance(error, dict) or error.get("code") != "socket.unreachable":
        return None
    return str((error.get("details") or {}).get("socket") or "") or None


def owner_dirs(socket: str, bundle_id: str | None) -> str:
    """For a `socket.unreachable` setup: what each cmux-tui-<uid>* runtime directory next to SOCKET holds, and the
    daemon socket the app remembered (DaemonSocketMemory's key, in the account's defaults domain whatever HOME is).
    The dock rows on one host failed this way twice with no clue which owner the app used (2026-11-29)."""
    parts = []
    base = Path(socket).parent.parent
    try:
        for d in sorted(base.glob(f"cmux-tui-*{os.getuid()}*"))[:8]:
            names = sorted(p.name for p in d.iterdir())[:6] if d.is_dir() else []
            parts.append(f"{d.name}: {','.join(names) or 'empty'}")
    except OSError as error:
        parts.append(f"{base}: {error}")
    if bundle_id:
        key = f"cmuxNext.daemonSocket.{Path(socket).stem}"
        read = subprocess.run(["defaults", "read", bundle_id, key], capture_output=True, text=True, timeout=10)
        parts.append(f"remembered {key}={read.stdout.strip() or 'none'}")
    return "; ".join(parts)[:600]


def wait_for(probe, seconds: float, every: float = 0.2):
    return l5.wait(probe, seconds, every)


# ---- one run ---------------------------------------------------------------------------------

class Gamut:
    def __init__(self, args, root: Path, out: Path):
        self.args, self.root, self.out = args, root, out
        self.app: App | None = None
        self.many_made = False
        self.rounds: list[dict] = []
        self.serial = 0
        self.pristine: Path | None = None  # cold-cache's unread copy of the bundle
        self.sparkle: SparkleUpdate | None = None

    def boot(self, bundle: Path, env: dict) -> None:
        self.app = App(bundle, env, self.root)
        self.app.start()
        if not wait_for(self.app.answers, 60, 0.25):
            raise smoke.CannotRun("the app's control socket never answered snapshot.get")
        l5.call(self.app.sock, "system.ping")

    def put_front(self, workspace: str, tab: str | None) -> None:
        self.app.cli("workspace", workspace, "focus")
        if tab:
            self.app.cli("tab", tab, "focus")

    def setup(self, state: str) -> dict:
        """Makes STATE; returns what the checks need."""
        app, n = self.app, self.serial
        made = app.cli("workspace", "create", "--name", f"g{n}-{state}")
        # boot waits for the app's control socket, not for its daemon: the app starts its owner after it answers, so
        # the first create can find no owner yet. Wait for one (bounded); past that, say which owners exist.
        started = time.monotonic()
        while unreachable_socket(made) and time.monotonic() - started < SETUP_OWNER_WAIT_S:
            time.sleep(1)
            made = app.cli("workspace", "create", "--name", f"g{n}-{state}")
        ws = made.get("workspace_id") if isinstance(made, dict) else None
        if not ws:
            socket = unreachable_socket(made)
            where = f" (after {SETUP_OWNER_WAIT_S}s; {owner_dirs(socket, smoke.bundle_info(app.bundle)[0])})" if socket else ""
            raise RuntimeError(f"workspace create: {json.dumps(made)[:300]}{where}")
        case = {"workspace": ws}
        if state == "many" and not self.many_made:
            for i in range(self.args.many):
                app.cli("workspace", "create", "--name", f"many-{i:02d}")
            self.many_made = True
        topo = app.inst.topology()
        term_ws = l5.workspace_named(topo, f"many-{self.args.many - 1:02d}")
        case["front_name"] = term_ws.get("name") if term_ws else f"g{n}-{state}"
        self.put_front(term_ws["id"] if term_ws else ws, None)
        case["workspaces"] = len((topo or {}).get("workspaces") or [])
        return case

    def check(self, state: str, case: dict, row: dict) -> list[str]:
        """After the reopen: the state's workspaces back."""
        topo = self.app.inst.topology()
        row["workspaces_after"] = len((topo or {}).get("workspaces") or [])
        if not wait_for(lambda: l5.workspace_named(self.app.inst.topology(), case["front_name"]), 20):
            return [f"workspace {case['front_name']} is not back"]
        return []

    def record_start(self, name: str) -> subprocess.Popen | None:
        if not self.args.video or not any(name.endswith(s) for s in self.args.video):
            return None
        movie = self.out / f"{name}.mov"
        try:
            return subprocess.Popen(["screencapture", "-x", "-v", "-V", "22", str(movie)],
                                    stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
        except OSError as error:
            log(f"video: {error}")
            return None

    def sample_start(self, name: str) -> subprocess.Popen | None:
        """`sample PID SAMPLE_S 1` on the just-launched app: its main thread's call tree over the launch."""
        if not self.args.sample or not any(name.endswith(s) for s in self.args.sample):
            return None
        try:
            return subprocess.Popen(["/usr/bin/sample", str(self.app.process.pid), str(SAMPLE_S), "1", "-mayDie",
                                     "-file", str(self.out / f"{name}.sample.txt")],
                                    stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
        except OSError as error:
            log(f"sample: {error}")
            return None

    def sample_end(self, sampler: subprocess.Popen | None, name: str, row: dict) -> None:
        if sampler is None:
            return
        try:
            _, err = sampler.communicate(timeout=SAMPLE_S + 30)
        except subprocess.TimeoutExpired:
            sampler.kill()
            err = b"timed out"
        path = self.out / f"{name}.sample.txt"
        row["sample"] = path.name if path.exists() else f"none: {err.decode(errors='replace')[:200]}"

    def round(self, path: str, state: str, update_bundle: Path | None, staged: dict | None = None) -> dict:
        self.serial += 1
        second = path == "sparkle-update" and staged is None
        name = f"{path}-{state}" + ("-second" if second else "")
        row: dict = {"round": self.serial, "path": path, "state": state}
        if path == "sparkle-update":
            row["launch"] = "second" if second else "first"
            row.update(staged or {})
        failures: list[str] = row.setdefault("failures", [])
        try:
            case = self.setup(state)
        except RuntimeError as error:
            row["setup_error"] = str(error)
            failures.append(f"setup: {error}")
            return row
        row["workspaces"] = case["workspaces"]
        if path == "after-run":
            # The condition is the app's age itself: it has run AFTER_RUN_S before it is quit.
            row["ran_s"] = round(max(AFTER_RUN_S, time.monotonic() - self.app.started_at), 1)
            time.sleep(max(0.0, AFTER_RUN_S - (time.monotonic() - self.app.started_at)))  # sleep-ok: app age is the condition
        processes_before = set(smoke.own_pids(self.root))
        recorder = self.record_start(name)
        time.sleep(0.5 if recorder else 0)  # sleep-ok: the video's lead-in before the quit
        try:
            why, quit_ms = quit_app(self.app, path)
        except QuitFailed as error:
            why, quit_ms = None, None
            failures.append(str(error))
        row["quit_ms"] = quit_ms
        if getattr(self.app, "quit_confirm", None):
            row["quit_confirm"] = self.app.quit_confirm
        if why:
            row["not_run"] = why
            if self.app.process.poll() is None:
                return row
        gone = smoke.own_pids(self.root)
        row["processes_ended_with_app"] = len(processes_before - set(gone) - {self.app.process.pid})
        if path == "update" and update_bundle is not None:
            swap_bundle(self.app.bundle, update_bundle)
        if staged is not None:
            # Sparkle's installer replaces the bundle once the app has ended (install on quit); the harness opens it.
            why = self.sparkle.installed(row)
            if why:
                failures.append(why)
                return row
        load = None
        if path == "cold-cache":
            row["cold"] = startup.make_cold(self.app.bundle, self.pristine, swap_bundle)
        elif path == "loaded":
            load = startup.SyntheticLoad(self.root)
            row["load"] = load.start()
        # The domain the reopen reads (this gamut's own, inside main's DefaultsAside): key names and snapshot paths.
        row["defaults_before"] = smoke.defaults_before(smoke.bundle_info(self.app.bundle)[0])
        started = self.app.start()
        sampler = self.sample_start(name)
        row["timeline"] = []
        settled_at = None
        while time.monotonic() - started < REOPEN_S and self.app.process.poll() is None:
            marks = self.app.drain()
            # Settled: the window, the sidebar, the tab strips and what the front pane shows (the terminal's first
            # frame) are all in. Each mark is ms since the process started.
            needed = [marks.get("first_window_frame_committed"), marks.get("reveal.sidebar"), marks.get("reveal.tabs"),
                      marks.get("reveal.pane")]
            if all(v is not None for v in needed):
                settled_at = max(needed)
                break
            time.sleep(0.05)
        if load is not None:
            row["load"].update(load.stop())  # the load lasts until the reopen settled (or REOPEN_S)
        marks = self.app.drain()
        if recorder:
            time.sleep(8)  # sleep-ok: the video's recording tail after the quit
            recorder.terminate()
            try:
                _, err = recorder.communicate(timeout=10)
                row["video"] = f"{name}.mov" if (self.out / f"{name}.mov").exists() else f"none: {err.decode(errors='replace')[:200]}"
            except subprocess.TimeoutExpired:
                recorder.kill()
        self.sample_end(sampler, name, row)
        row["first_window_ms"] = marks.get("first_window_frame_committed")
        row["settled_ms"] = settled_at
        row["launch_snapshot_applied"] = "launch_snapshot_applied" in marks
        row["pop_in"] = sorted(k[:-len(".by_deadline")] for k in marks if k.endswith(".by_deadline"))
        # Every launch mark: a gap between two kept marks (reveal.sidebar to reveal.tabs) names its step only with the
        # window.*, dfl.*, frame.* and main.* marks between them (startup-matrix, 2026-11-28).
        row["marks"] = dict(marks)
        if self.app.process.poll() is not None:
            failures.append(f"the reopened app exited (status {self.app.process.poll()})")
            return row
        if not wait_for(self.app.answers, 20, 0.1):
            failures.append("the reopened app's control socket never answered")
            return row
        if row["first_window_ms"] is None:
            failures.append("no first window frame")
        if settled_at is None:
            failures.append(f"not settled within {REOPEN_S:.0f} s (marks {sorted(marks)[:40]})")
        if row["pop_in"]:
            failures.append(f"pop-in: {', '.join(row['pop_in'])} shown by its deadline, not its data")
        failures += self.check(state, case, row)
        return row

    def run(self, bundle: Path, env: dict, update_bundle: Path | None, previous: Path | None) -> None:
        def emit(row: dict) -> None:
            self.rounds.append(row)
            print("GAMUT-ROUND " + json.dumps(row, default=str), flush=True)

        def restart() -> None:
            if self.app.process.poll() is not None:
                self.app.start()
                wait_for(self.app.answers, 60, 0.25)

        for path in self.args.paths:
            for state in self.args.states:
                staged = None
                if path in KEEP_SESSIONS:
                    if previous is None:
                        emit({"path": path, "state": state, "not_run": "no older nightly to update from (--update-dmg)"})
                        continue
                    # The round starts on the older build, so the reopen is a real version handoff.
                    if self.app.process.poll() is None:
                        try:
                            quit_app(self.app, "scripted")
                        except QuitFailed as error:
                            log(f"before the update round: {error}")
                    swap_bundle(self.app.bundle, previous)
                    if path == "sparkle-update":
                        self.sparkle = self.sparkle or SparkleUpdate(Path(env["HOME"]), self.app.bundle)
                        self.sparkle.prepare()
                    self.app.start()
                    if not wait_for(self.app.answers, 60, 0.25):
                        emit({"path": path, "state": state, "failures": ["the older build never answered"]})
                        if self.sparkle:
                            self.sparkle.restore()
                        continue
                    if path == "sparkle-update":
                        staged = self.sparkle.stage(self.app)
                        if staged.get("failures"):
                            emit({"path": path, "state": state, "launch": "first", **staged})
                            self.sparkle.restore()
                            restart()
                            continue
                row = self.round(path, state, update_bundle, staged)
                emit(row)
                restart()
                if staged is not None and not row.get("installed_build"):
                    self.sparkle.restore()  # the round stopped before the install: no second launch to compare
                elif staged is not None:
                    # The second launch of the build Sparkle installed: the same quit and reopen, no update.
                    second = self.round(path, state, None)
                    emit(second)
                    row["first_over_second"] = {k: round(row[k] / second[k], 2) for k in RATIO_KEYS
                                                if row.get(k) and second.get(k)}
                    print("GAMUT-RATIO " + json.dumps({"state": state, "build": row.get("installed_build"),
                                                       **row["first_over_second"]}), flush=True)
                    restart()


def bundle_build(bundle: Path) -> str | None:
    try:
        with open(bundle / "Contents" / "Info.plist", "rb") as handle:
            return str(plistlib.load(handle).get("CFBundleVersion"))
    except (OSError, plistlib.InvalidFileException):
        return None


class SparkleUpdate:
    """The `sparkle-update` path's update: staged by the older build's own Sparkle, installed by Sparkle on quit."""

    def __init__(self, home: Path, bundle: Path):
        self.home, self.bundle = home, bundle
        self.bundle_id, _ = smoke.bundle_info(bundle)
        self.settings = home / ".config" / "cmux" / "cmux-next.json"
        self.saved: str | None = None
        self.from_build: str | None = None
        # UpdateLogFile: Library/Logs/cmux-next/<bundle id>-updater.log, in the private home (CFFIXED_USER_HOME);
        # the account's own is read too, in case the log follows the account's home as Sparkle's installer does.
        name = f"{self.bundle_id}-updater.log"
        self.logs = [home / "Library/Logs/cmux-next" / name, Path(os.path.expanduser("~")) / "Library/Logs/cmux-next" / name]
        self.offsets: dict[Path, int] = {}

    def prepare(self) -> None:
        """Before the older build starts: the home's update settings and Sparkle's staging folder."""
        self.from_build = bundle_build(self.bundle)
        self.settings.parent.mkdir(parents=True, exist_ok=True)
        if self.saved is None:
            self.saved = self.settings.read_text() if self.settings.exists() else ""
        current = json.loads(self.saved) if self.saved.strip() else {}
        for group, values in SPARKLE_SETTINGS.items():
            current.setdefault(group, {}).update(values)
        self.settings.write_text(json.dumps(current, indent=1))
        # The one-time "forget stored defaults" pass drops installOnQuit (true was a former default) from a file
        # with no record of it, and quit then cancels the staged update (post-update-hitches.py, cmux9s 2026-11-16).
        record = self.settings.with_name("cmux-next.json.defaults-forgotten.json")
        if not record.exists():
            record.write_text(json.dumps({"note": "quit gamut: this home's settings are a person's picks",
                                          "dropped": {}, "kept": {}}, indent=1))
        # Sparkle's installer runs from launchd with the account's home and stages under its Library/Caches; the app
        # looks under the private home. The private folder points at the account's, so both see the staged bundle
        # and the app's pre-warm finds it, as a person's app does (post-update-hitches.py, #44632).
        sparkle = Path("Library/Caches") / self.bundle_id / "org.sparkle-project.Sparkle"
        account = Path(os.path.expanduser("~")) / sparkle
        account.mkdir(parents=True, exist_ok=True)
        (self.home / sparkle).parent.mkdir(parents=True, exist_ok=True)
        if not (self.home / sparkle).exists():
            (self.home / sparkle).symlink_to(account, target_is_directory=True)
        self.offsets = {log_path: log_path.stat().st_size if log_path.exists() else 0 for log_path in self.logs}

    def restore(self) -> None:
        """The home's settings as they were: no later round installs or downloads an update."""
        if self.saved is not None:
            self.settings.write_text(self.saved) if self.saved else self.settings.unlink(missing_ok=True)
            self.saved = None

    def prewarm_lines(self) -> list[str]:
        lines = []
        for log_path, start in self.offsets.items():
            try:
                with open(log_path, "rb") as handle:
                    handle.seek(start)
                    lines += [line for line in handle.read().decode(errors="replace").splitlines() if "launch pre-warm" in line]
            except OSError:
                pass
        return lines

    def stage(self, app: App) -> dict:
        """Asks the running older build for an update until Sparkle has staged one and its pre-warm has ended."""
        result: dict = {"from_build": self.from_build}
        asked = time.monotonic()
        reply = l5.call(app.sock, "action.run", {"action": "palette.checkForUpdates"}, timeout=30)
        if reply.get("error"):
            result["failures"] = [f"action.run palette.checkForUpdates: {reply['error']}"]
            return result
        status: dict = {}
        def installing() -> bool:
            nonlocal status
            status = l5.call(app.sock, "updates.status", timeout=10)
            return status.get("phase") == "installing"
        if not wait_for(installing, STAGE_S, 2.0):
            result["failures"] = [f"no update staged in {STAGE_S:.0f} s: {json.dumps(status)[:300]}"]
            return result
        result["stage_s"] = round(time.monotonic() - asked, 1)
        result["staged_version"] = status.get("detected_version")
        # The pre-warm's last line: "... ms in all", "nothing to run" or "no staged bundle" (StagedUpdatePrewarm).
        done = wait_for(lambda: any(("in all" in line or "nothing to run" in line or "no staged bundle" in line)
                                    for line in self.prewarm_lines()), PREWARM_S, 1.0)
        result["prewarm_log"] = self.prewarm_lines()
        result["prewarm_done"] = bool(done)
        return result

    def installed(self, row: dict) -> str | None:
        """After the quit: waits for Sparkle's installer to replace the bundle; None, or why the round fails."""
        try:
            started = time.monotonic()
            if not wait_for(lambda: bundle_build(self.bundle) not in (None, self.from_build), INSTALL_S, 1.0):
                return f"install on quit left build {bundle_build(self.bundle)} (from {self.from_build}) after {INSTALL_S:.0f} s"
            row["installed_build"] = bundle_build(self.bundle)
            row["install_s"] = round(time.monotonic() - started, 1)
            row["prewarm_log"] = self.prewarm_lines()
            time.sleep(3)  # sleep-ok: an absence window; no relaunch by Sparkle within it is the check
            executable = str(self.bundle / "Contents" / "MacOS") + "/"
            ps = subprocess.run(["ps", "-axo", "pid=,command="], capture_output=True, text=True, timeout=20).stdout
            relaunched = [line.split()[0] for line in ps.splitlines() if line.strip().split(None, 1)[-1].startswith(executable)]
            if relaunched:
                return f"something relaunched the app (pid {', '.join(relaunched)}): the reopen would lose its environment"
            return None
        finally:
            self.restore()


def swap_bundle(bundle: Path, source: Path) -> None:
    """Replaces BUNDLE with a copy of SOURCE at the same path while the app is gone: copied beside it, then renamed
    over it, as Sparkle's installer does."""
    staged = bundle.with_name(bundle.name + ".staged")
    if staged.exists():
        shutil.rmtree(staged)
    subprocess.run(["ditto", str(source), str(staged)], check=True, timeout=600)
    old = bundle.with_name(bundle.name + ".old")
    if old.exists():
        shutil.rmtree(old)
    os.rename(bundle, old)
    os.rename(staged, bundle)
    shutil.rmtree(old)


def table(rows: list[dict]) -> str:
    lines = ["| quit | state | survives | first window (ms) | settled (ms) | quit (ms) | notes |",
             "|---|---|---|---|---|---|---|"]
    for r in rows:
        if r.get("not_run"):
            lines.append(f"| {r['path']} | {r['state']} | not run | | | | {r['not_run']} |")
            continue
        ok = "yes" if not r.get("failures") else "NO"
        notes = "; ".join(r.get("failures") or [])
        if r.get("path") == "fresh-install":
            gate = r.get("gate") or {}
            notes = (f"from open: spawn {r.get('open_to_spawn_ms')}, first window {r.get('open_to_first_window_ms')}, "
                     f"settled {r.get('open_to_settled_ms')}; prompt wait {r.get('prompt_wait_ms')}; syspolicyd "
                     f"{gate.get('syspolicyd_span_ms')}, XProtect {gate.get('xprotect_span_ms')} ms; {notes}")
        elif r.get("quit_confirm"):
            c = r["quit_confirm"]
            notes = (f"quit confirmation: {c.get('pressed') and 'Quit pressed' or c.get('error')} "
                     f"{c.get('looked_ms')} ms after Cmd-Q"
                     + (f" (untitled windows: {c['untitled']})" if c.get("untitled") else "") + f"; {notes}")
        elif r.get("cold") or r.get("load"):
            notes = f"{json.dumps(r.get('cold') or r.get('load'))}; {notes}"
        if r.get("launch"):
            ratio = r.get("first_over_second")
            notes = (f"{r['launch']} launch of {r.get('installed_build') or 'this build'}"
                     + (f", first/second {json.dumps(ratio)}" if ratio else "") + (f"; {notes}" if notes else ""))
        lines.append(f"| {r['path']} | {r['state']} | {ok} | {r.get('first_window_ms')} | {r.get('settled_ms')} | "
                     f"{r.get('quit_ms')} | {notes[:300]} |")
    lines += ["", DEFAULTS_NOTE]
    return "\n".join(lines) + "\n"


# A new HOME is not enough: cfprefsd keeps the bundle's defaults in the account's real preferences.
DEFAULTS_NOTE = ("Defaults: each row's `defaults_before` is the bundle's domain just before its launch (key names, and "
                 "each cmuxNext.launchSnapshotPath.* value) and `launch_snapshot_applied` says whether the launch marked "
                 "it; a fresh-install row fails when its domain held any key or the mark is there.")


def main(argv: list[str] | None = None) -> int:
    if "--self-test" in (sys.argv[1:] if argv is None else argv):
        return self_test()
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--dmg", required=True)
    parser.add_argument("--update-dmg", help="the older build the update rounds start on (the newer one is --dmg)")
    parser.add_argument("--paths", default="dock,cmdq,scripted,kill,term,update")
    parser.add_argument("--states", default=",".join(STATES))
    parser.add_argument("--many", type=int, default=32)
    parser.add_argument("--video", default="")
    parser.add_argument("--sample", default="", help="states whose reopen is sampled (/usr/bin/sample, SAMPLE_S)")
    parser.add_argument("--fresh-rounds", type=int, default=3, help="fresh-install: installs and first launches")
    parser.add_argument("--out", required=True)
    args = parser.parse_args(argv)
    args.paths = [p for p in args.paths.split(",") if p]
    args.states = [s for s in args.states.split(",") if s]
    args.video = [s for s in args.video.split(",") if s]
    args.sample = [s for s in args.sample.split(",") if s]
    bad = [p for p in args.paths if p not in PATHS] + [s for s in args.states if s not in STATES]
    if bad:
        parser.error(f"unknown: {bad}")
    os.umask(0o022)
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    root = Path(tempfile.mkdtemp(prefix="cmux-gq-", dir="/tmp"))
    signal.signal(signal.SIGTERM, lambda s, _f: (_ for _ in ()).throw(SystemExit(128 + s)))
    gamut = Gamut(args, root, out)
    status = 3
    try:
        problem = smoke.gui_session_problem()
        if problem:
            raise smoke.CannotRun(problem)
        if "fresh-install" in args.paths:
            # Before the gamut's own home exists: each round is its own install, home and defaults set-aside.
            for index in range(1, args.fresh_rounds + 1):
                row = startup.fresh_install_round(smoke, Path(args.dmg), index, prepare_env=ui.login_keychain)
                gamut.rounds.append(row)
                print("GAMUT-ROUND " + json.dumps(row, default=str), flush=True)
            args.paths = [p for p in args.paths if p != "fresh-install"]
        bundle = smoke.copy_app_from_dmg(Path(args.dmg), root)
        newer = previous = None
        if args.update_dmg:
            side = root / "older"
            side.mkdir()
            previous = smoke.copy_app_from_dmg(Path(args.update_dmg), side)
            newer = root / "newer.app"
            subprocess.run(["ditto", str(bundle), str(newer)], check=True, timeout=600)
        if "cold-cache" in args.paths:
            # Without passwordless sudo, cold-cache swaps in a copy no process has read (startup.make_cold).
            (root / "pristine").mkdir()
            gamut.pristine = root / "pristine" / bundle.name
            subprocess.run(["ditto", str(bundle), str(gamut.pristine)], check=True, timeout=600)
        if args.paths:
            bundle_id, _ = smoke.bundle_info(bundle)
            with smoke.DefaultsAside(bundle_id, root):
                # Only the sparkle-update path keeps the app's own updater on (it stages a real update); every
                # other path's copy must never download one (fresh_env's UPDATER_OFF_VARIABLE).
                env = smoke.fresh_env(root, root / "s.sock", -1, updater="sparkle-update" in args.paths)
                env.pop("CMUX_NEXT_LAUNCH_MARKS_FD", None)
                ui.login_keychain(env)
                gamut.boot(bundle, env)
                gamut.run(bundle, env, newer, previous)
                if gamut.app.process and gamut.app.process.poll() is None:
                    l5.call(gamut.app.sock, "action.run", {"action": "quitEndEverything"}, timeout=10)
                    try:
                        gamut.app.process.wait(timeout=20)
                    except subprocess.TimeoutExpired:
                        pass
                smoke.stop_child(gamut.app.process)
                smoke.stop(smoke.own_pids(root))
        counted = [r for r in gamut.rounds if not r.get("not_run")]
        status = 0 if counted and all(not r.get("failures") for r in counted) else 1
    except (smoke.CannotRun, OSError, subprocess.SubprocessError) as error:
        log(f"CANNOT RUN: {error}")
    finally:
        startup.SyntheticLoad.stop_all()  # a `loaded` round that raised mid-reopen
        if gamut.app and gamut.app.process and gamut.app.process.poll() is None:
            smoke.stop_child(gamut.app.process)
        smoke.stop(smoke.own_pids(root))
        (out / "gamut.json").write_text(json.dumps({"rounds": gamut.rounds, "status": status}, indent=2, default=str))
        (out / "gamut.md").write_text(table(gamut.rounds))
        shutil.copyfile(root / "app.log", out / "app.log") if (root / "app.log").exists() else None
        shutil.rmtree(root, ignore_errors=True)
    print("GAMUT " + json.dumps({"status": status, "rounds": len(gamut.rounds),
                                 "failed": [f"{r['path']}-{r['state']}" for r in gamut.rounds if r.get("failures")]}), flush=True)
    print(table(gamut.rounds), flush=True)
    return status


if __name__ == "__main__":
    sys.exit(main())
