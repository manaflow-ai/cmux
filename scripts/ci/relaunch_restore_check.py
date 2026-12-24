#!/usr/bin/env python3
"""Relaunch restore (cmuxterm-hq#7149 row L5): quit cmux NEXT, open it again, and everything is back.

Leo, 2026-11-05: "It's like a binary. Like, did you hit it? Did you not hit it?" The row passes when,
after Quit and Keep Sessions and a relaunch, every workspace, terminal and chat is back: the terminal's own
process is the same pid and still alive (the cmux-tui daemon kept it), its scrollback hashes the same
(sha256), the chat is bound to its tab again with the same messages, and the app is usable less than
--budget-ms (3000) after the quit was asked for.

Two halves, one file:

  The probe set, shared with scripts/measure/try-pr-apply.sh (#35887) so rows L2 to L5 read the same state.
  Both read the instance from CMUX_TRY_SOCKET (its control socket) and CMUX_TRY_APP (its bundle):
    relaunch_restore_check.py seed    two workspaces `l5-a` and `l5-b`; in l5-a a terminal running one
                                      long-lived process (its pid in a file) under SCROLLBACK_LINES numbered
                                      lines; in l5-b an agent chat on the acpmux test agent (harness `l5fake`,
                                      a profile in the instance's HOME, CMUX_TRY_HOME), one turn answered.
                                      What it made goes to <socket>.l5-seed.json.
    relaunch_restore_check.py state   one JSON line: {"workspaces": N, "terminal_pid": PID,
                                      "scrollback_sha256": HEX, "chat": "<id>:<messages>:<tab|no-tab>"}; a
                                      field it cannot read is left out, so the compare says "not proven"
  The instance's HOME is CMUX_TRY_HOME, else the HOME of the app process CMUX_TRY_PID (`ps eww`); never the
  caller's own HOME, which would put the harness profile in the account's real home.

  The check, on a fresh home (fresh_home_launch_smoke.py launches it, as the nightly gate does):
    relaunch_restore_check.py (--app APP | --dmg DMG) [--rounds 3] [--fronts terminal,chat] [--budget-ms 3000]
        [--out DIR] [--fake-agent PATH]
  seeds, reads the state, then each round: puts the round's front in the front window (--fronts, cycled over
  the rounds: `terminal` l5-a's terminal tab, `chat` l5-b's chat tab, `home` Home on its home-dock tab,
  `first-run` the fresh home's first-run Home with no tab selected, round 1 only), Quit and Keep Sessions
  (`action.run quitKeepSessions`), waits for the process to end, starts the same app with the same
  environment, and polls every POLL_S until it is usable: the control socket answers snapshot.get with the
  topology loaded, both l5 workspaces and the chat's tab back, the front window showing what it showed at
  the quit (workspace and selected tabs), the state probe equal to before, and the launch settled (the app's
  `reveal.pane` launch mark: its control socket also opens at a 4 s backstop when the launch never settles,
  cmux#36274). A `chat` round also needs the shown chat page drawn (`agent_pane.painted`), and after it is
  usable a new turn sent to the chat must be answered (live_ms), so the chat is reattached to its agent, not
  only bound to its tab; where the build serves `debug.agent_pane` (a DEV build; a NIGHTLY's release router
  drops `debug.*`), the shown page must also report a live event (`liveEvent`, as bench_relaunch_reconnect.py
  reads it). A `chat` round also records `page_painted_ms`: when the page's own app drew the chat
  (`agent_pane.page_painted`, ms since the process started), not its inert saved copy; not budgeted. `first-run` (the #36274 case) stays out of the default until cmux#36306 (its fix) lands. Each round prints
  `L5-ROUND {json}` (quit_ms: quit asked to process gone; quit_marks: the quit's own `quit.*` marks, ms after
  quit.requested, when this check launched the quitting app; quit_to_usable_ms: quit asked to the end of the
  poll that found it usable, the budgeted number; ready_ms: to the start of that poll, a lower bound), and the
  run prints `L5 {json}` with the verdict and observed bundle identity. `L5-ARTIFACT` names the installed
  bundle before seeding; an abbreviated CMUXCommit stays a prefix, and unavailable metadata remains null.
  Exit 0 only when every round restored everything within budget.

A NIGHTLY is a Release build: only release control methods (snapshot.get, action.run, system.ping) and the
bundled CLI are used, so the same check runs on a NIGHTLY DMG and a DEV app.
"""
from __future__ import annotations

import hashlib
import json
import os
import plistlib
import re
import socket
import subprocess
import sys
import time
from pathlib import Path
from xml.parsers.expat import ExpatError
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
from ci_process_tree import run_bounded  # noqa: E402
sys.path.append(os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'cmux-next'))
try:
    from safe_log import safe_print  # noqa: E402  (a line in a cleanup path never skips the kill)
except ImportError:  # a copy of this script outside scripts/: the same helper (scripts/cmux-next/safe_log.py)
    def safe_print(*args, **kwargs):
        try:
            print(*args, **kwargs)
        except (BrokenPipeError, OSError, ValueError):
            pass

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))

SCROLLBACK_LINES = 2000
POLL_S = 0.05
HARNESS = "l5fake"
# The folders under ~/.config a Mac build reads harness profiles from: NEXT's own `cmux-next` (cmux_config::NEXT_DIR
# since #56195) and `cmux` (builds before it, which a base= bench can be). With only `cmux` every chat round
# answered "unknown harness l5fake" and the restart-to-chat bench reported no row.
HARNESS_DIRS = ("cmux-next", "cmux")
KEYS = ("workspaces", "terminal_pid", "scrollback_sha256", "chat")
PROMPT = "l5 hello"
DEFAULT_FAKE_AGENT = HERE.parent.parent / "cmux-tui" / "crates" / "acpmux" / "tests" / "fake_agent.py"


def log(message: str) -> None:
    print(message, file=sys.stderr, flush=True)


# ---- transport ------------------------------------------------------------------------------

def call(sock: str, method: str, params: dict | None = None, timeout: float = 10.0) -> dict:
    """One request on the release control socket: the result, or {"error": ...}."""
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as conn:
            conn.settimeout(timeout)
            conn.connect(sock)
            conn.sendall((json.dumps({"id": 1, "method": method, "params": params or {}}) + "\n").encode())
            buffer = b""
            while b"\n" not in buffer:
                chunk = conn.recv(1 << 20)
                if not chunk:
                    break
                buffer += chunk
        reply = json.loads(buffer.split(b"\n", 1)[0])
    except (OSError, ValueError) as error:
        return {"error": str(error)}
    if reply.get("ok") is False or reply.get("error"):
        return {"error": reply.get("error")}
    result = reply.get("result")
    return result if isinstance(result, dict) else {"value": result}


class Instance:
    """One running app: its control socket, bundle and HOME (the CLI runs in it, so it reaches this app's session)."""

    def __init__(self, sock: str, app: str, home: str):
        self.sock, self.app, self.home = sock, app, home
        self.cli = os.path.join(app, "Contents", "Resources", "bin", "cmux")
        self.record = sock + ".l5-seed.json"
        self.last_rows: list[str] = []

    def cmux(self, *argv: str, timeout: float = 30.0):
        """The bundled CLI with --json: the parsed answer, or {"error": ...}."""
        env = {"HOME": self.home, "CFFIXED_USER_HOME": self.home, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
               "CMUX_NEXT_SOCKET_PATH": self.sock, "CMUX_QUIET": "1"}
        try:
            # --app-socket: app actions (chat new's tab) ignore CMUX_NEXT_SOCKET_PATH and look for the build's default
            # socket under HOME ("app.unreachable", nightly 4191131679101).
            done = run_bounded([self.cli, "--json", "--app-socket", self.sock, *argv], env=env, cwd=self.home or "/",
                                  capture_output=True, text=True, timeout=timeout)
        except (OSError, subprocess.SubprocessError) as error:
            return {"error": str(error)}
        lines = [line for line in done.stdout.splitlines() if line.strip()]
        try:
            answer = json.loads(lines[-1]) if lines else None
        except ValueError:
            answer = None
        if done.returncode != 0 or answer is None:
            return {"error": (done.stdout + done.stderr).strip()[-400:] or f"exit {done.returncode}"}
        return answer

    def topology(self) -> dict | None:
        snap = call(self.sock, "snapshot.get", timeout=5)
        topo = snap.get("topology") if isinstance(snap, dict) else None
        return topo if isinstance(topo, dict) else None


_DEFAULT_RUN_BOUNDED = run_bounded
_DEFAULT_SUBPROCESS_RUN = subprocess.run


def _process_home_proc(pid: str) -> str | None:
    if (not sys.platform.startswith("linux")
            or run_bounded is not _DEFAULT_RUN_BOUNDED
            or subprocess.run is not _DEFAULT_SUBPROCESS_RUN
            or not str(pid).isdigit()):
        return None
    try:
        with open(f"/proc/{pid}/environ", "rb") as fh:
            raw = fh.read()
    except OSError:
        return None
    for item in raw.split(b"\x00"):
        if item.startswith(b"HOME=") and len(item) > 5:
            return item[5:].decode("utf-8", errors="replace")
    return ""


def process_home(pid: str) -> str | None:
    """HOME from a running process's environment (`ps eww`, same user), None when it cannot be read."""
    fast = _process_home_proc(pid)
    if fast is not None:
        return fast or None
    try:
        line = run_bounded(["ps", "eww", "-o", "command=", "-p", pid], capture_output=True, text=True, timeout=10).stdout
    except (OSError, subprocess.SubprocessError):
        return None
    for word in line.split():
        if word.startswith("HOME=") and len(word) > 5:
            return word[5:]
    return None


def unwrap(answer):
    """A CLI answer's payload: its `value` (daemon verbs) or `result` (agents verbs, e.g. chat.new) when it has one."""
    if not isinstance(answer, dict):
        return answer
    for key in ("value", "result"):
        if isinstance(answer.get(key), dict):
            return answer[key]
    return answer


def workspace_named(topo: dict | None, name: str) -> dict | None:
    return next((w for w in (topo or {}).get("workspaces") or [] if isinstance(w, dict) and w.get("name") == name), None)


def tabs_of(workspace: dict | None) -> list[dict]:
    return [t for s in (workspace or {}).get("screens") or [] for p in (s or {}).get("panes") or []
            for t in (p or {}).get("tabs") or [] if isinstance(t, dict)]


def wait(probe, seconds: float, every: float = 0.25):
    end = time.monotonic() + seconds
    while True:
        value = probe()
        if value or time.monotonic() >= end:
            return value
        time.sleep(every)


# ---- seed -----------------------------------------------------------------------------------

def write_harness(home: str, fake_agent: str) -> None:
    """The acpmux test agent as harness `l5fake`, a profile in the instance's own HOME (cmux reads it live)."""
    for name in HARNESS_DIRS:
        folder = Path(home) / ".config" / name / "harnesses"
        folder.mkdir(parents=True, exist_ok=True)
        profile = folder / f"{HARNESS}.toml"
        profile.write_text(f'schema = 1\nid = "{HARNESS}"\nname = "L5 test agent"\nprotocol = "acp"\n'
                           f'command = "/usr/bin/python3"\nargs = [{json.dumps(str(fake_agent))}]\n')
        profile.chmod(0o600)


def seed(inst: Instance, fake_agent: str, work: str, front_terminal: bool = True) -> dict:
    """Makes the probed state and records it; raises RuntimeError naming the step that failed."""
    os.makedirs(work, exist_ok=True)
    pidfile = os.path.join(work, "l5-terminal.pid")
    if os.path.exists(pidfile):
        os.remove(pidfile)
    made = {"pidfile": pidfile, "work": work}

    a = unwrap(inst.cmux("workspace", "create", "--name", "l5-a"))
    term = a.get("terminal_id") if isinstance(a, dict) else None
    if not term:
        raise RuntimeError(f"workspace l5-a made no terminal: {a}")
    made["terminal"] = term
    # One process for the whole run: the shell execs into it after printing the numbered lines, so its pid
    # (written first) is the terminal's foreground program, and nothing prints after, so the scrollback is fixed.
    # The typed line says l5-scrollback-"done", so only the output matches the wait's pattern.
    command = (f"sh -c 'echo $$ > {pidfile}; i=0; while [ $i -lt {SCROLLBACK_LINES} ]; do i=$((i+1)); "
               f"echo l5-line-$i; done; echo l5-scrollback-\"done\"; exec sleep 86400'\n")
    wrote = inst.cmux("terminal", term, "write", "--text", command)
    if isinstance(wrote, dict) and wrote.get("error"):
        raise RuntimeError(f"terminal write failed: {wrote['error']}")
    done = inst.cmux("terminal", term, "screen", "wait", "--pattern", "l5-scrollback-done", "--timeout-ms", "30000", timeout=45)
    if isinstance(done, dict) and done.get("error"):
        raise RuntimeError(f"the numbered lines never finished: {done['error']}")
    if not wait(lambda: os.path.exists(pidfile) and open(pidfile).read().strip(), 10):
        raise RuntimeError("the terminal's process never wrote its pid")
    made["terminal_pid"] = int(open(pidfile).read().strip())

    b = unwrap(inst.cmux("workspace", "create", "--name", "l5-b"))
    ws_b = b.get("workspace_id") if isinstance(b, dict) else None
    if not ws_b:
        raise RuntimeError(f"workspace l5-b was not made: {b}")
    write_harness(inst.home, fake_agent)
    inst.cmux("harness", "reload")
    inst.cmux("setup", "trust", work)
    chat = unwrap(inst.cmux("agents", "chat", "new", "--workspace", ws_b, "--harness", HARNESS, "--cwd", work,
                            "--name", "l5-chat", "--", PROMPT, timeout=90))
    chat_id = None
    if isinstance(chat, dict):
        chat_id = chat.get("chat")  # chat.new's result names the chat, its acpmux session id
    if not chat_id:
        raise RuntimeError(f"agents chat new made no chat: {json.dumps(chat)[:400]}")
    made["chat"] = str(chat_id)
    inst.cmux("agents", "wait", "--until", "idle", "--target", str(chat_id), "--timeout", "60", timeout=75)
    # The fake agent echoes the prompt: the turn is in when the reply is.
    if not wait(lambda: chat_messages(inst, made["chat"]) >= 2, 30, 0.5):
        raise RuntimeError(f"the chat's first turn was never answered: {json.dumps(inst.cmux('agents', 'chat', 'read', made['chat']))[:400]}")
    if not wait(lambda: chat_tab(inst.topology(), made["chat"]), 15, 0.25):
        raise RuntimeError(f"no tab is bound to chat {made['chat']} 15 s after it was made: {json.dumps(chat_tabs(inst.topology()))[:600]}; "
                           f"chat new answered {json.dumps(chat)[:600]}")
    # The front window shows l5-a, as a person leaves the workspace they worked in. Left alone it shows the fresh
    # home's first-run Home, whose pane has no selected tab; that relaunch never settles its launch (no pane
    # content), so the control socket opens only at its 4 s backstop (nightly 4191131679101: 5.3-5.6 s).
    made["front_workspace"] = a.get("workspace_id")
    made.update(workspace_a=a.get("workspace_id"), terminal_tab=a.get("tab_id"), workspace_b=ws_b,
                chat_tab=chat_tab_id(inst.topology(), made["chat"]))
    # The check sets each round's front itself (put_front), so a `first-run` round can find the first-run Home.
    if front_terminal:
        focused = inst.cmux("workspace", a["workspace_id"], "focus")
        if isinstance(focused, dict) and focused.get("error"):
            raise RuntimeError(f"focusing l5-a failed: {focused['error']}")
    with open(inst.record, "w") as handle:
        json.dump(made, handle)
    return made


# ---- state ----------------------------------------------------------------------------------

def scrollback_sha256(inst: Instance, term: str) -> str | None:
    """sha256 of the terminal's whole text: every scrollback row (oldest first, paged back from the newest), then
    the screen's rows, as one list. Independent of the terminal's size: a terminal first given a view after the
    relaunch resizes, which moves rows between scrollback and screen, pads rows to the new width and rewraps long
    lines at it, so the digest is of the text with every space and row break taken out (nightly 4198271655001
    reported every round "changed" for the same text wrapped at another width). The rows are kept on the instance
    (`last_rows`) for a failure's evidence."""
    rows, before = [], None
    for _ in range(100):
        page = unwrap(inst.cmux("terminal", term, "history", "read", "--limit", "1000",
                                *(["--before", str(before)] if before is not None else [])))
        if not isinstance(page, dict) or "rows" not in page:
            return None
        chunk = ["".join(r.get("text", "") for r in row.get("runs", [])).rstrip() for row in page["rows"]]
        rows = chunk + rows
        start = int(page.get("start") or 0)
        if not chunk or start <= 0:
            break
        before = start
    screen = unwrap(inst.cmux("terminal", term, "screen", "read"))
    text = screen.get("text") if isinstance(screen, dict) else None
    if text is None:
        return None
    rows = rows + [line.rstrip() for line in text.split("\n")]
    while rows and not rows[-1]:
        rows.pop()
    inst.last_rows = rows
    return hashlib.sha256("".join("".join(rows).split()).encode()).hexdigest()


def chat_messages(inst: Instance, chat: str) -> int:
    read = unwrap(inst.cmux("agents", "chat", "read", chat, "--limit", "200"))
    items = read.get("items") if isinstance(read, dict) else read if isinstance(read, list) else None
    if not isinstance(items, list):
        return -1
    # chat read's items carry a role: user, assistant or tool (cli/agents/chat.rs); the messages are the first two.
    return sum(1 for item in items if isinstance(item, dict) and item.get("role") in ("user", "assistant"))


def chat_tab(topo: dict | None, chat: str) -> str | None:
    """Where the chat is reattached: the name of the workspace whose tab is bound to its session (`agent_session`,
    ControlTopology+JSON), or None. The name is part of the probe, so a chat back in another workspace is a change."""
    for workspace in (topo or {}).get("workspaces") or []:
        if isinstance(workspace, dict) and any(str(t.get("agent_session") or "") == chat for t in tabs_of(workspace)):
            return str(workspace.get("name") or workspace.get("id"))
    return None


def chat_tab_id(topo: dict | None, chat: str) -> str | None:
    """The id of the tab bound to the chat's session, or None."""
    for workspace in (topo or {}).get("workspaces") or []:
        for tab in tabs_of(workspace if isinstance(workspace, dict) else None):
            if str(tab.get("agent_session") or "") == chat:
                return tab.get("id")
    return None


def chat_tabs(topo: dict | None) -> list[dict]:
    """Every conversation-like tab with its workspace, for a failure's evidence."""
    return [{"workspace": w.get("name"), **{k: t.get(k) for k in ("kind", "page", "agent_session")}}
            for w in (topo or {}).get("workspaces") or [] if isinstance(w, dict) for t in tabs_of(w)
            if t.get("agent_session") or t.get("kind") not in ("terminal", "browser")]


def state(inst: Instance, topo: dict | None = None) -> dict:
    """The probe set's JSON. A field that cannot be read is left out: a null on both sides would compare equal."""
    try:
        with open(inst.record) as handle:
            made = json.load(handle)
    except (OSError, ValueError):
        made = {}
    topo = topo if topo is not None else inst.topology()
    workspaces = len([w for w in (topo or {}).get("workspaces") or [] if isinstance(w, dict)]) if topo else None
    term, chat = made.get("terminal"), made.get("chat")
    pid = None
    if made.get("pidfile") and os.path.exists(made["pidfile"]):
        try:
            pid = int(open(made["pidfile"]).read().strip())
            os.kill(pid, 0)
        except (OSError, ValueError):
            pid = None
    messages = chat_messages(inst, chat) if chat else -1
    found = {
        "workspaces": workspaces,
        "terminal_pid": pid,
        "scrollback_sha256": scrollback_sha256(inst, term) if term else None,
        "chat": f"{chat}:{messages}:{chat_tab(topo, chat) or 'no-tab'}" if chat and messages >= 0 else None,
    }
    return {k: v for k, v in found.items() if v is not None}



# ---- why a round's daemon did not survive (printed on failure only) -------------------------

DIAG_LOG_LINES = 40
DIAG_APP_WORDS = ("daemon", "end sessions", "quit", "owner", "ensure", "terminal", "kept layout")


def _app_processes_proc(app_str: str) -> list[str] | None:
    if (not sys.platform.startswith("linux")
            or run_bounded is not _DEFAULT_RUN_BOUNDED
            or subprocess.run is not _DEFAULT_SUBPROCESS_RUN):
        return None
    needle = app_str.encode("utf-8", errors="surrogateescape")
    rows: list[str] = []
    try:
        with os.scandir("/proc") as entries:
            for entry in entries:
                if not entry.name.isdigit():
                    continue
                try:
                    with open(f"{entry.path}/cmdline", "rb") as fh:
                        raw = fh.read()
                except OSError:
                    continue
                if needle not in raw:
                    continue
                cmd = raw.rstrip(b"\x00").replace(b"\x00", b" ").decode("utf-8", errors="replace").strip()
                ppid = pgid = "?"
                try:
                    with open(f"{entry.path}/stat", "rb") as fh:
                        stat_raw = fh.read()
                    rparen = stat_raw.rfind(b")")
                    if rparen >= 0:
                        fields = stat_raw[rparen + 2:].split(None, 3)
                        if len(fields) >= 3:
                            ppid = fields[1].decode("ascii", errors="replace")
                            pgid = fields[2].decode("ascii", errors="replace")
                except OSError:
                    pass
                rows.append(f"{entry.name} {ppid} {pgid} - {cmd}"[:300])
    except OSError:
        return None
    return rows


def app_processes(app: Path) -> list[str]:
    """This run's own processes (their command line names the app bundle): pid, ppid, pgid, age and command."""
    app_str = str(app)
    fast = _app_processes_proc(app_str)
    if fast is not None:
        return fast
    try:
        done = run_bounded(["ps", "-axww", "-o", "pid=,ppid=,pgid=,etime=,command="], capture_output=True,
                              text=True, timeout=10)
    except (OSError, subprocess.SubprocessError) as error:
        return [f"ps: {error}"]
    return [line.strip()[:300] for line in done.stdout.splitlines() if app_str in line]


def _recent_logs(root: Path, limit: int = 8) -> list[Path]:
    found: list[tuple[float, Path]] = []
    stack = [os.fspath(root)]
    while stack:
        cur = stack.pop()
        try:
            with os.scandir(cur) as it:
                for entry in it:
                    try:
                        if entry.is_dir(follow_symlinks=False):
                            stack.append(entry.path)
                        elif entry.name.endswith(".log"):
                            try:
                                mtime = entry.stat().st_mtime
                            except OSError:
                                mtime = 0.0
                            found.append((mtime, Path(entry.path)))
                    except OSError:
                        continue
        except OSError:
            continue
    found.sort(key=lambda item: item[0])
    return [path for _, path in found[-limit:]]


def tail(path: Path, lines: int, words: tuple[str, ...] = ()) -> list[str]:
    """The last LINES lines of PATH (with WORDS: only lines naming one of them, any case)."""
    try:
        text = path.read_text(errors="replace").splitlines()
    except OSError as error:
        return [f"{path.name}: {error}"]
    if words:
        text = [line for line in text if any(word in line.lower() for word in words)]
    return [line[:400] for line in text[-lines:]]


def daemon_diagnosis(home: str, out: Path, ps_before: list[str], ps_after: list[str]) -> dict:
    """What a round that lost its daemon leaves to read: the app's processes either side of the quit, the
    daemon-related lines of both app logs, and the end of every log under the run's Library (the terminal owner's
    bounded client log sits at its state root there). A failed CI job uploads no artifact, so this goes to stdout."""
    logs = {}
    library = Path(home) / "Library"
    found = _recent_logs(library, 8) if library.exists() else []
    for path in found:
        logs[str(path.relative_to(home))] = tail(path, DIAG_LOG_LINES)
    for name in ("app.log", "app-relaunched.log"):
        for base in (out, Path(home).parent):
            if (base / name).exists():
                logs[name] = tail(base / name, DIAG_LOG_LINES, DIAG_APP_WORDS)
                break
    return {"ps_before_quit": ps_before, "ps_after_quit": ps_after, "logs": logs}


# ---- the check ------------------------------------------------------------------------------

# The launch-marks pipe of each app this check started, by pid, kept open past its launch: the app streams its
# quit's marks (`quit.requested` through `quit.replied`, QuitCoordinator) to the same pipe, read after it exits.
MARKS_FDS: dict[int, int] = {}


def quit_marks(text: str) -> dict[str, int]:
    """The `quit.*` marks in a marks stream (`<name> <ms>` lines), in ms after `quit.requested`, in order;
    empty without that mark."""
    marks: dict[str, float] = {}
    for line in text.splitlines():
        name, _, ms = line.rpartition(" ")
        if name.startswith("quit."):
            try:
                marks.setdefault(name, float(ms))
            except ValueError:
                pass
    start = marks.get("quit.requested")
    return {} if start is None else {k: round(v - start) for k, v in sorted(marks.items(), key=lambda kv: kv[1])}


def read_ended(fd: int | None) -> str:
    """What an ended app wrote to its marks pipe and nobody read yet; closes the pipe."""
    if fd is None:
        return ""
    text = b""
    try:
        os.set_blocking(fd, True)  # the writer is gone: read to the end
        while chunk := os.read(fd, 1 << 16):
            text += chunk
    except OSError:
        pass
    finally:
        os.close(fd)
    return text.decode(errors="replace")


def launch(app: Path, env: dict, out_log: Path) -> tuple[subprocess.Popen, int, int]:
    """The app with the run's environment and a fresh launch-marks pipe, as fresh_home_launch_smoke.run starts it: as its own
    responsible process (smoke.self_responsible), never the CI launcher's, whose stale policy state stalls NSApplication init."""
    import fresh_home_launch_smoke as smoke
    marks_read, marks_write = os.pipe()
    env = {**env, "CMUX_NEXT_LAUNCH_MARKS_FD": str(marks_write)}
    _, executable = smoke.bundle_info(app)
    with open(out_log, "ab") as handle:
        process = subprocess.Popen(smoke.self_responsible([str(app / "Contents" / "MacOS" / executable), "-ApplePersistenceIgnoreState", "YES"]),
                                   env=env, cwd=env["HOME"], stdin=subprocess.DEVNULL, stdout=handle,
                                   stderr=subprocess.STDOUT, pass_fds=(marks_write,), start_new_session=True)
    os.close(marks_write)
    os.set_blocking(marks_read, False)
    MARKS_FDS[process.pid] = marks_read
    return process, marks_read, marks_write


# The page's own app drew the shown chat (AgentPaneModel `.painted` without `copy`), in ms since the process started.
PAGE_PAINTED_MARK = "agent_pane.page_painted"
PAGE_PAINT_WAIT_S = 10.0


def usable(inst: Instance, before: dict, chat: str, shown_before: list[dict], which: str,
           marks: dict) -> tuple[bool, dict | None, str]:
    """(usable, state, why not): topology loaded, both l5 workspaces and the chat tab back, the front window showing
    what it showed at the quit, the state equal, and the launch settled (and the shown chat drawn, for `chat`)."""
    topo = inst.topology()
    if not topo:
        return False, None, "no snapshot"
    if topo.get("loaded") is False:
        return False, None, "topology not loaded"
    if not (workspace_named(topo, "l5-a") and workspace_named(topo, "l5-b")):
        return False, None, "l5 workspaces not back"
    if not chat_tab(topo, chat):
        return False, None, f"chat tab not bound (tabs {json.dumps(chat_tabs(topo))[:400]})"
    shown = front(topo)
    if shown != shown_before:
        return False, None, f"front window differs ({json.dumps(shown)[:300]})"
    now = state(inst, topo)
    changed = [k for k in KEYS if before.get(k) != now.get(k)]
    if changed:
        return False, now, "changed: " + ", ".join(changed)
    if "reveal.pane" not in marks:
        return False, now, "launch not settled (no reveal.pane mark)"
    if which == "chat" and "agent_pane.painted" not in marks:
        return False, now, "shown chat not drawn (no agent_pane.painted mark)"
    return True, now, ""


def live_turn(inst: Instance, chat: str, n: int, seconds: float = 30.0) -> tuple[int | None, str]:
    """(ms from send to answer, why not): a new turn through the reattached chat, answered by the test agent."""
    had = chat_messages(inst, chat)
    if had < 0:
        return None, "the chat could not be read before the live turn"
    started = time.monotonic()
    sent = inst.cmux("agents", "chat", "send", chat, "--", f"{PROMPT} live {n}", timeout=30)
    if isinstance(sent, dict) and sent.get("error"):
        return None, f"chat send failed: {sent['error']}"
    if not wait(lambda: chat_messages(inst, chat) >= had + 2, seconds, 0.1):
        return None, f"the live turn was not answered within {seconds:.0f} s ({chat_messages(inst, chat)} messages, had {had})"
    return round((time.monotonic() - started) * 1000), ""


def page_live_event(inst: Instance, seconds: float = 20.0) -> tuple[bool | None, str]:
    """(the shown chat page reported a live event, detail); None when the build does not serve debug.agent_pane."""
    first = call(inst.sock, "debug.agent_pane", {"action": "perf_stats"}, timeout=10)
    if first.get("error"):
        return None, f"not served by this build ({str(first['error'])[:120]})"
    def live():
        stats = call(inst.sock, "debug.agent_pane", {"action": "perf_stats"}, timeout=10)
        launch = stats.get("launch") if isinstance(stats, dict) else None
        return isinstance(launch, dict) and "liveEvent_epoch_ms" in launch
    return bool(wait(live, seconds, 0.25)), ""


SHIFT_PT = 1.0  # a row that moves or resizes more than this between two display frames shifted


def layout_film(report: dict | None, launch_ms: float | None = None) -> dict:
    """The sidebar's launch film (`debug.sidebar_rows {motion: "stop"}` of a relaunch started with
    CMUX_BENCH_LAUNCH_MOTION=1: every display frame from the window's first, each row's presented rect) as a verdict.

    hq#18554 ask 2, Leo: "the sometimes insanely slow loading speed of the restarts and the layout settling ... 1. sidebar
    shift 2. agent chat shift". The cached layout should be the final one at frame 0, so after the first frame no row
    may move, resize, appear or vanish. `shifts`: row steps over SHIFT_PT between consecutive frames, the row shown in
    both; `added` / `removed`: rows that appear or go after the first frame; `blank_frames`: frames with no row;
    `settled_ms`: the last frame that changed anything, in ms since the process started (`process_start_media` maps the
    frames' clock); `first_ms` the first frame's. `events`: the first 20 changes, for reading which row did it.
    """
    if not isinstance(report, dict) or not isinstance(report.get("frames"), list):
        return {"error": f"no film: {str(report)[:200]}"}
    zero = report.get("process_start_media")
    frames = [f for f in report["frames"] if isinstance(f, dict) and isinstance(f.get("views"), dict)]

    def ms(frame):
        return round((frame["t"] - zero) * 1000) if isinstance(zero, (int, float)) and isinstance(frame.get("t"), (int, float)) else None

    def shown(frame):
        return {k: v for k, v in frame["views"].items() if isinstance(v, list) and len(v) >= 4 and (len(v) < 5 or v[4] > 0.01)}

    out: dict = {"frames": len(frames), "shifts": 0, "added": 0, "removed": 0, "blank_frames": 0, "events": [],
                 "first_ms": ms(frames[0]) if frames else None, "settled_ms": None}
    moved_rows: dict[str, float] = {}
    prev = None
    for frame in frames:
        rows = shown(frame)
        if not rows:
            out["blank_frames"] += 1
        if prev is not None:
            changes = []
            for key, rect in rows.items():
                if key not in prev:
                    out["added"] += 1
                    changes.append(("added", key, None))
                    continue
                delta = max(abs(a - b) for a, b in zip(rect[:4], prev[key][:4]))
                if delta > SHIFT_PT:
                    out["shifts"] += 1
                    moved_rows[key] = max(moved_rows.get(key, 0.0), delta)
                    changes.append(("shift", key, round(delta, 1)))
            for key in prev.keys() - rows.keys():
                out["removed"] += 1
                changes.append(("removed", key, None))
            if changes:
                out["settled_ms"] = ms(frame)
                for kind, key, delta in changes:
                    if len(out["events"]) < 20:
                        out["events"].append({"ms": ms(frame), "kind": kind, "row": key, **({"pt": delta} if delta else {})})
        prev = rows
    if out["settled_ms"] is None:
        out["settled_ms"] = out["first_ms"]
    out["rows_shifted"] = len(moved_rows)
    out["max_shift_pt"] = round(max(moved_rows.values()), 1) if moved_rows else 0.0
    out["final_rows"] = len(prev or {})
    return out


def page_marks(inst: Instance, *, timeout: float = 10.0) -> dict[str, int]:
    """The shown chat page's own launch marks (perf.ts `launchTimeline`: page origin, handshake asked and answered,
    connect, first event) in ms since the app process started, beside the app's marks. Without them the ~300 ms from
    `chat_page.setup_done` to `agent_pane.transport_open_start` could not be split (2026-11-22). Empty when the build
    serves neither."""
    stats = call(inst.sock, "debug.agent_pane", {"action": "perf_stats"}, timeout=timeout)
    launch = stats.get("launch") if isinstance(stats, dict) else None
    if not isinstance(launch, dict):
        return {}
    timings = call(inst.sock, "debug.timings", timeout=timeout)
    zero = timings.get("process_start_epoch_ms") if isinstance(timings, dict) else None
    if not isinstance(zero, (int, float)):
        return {}
    return {f"page.{name.removesuffix('_epoch_ms')}": round(at - zero) for name, at in launch.items()
            if name.endswith("_epoch_ms") and isinstance(at, (int, float))}


def front(topo: dict | None) -> list[dict]:
    """What each visible window shows: its workspace (name, kind) and every pane's selected tab (kind, page, session).
    Ids are left out: a relaunch keeps them, but the compare is about what a person sees."""
    shown = []
    for window in (topo or {}).get("windows") or []:
        if not (isinstance(window, dict) and window.get("visible")):
            continue
        ws = next((w for w in topo.get("workspaces") or [] if isinstance(w, dict) and w.get("id") == window.get("workspace")), {})
        tabs = [{k: t.get(k) for k in ("kind", "page", "agent_session")} for s_ in ws.get("screens") or []
                for p in (s_ or {}).get("panes") or []
                for t in (p or {}).get("tabs") or [] if isinstance(t, dict) and t.get("id") == p.get("selected_tab")]
        shown.append({"workspace": ws.get("name"), "kind": ws.get("kind"), "selected": tabs})
    return shown


FRONTS = ("terminal", "chat", "home", "first-run")


def fronted(shown: list[dict], which: str, made: dict) -> bool:
    """`shown` (front()) has the round's front in a visible window: l5-a on its terminal, l5-b on the chat, or Home."""
    for window in shown:
        selected = window.get("selected") or []
        if which == "terminal" and window.get("workspace") == "l5-a" and any(t.get("kind") == "terminal" for t in selected):
            return True
        if which == "chat" and window.get("workspace") == "l5-b" and any(t.get("agent_session") == made["chat"] for t in selected):
            return True
        # Home's workspace has no kind in the topology (null on nightly 4191131679101): its name and page say it.
        home = window.get("kind") == "home" or window.get("workspace") == "Home"
        if which == "home" and home and any(t.get("page") == "home-dock" for t in selected):
            return True
        # The fresh home's first-run Home: its cover leaves the pane with no selected tab (cmux#36274).
        if which == "first-run" and home and not selected:
            return True
    return False


def still_running(error) -> bool:
    """The CLI's own deadline passed while the app was still doing the action ("state": "in_progress", not_run false):
    the focus is under way, not refused, so the front check after it decides (pure). Nightly 4632039939901 round 10
    failed here at load 18: `tab focus` past its 1999 ms deadline with the work done and its opens still closing."""
    text = error if isinstance(error, str) else json.dumps(error, default=str)
    start = text.find("{")
    try:
        answer = json.loads(text[start:]) if start >= 0 else {}
    except ValueError:
        return False
    data = answer.get("data") if isinstance(answer, dict) else None
    return (isinstance(data, dict) and answer.get("code") == "timeout" and data.get("state") == "in_progress"
            and data.get("not_run") is False)


def put_front(inst: Instance, which: str, made: dict) -> str | None:
    """Puts the round's front in the front window before the quit, as a person leaves it; None, or why it failed."""
    if which == "first-run":
        steps = []  # nothing to do: it holds only while nothing has changed the front since the first launch
    elif which == "home":
        steps = [lambda: call(inst.sock, "action.run", {"action": "home.show", "focus": True}, timeout=15)]
    else:
        ws, tab = (made["workspace_a"], made["terminal_tab"]) if which == "terminal" else (made["workspace_b"], made["chat_tab"])
        if not (ws and tab):
            return f"no {which} tab recorded at seed"
        steps = [lambda: inst.cmux("workspace", ws, "focus"), lambda: inst.cmux("tab", tab, "focus")]
    for step in steps:
        answer = step()
        if isinstance(answer, dict) and answer.get("error") and not still_running(answer["error"]):
            return f"putting {which} in front failed: {answer['error']}"
    if not wait(lambda: fronted(front(inst.topology()), which, made), 0 if which == "first-run" else 10, 0.1):
        return f"{which} never showed in the front window: {json.dumps(front(inst.topology()))[:300]}"
    return None


def uptime_ns() -> int:
    """`CLOCK_UPTIME_RAW` nanoseconds, the clock of the app's stall records (0 off macOS)."""
    clock = getattr(time, "CLOCK_UPTIME_RAW", None)
    return time.clock_gettime_ns(clock) if clock is not None else 0


# Stalls kept per round, and app frames kept per stall. A `--stall-ms` run (a lower watchdog threshold) keeps more:
# the stalls under 50 ms that add up to a gap between two launch marks.
STALLS_KEPT, STALL_FRAMES = 8, 10
SHORT_STALLS_KEPT = 64
STALL_IMAGES = ("CmuxNext", "Ghostty", "ghostty", "CEF", "cef_", "Chromium")


def symbolize_frames(app: Path, frames: list[str]) -> list[str]:
    """`CmuxNextApp +0x1234` frames named with `atos` against the bundle's executable (one call for all of
    them); the rest, and every frame when atos fails, as they came. The watchdog's offsets are from the image's
    header, which a main executable loads at __TEXT's 0x100000000."""
    import fresh_home_launch_smoke as smoke
    try:
        _, executable = smoke.bundle_info(app)
    except Exception:
        return frames
    picked = [(i, int(f.split("+0x", 1)[1], 16)) for i, f in enumerate(frames)
              if f.startswith(executable + " +0x") and all(c in "0123456789abcdef" for c in f.split("+0x", 1)[1])]
    if not picked:
        return frames
    try:
        done = run_bounded(["xcrun", "atos", "-o", str(app / "Contents" / "MacOS" / executable), "-l", "0x100000000",
                               *[hex(0x100000000 + off) for _, off in picked]], capture_output=True, text=True, timeout=60)
    except Exception:
        return frames
    names = done.stdout.splitlines()
    if done.returncode != 0 or len(names) != len(picked):
        return frames
    out = list(frames)
    for (i, _), name in zip(picked, names):
        out[i] = f"{executable} {name.strip()}"[:160]
    return out


def launch_stalls(inst: "Instance", spawned_ns: int, window_ms: float = 6000, app: Path | None = None,
                  kept: int = STALLS_KEPT) -> list[dict]:
    """The relaunched app's main-thread stalls (`debug.hangs`, every one past the watchdog's 50 ms threshold) in its
    first `window_ms`, by start: `at_ms` from the spawn (the launch marks' clock to within the spawn's few ms), length,
    CPU (close to `ms`: app work; much lower: a wait), the scheduled task it caught, and the app's own frames of its
    one stack sample. The launch marks say when each step ran but not what held the main thread between two of them
    (run 2: ~290-370 ms between `cef.step.create_window` and `cef.step.first_window` with little marked in between)."""
    if not spawned_ns:
        return []
    hangs = call(inst.sock, "debug.hangs", {"limit": max(32, kept * 4)}, timeout=10)
    out = []
    for record in hangs.get("records") or []:
        at_ms = (float(record.get("start_uptime_ns") or 0) - spawned_ns) / 1e6
        if not 0 <= at_ms <= window_ms:
            continue
        frames = [str(f) for f in record.get("frames") or []]
        if app is not None:
            frames = symbolize_frames(app, frames)
        ours = [f[:160] for f in frames if any(k in f for k in STALL_IMAGES)][:STALL_FRAMES]
        out.append({"at_ms": round(at_ms), "ms": round(float(record.get("duration_ms") or 0)),
                    "cpu_ms": round(float(record.get("cpu_ms") or 0)), "kind": record.get("kind"),
                    "task": record.get("task_owner"), "frames": ours or [f[:110] for f in frames[:STALL_FRAMES]]})
    return sorted(out, key=lambda r: r["at_ms"])[:kept]


def round_once(n: int, process, inst: Instance, app: Path, env: dict, before: dict, made: dict, args, out: Path):
    """One quit and relaunch; returns (row, the new process). `before` takes the chat's state after a live turn."""
    which = args.fronts[(n - 1) % len(args.fronts)]
    row: dict = {"round": n, "front": which, "pid_before": process.pid}
    failed = put_front(inst, which, made)
    row["front_before"] = front(inst.topology())
    if failed:
        row["failures"] = [failed]
        safe_print("L5-ROUND " + json.dumps(row, default=str), flush=True)
        return row, process
    ps_before = app_processes(app)
    quitting_fd = MARKS_FDS.pop(process.pid, None)
    asked = time.monotonic()
    reply = call(inst.sock, "action.run", {"action": "quitKeepSessions"}, timeout=10)
    row["quit_reply"] = reply.get("error") or "ok"
    try:
        process.wait(timeout=20)
    except subprocess.TimeoutExpired:
        row["quit_ms"] = None
        row["failures"] = ["the app did not end within 20 s of Quit and Keep Sessions"]
        process.kill()
        process.wait(timeout=10)
    gone = time.monotonic()
    row.setdefault("quit_ms", round((gone - asked) * 1000))
    ps_after = app_processes(app)
    # Where the quit went, for an app this check started: each `quit.*` mark, ms after quit.requested.
    # No `quit.engines_stopped` means the quit deadline ended the process inside CefShutdown.
    if marks_of_quit := quit_marks(read_ended(quitting_fd)):
        row["quit_marks"] = marks_of_quit
    # The daemon must have kept the terminal's process through the quit.
    try:
        os.kill(made["terminal_pid"], 0)
        row["terminal_alive_while_quit"] = True
    except OSError:
        row["terminal_alive_while_quit"] = False
    if os.path.exists(inst.sock):
        try:
            os.remove(inst.sock)  # the old app's socket file: only the relaunched app's counts
        except OSError:
            pass
    # --layout-film: the relaunched app samples its sidebar per display frame from its first window (bench hooks).
    spawned_ns = uptime_ns()
    run_env = {**env, "CMUX_BENCH_LAUNCH_MOTION": "1"} if args.layout_film else env
    if args.stall_ms:
        run_env = {**run_env, "CMUX_NEXT_HANG_THRESHOLD_MS": str(args.stall_ms)}
    process, marks_read, _ = launch(app, run_env, out / "app-relaunched.log")
    row["pid_after"] = process.pid
    launched = time.monotonic()
    row["relaunch_ms"] = round((launched - asked) * 1000)
    deadline = launched + args.settle
    ok, now, why = False, None, "never polled"
    done = launched
    marks_text = b""
    # The app's own launch marks (ms since its process started, LaunchMarkSink), first of each, read as they come:
    # usable needs the launch settled (reveal.pane), and they say which wait the control socket sat behind.
    marks: dict[str, float] = {}

    def drain():
        nonlocal marks_text
        try:
            while chunk := os.read(marks_read, 1 << 16):
                marks_text += chunk
        except (BlockingIOError, OSError):
            pass
        whole, _, marks_text = marks_text.rpartition(b"\n")
        for line in whole.decode(errors="replace").splitlines():
            name, _, ms = line.rpartition(" ")
            try:
                marks.setdefault(name, round(float(ms)))
            except ValueError:
                pass
    timeline = row.setdefault("timeline", [])  # [ms since the quit, what still stops it], one entry per change
    while time.monotonic() < deadline and process.poll() is None:
        # Usable counts to the end of the poll that found it so: a field may only have matched during the poll's
        # own reads, so its start would undercount. ready_ms keeps the start as the lower bound.
        drain()
        polled = time.monotonic()
        ok, now, why = usable(inst, before, made["chat"], row["front_before"], which, marks)
        reason = why.split(" (")[0] if not ok else "usable"
        if not timeline or timeline[-1][1] != reason:
            timeline.append([round((polled - asked) * 1000), reason])
        if ok:
            done = time.monotonic()
            row["ready_ms"] = round((polled - asked) * 1000)
            break
        time.sleep(POLL_S)
    drain()  # the pipe stays open (MARKS_FDS): the next round reads this process's quit marks from it
    # The chat drawn live: the page's own app painted it (`agent_pane.page_painted`), not the inert saved copy that
    # `agent_pane.painted` also counts (a usable round can come ~500 ms before it, bench fc27ac4f, 2026-11-23). Not
    # budgeted; a build without the mark reads None after PAGE_PAINT_WAIT_S.
    if ok and which == "chat":
        until = time.monotonic() + PAGE_PAINT_WAIT_S
        while PAGE_PAINTED_MARK not in marks and time.monotonic() < until and process.poll() is None:
            time.sleep(POLL_S)
            drain()
    row["marks"] = marks
    if process.poll() is None:
        row["stalls"] = launch_stalls(inst, spawned_ns, app=app, kept=SHORT_STALLS_KEPT if args.stall_ms else STALLS_KEPT)
    if which == "chat":
        row["page_painted_ms"] = marks.get(PAGE_PAINTED_MARK)
        # A round that never got usable still drew its chat: the page's own marks split its paint time (a usable
        # round reads them after its live turn, below). Every chat round of run 2 failed on "l5 workspaces not
        # back", so `page.*` never landed and the ~1 s from transport_open to page_painted could not be split.
        if not ok and process.poll() is None:
            marks.update(page_marks(inst))
    row["front_after"] = front(inst.topology())
    row["usable"] = ok
    row["quit_to_usable_ms"] = round((done - asked) * 1000) if ok else None
    row["launch_to_usable_ms"] = round((done - launched) * 1000) if ok else None
    row["state_after"] = now if now is not None else state(inst)
    failures = row.setdefault("failures", [])
    if process.poll() is not None:
        failures.append(f"the relaunched app exited (status {process.poll()})")
    if not ok:
        failures.append(f"not usable within {args.settle:.0f} s of the relaunch: {why}")
    elif row["quit_to_usable_ms"] > args.budget_ms:
        failures.append(f"usable {row['quit_to_usable_ms']} ms after the quit, over the {args.budget_ms} ms budget")
    if args.layout_film:
        # Rows that arrive late (Cloud sections, the daemon's tree) still count: the film runs --film-tail s past usable.
        if ok:
            time.sleep(args.film_tail)
        film = layout_film(call(inst.sock, "debug.sidebar_rows", {"motion": "stop"}, timeout=20))
        row["sidebar_film"] = film
        if args.fail_on_shift:
            if "error" in film:
                failures.append(f"sidebar film: {film['error']}")
            elif film["shifts"] or film["added"] or film["removed"] or film["blank_frames"]:
                failures.append(f"sidebar layout changed after its first frame: {film['shifts']} shifts, {film['added']} rows "
                                f"added, {film['removed']} removed, {film['blank_frames']} blank frames, settled at "
                                f"{film['settled_ms']} ms")
    if not row["terminal_alive_while_quit"]:
        failures.append(f"the terminal's process {made['terminal_pid']} ended with the app")
    if not ok or not row["terminal_alive_while_quit"]:
        diagnosis = daemon_diagnosis(inst.home, out, ps_before, ps_after)
        safe_print("L5-DAEMON-DIAG " + json.dumps({"round": n, **diagnosis}, default=str), flush=True)
    if ok and which == "chat":
        # After the budgeted time: the chat answers through the relaunched app's reattached session.
        row["live_ms"], why_not = live_turn(inst, made["chat"], n)
        if row["live_ms"] is None:
            failures.append(why_not)
        row["page_live_event"], detail = page_live_event(inst)
        if row["page_live_event"] is False:
            failures.append("the shown chat page reported no live event within 20 s (debug.agent_pane perf_stats)")
        elif detail:
            row["page_live_event_detail"] = detail
        marks.update(page_marks(inst))
        # The next rounds compare against the chat with its new turn.
        after = state(inst)
        if "chat" in after:
            before["chat"] = after["chat"]
    safe_print("L5-ROUND " + json.dumps(row, default=str), flush=True)
    return row, process


def bundle_identity(app: Path) -> dict:
    """Observed native bundle stamps, never the harness checkout or feed tip's identity."""
    try:
        with (app / "Contents" / "Info.plist").open("rb") as handle:
            info = plistlib.load(handle)
    except (OSError, ValueError, TypeError, OverflowError, ExpatError, plistlib.InvalidFileException):
        info = {}
    if not isinstance(info, dict):
        info = {}

    def field(key, pattern):
        value = info.get(key)
        return value if isinstance(value, str) and re.fullmatch(pattern, value) else None

    commit = field("CMUXCommit", r"[0-9a-f]{7,40}")
    return {
        "build": field("CFBundleVersion", r"[0-9]{1,64}(?:\.[0-9]{1,64}){0,2}"),
        "bundle_id": field("CFBundleIdentifier", r"[A-Za-z0-9.-]{1,255}"),
        "bundle_commit": commit,
        "source_precision": "full" if commit and len(commit) == 40 else "prefix" if commit else "unavailable",
    }


def check(args) -> int:
    import fresh_home_launch_smoke as smoke
    import stable_next_ui_journey as ui
    result: dict = {"rounds": [], "budget_ms": args.budget_ms, "artifact": None}

    def journey(process, socket_path, env, app, out, report):
        result["artifact"] = bundle_identity(Path(app))
        safe_print("L5-ARTIFACT " + json.dumps(result["artifact"]), flush=True)
        out = Path(out) if out else Path(env["HOME"]).parent
        inst = Instance(str(socket_path), str(app), env["HOME"])
        try:
            made = seed(inst, args.fake_agent, os.path.join(env["HOME"], "l5-work"), front_terminal=False)
        except RuntimeError as error:
            result["seed_error"] = str(error)
            return [f"seed: {error}"]
        before = state(inst)
        result["before"] = before
        rows_before = list(inst.last_rows)
        missing = [k for k in KEYS if k not in before or (k == "workspaces" and before[k] < 2)
                   or (k == "chat" and before[k].endswith(":no-tab"))]
        if missing:
            return [f"seed: the state probe cannot read {', '.join(missing)} before the quit: {before}"]
        failures = []
        for n in range(1, args.rounds + 1):
            row, process = round_once(n, process, inst, Path(app), env, before, made, args, out)
            if any("scrollback_sha256" in f for f in row["failures"]) and args.out:
                # Both texts, so the change can be read (a size-dependent digest looks the same as a lost line).
                for name, rows in (("before", rows_before), (f"round{n}-after", inst.last_rows)):
                    Path(args.out, f"scrollback-{name}.txt").write_text("\n".join(rows) + "\n")
            result["rounds"].append(row)
            failures += [f"round {n}: {f}" for f in row["failures"]]
            if process.poll() is not None:
                break
        # The relaunched process is not the one the smoke started: end it here, through its own quit.
        call(inst.sock, "action.run", {"action": "quitEndEverything"}, timeout=10)
        try:
            process.wait(timeout=20)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait(timeout=10)
        # The seeded process, by the pid it wrote: its command line does not name the run's root, so the smoke's
        # cleanup would not find it if the quit above left it.
        try:
            os.kill(made["terminal_pid"], 15)
        except OSError:
            pass
        return failures

    smoke.AFTER_RENDER = journey
    def prepare(env):
        smoke.login_keychain(env)  # this smoke's own CannotRun, which its main reports (ui loads its own copy)
        # Before the launch: the app's acpmux reads the harness folder when it starts, and on a NIGHTLY
        # `cmux harness reload` after the launch did not reach it ("unknown harness l5fake", nightly 4191131679101).
        # A DEV build (dmg=build) reads harnesses from its own acpmux build home unless the run names its config
        # root (acpmux ProfileSources::current), so the run names ~/.config, the folder write_harness fills.
        env["XDG_CONFIG_HOME"] = str(Path(env["HOME"]) / ".config")
        write_harness(env["HOME"], args.fake_agent)

    smoke.PREPARE_HOME = prepare
    argv = ["--seconds", "1", *(["--dmg", args.dmg] if args.dmg else ["--app", args.app]), *(["--out", args.out] if args.out else [])]
    status = smoke.main(argv)
    times = [r["quit_to_usable_ms"] for r in result["rounds"] if isinstance(r.get("quit_to_usable_ms"), int)]
    result["quit_to_usable_ms_max"] = max(times) if times else None
    result["quit_to_usable_ms_p50"] = sorted(times)[len(times) // 2] if times else None
    passed = status == 0 and len(result["rounds"]) == args.rounds and all(not r["failures"] for r in result["rounds"])
    result["verdict"] = "pass" if passed else "fail"
    if args.out:
        with open(Path(args.out) / "l5.json", "w") as handle:
            json.dump(result, handle, indent=2, default=str)
    print("L5 " + json.dumps({k: result.get(k) for k in ("verdict", "quit_to_usable_ms_p50", "quit_to_usable_ms_max",
                                                          "budget_ms", "seed_error", "artifact")}), flush=True)
    return 0 if passed else (status if status not in (0, None) else 1)


def main(argv: list[str] | None = None) -> int:
    import argparse
    argv = sys.argv[1:] if argv is None else argv
    if argv[:1] in (["seed"], ["state"]):
        sock, app = os.environ.get("CMUX_TRY_SOCKET"), os.environ.get("CMUX_TRY_APP")
        if not sock or not app:
            log("seed and state read the instance from CMUX_TRY_SOCKET and CMUX_TRY_APP")
            return 2
        home = os.environ.get("CMUX_TRY_HOME") or (process_home(os.environ["CMUX_TRY_PID"]) if os.environ.get("CMUX_TRY_PID") else None)
        if not home:
            log("cannot tell the instance's HOME: set CMUX_TRY_HOME or CMUX_TRY_PID")
            return 2
        inst = Instance(sock, app, home)
        if argv[0] == "state":
            print(json.dumps(state(inst)))
            return 0
        fake = os.environ.get("CMUX_TRY_FAKE_AGENT") or str(DEFAULT_FAKE_AGENT)
        try:
            seed(inst, fake, os.path.join(os.path.dirname(inst.record) or "/tmp", "l5-work"))
        except RuntimeError as error:
            log(f"seed: {error}")
            return 1
        return 0
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--app")
    source.add_argument("--dmg")
    parser.add_argument("--rounds", type=int, default=3)
    parser.add_argument("--fronts", default="terminal,chat",
                        help="what each round leaves in front at the quit, cycled over the rounds: " + ", ".join(FRONTS))
    parser.add_argument("--budget-ms", type=int, default=3000)
    parser.add_argument("--stall-ms", type=int, default=0,
                        help="the relaunched app's watchdog threshold (CMUX_NEXT_HANG_THRESHOLD_MS, 4-1000); 0 keeps its 50 ms. "
                             "Lower names the short main-thread turns that add up to a gap between launch marks")
    parser.add_argument("--settle", type=float, default=30.0, help="seconds a relaunch may take to become usable")
    parser.add_argument("--fake-agent", default=str(DEFAULT_FAKE_AGENT))
    parser.add_argument("--out")
    parser.add_argument("--layout-film", action="store_true",
                        help="film the relaunched sidebar per display frame (a bench-hooks build) and report its shifts "
                             "and settle time per round (sidebar_film); the sampling costs main-thread time, so the "
                             "round's times are not the clean ones")
    parser.add_argument("--film-tail", type=float, default=3.0, help="seconds the film runs on past usable")
    parser.add_argument("--fail-on-shift", action="store_true",
                        help="with --layout-film: a round fails on any sidebar shift, row added or removed, or blank frame")
    args = parser.parse_args(argv)
    if args.fail_on_shift and not args.layout_film:
        parser.error("--fail-on-shift needs --layout-film")
    if args.rounds < 1:
        parser.error("--rounds must be at least 1")
    args.fronts = [f.strip() for f in args.fronts.split(",") if f.strip()]
    if not args.fronts or any(f not in FRONTS for f in args.fronts):
        parser.error(f"--fronts takes {', '.join(FRONTS)}")
    return check(args)


if __name__ == "__main__":
    sys.exit(main())
