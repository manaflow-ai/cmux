#!/usr/bin/env python3
"""The driver of scripts/measure/claude-code-key-latency.sh (its header says what is measured and prints).

The fresh-home smoke launches cmux NEXT with the stand-in route in its environment and Claude Code where acpmux
looks for it, and calls `journey` once Home has rendered. Per duress the journey:
  1. makes the cmux chat (a new one, or the long history adopted) and shows it in its own workspace;
  2. starts Claude Code in a Terminal.app instance of its own (a new chat, or the same history resumed);
  3. under stream and long-stream sends both the prompt the route answers with a long streaming reply, and waits
     until both replies stream;
  4. runs the key helper on the two, rotating per round, and prints what the route streamed meanwhile;
  5. ends the replies and the Terminal instance, then does 2 to 4 again for Claude Code in a cmux terminal pane.
Everything it starts it stops; a step that cannot run prints `KEYLAT <input> blocked: <why>` and the rest goes on.
"""
from __future__ import annotations

import json
import os
import shlex
import signal
import socket
import subprocess
import sys
import time
import urllib.request
from pathlib import Path

here, out, work, keylat, claude, route, rounds, per_round, gap_ms, turns, duress_list, claude_version, dmg = sys.argv[1:14]
SAMPLE = len(sys.argv) > 14 and sys.argv[14] == "1"
# chatperf=1: the chat page's own capture (`agent.chat.perf`, webviews chatPerfCapture.ts) runs while the composer's
# keys are typed under a streaming duress: each key's Event Timing phases joined to the long animation frames they
# waited behind and painted in, from inside Chromium, where `sample` sees only stacks (ask-1105ee4cc6 p5).
CHATPERF = len(sys.argv) > 15 and sys.argv[15] == "1"
CHATPERF_SECONDS = 60
# tunable=KEY[,KEY]: Debug Settings toggles turned on for this launch, through an override file of this run's own that
# the app is pointed at (CMUX_NEXT_DEBUG_TUNABLES_FILE), so a setting that is off by default has a row beside the
# default's on the same Mac. Nothing is written to the build's own file, and the build's default is not changed.
TUNABLES = [key for key in (sys.argv[16] if len(sys.argv) > 16 else "").split(",") if key]
sys.path.insert(0, os.path.join(here, "scripts", "ci"))
import fresh_home_launch_smoke as smoke  # noqa: E402
sys.path.append(os.path.join(os.path.dirname(os.path.abspath(__file__)), '../cmux-next'))
try:
    from safe_log import safe_print  # noqa: E402  (a line in a cleanup path never skips the kill)
except ImportError:  # a copy of this script outside scripts/: the same helper (scripts/cmux-next/safe_log.py)
    def safe_print(*args, **kwargs):
        try:
            print(*args, **kwargs)
        except (BrokenPipeError, OSError, ValueError):
            pass

KEY = "sk-ant-placeholder-keylat-no-credential"  # the stand-in route asks for none; Claude Code wants one set
MODEL = "claude-haiku-5-5"  # a name only: the route answers every model alike
PROMPT = "keylat-stream: write the long reply"
ROUTE_ENV = {"ANTHROPIC_BASE_URL": route, "ANTHROPIC_API_KEY": KEY, "DISABLE_AUTOUPDATER": "1",
             "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1"}
TERMINAL = "/System/Applications/Utilities/Terminal.app"
HISTORY = os.path.join(here, "scripts", "measure", "claude_code_key_latency_history.py")
SUFFIX = {"idle": "", "stream": "-stream", "long-stream": "-long-stream"}


def say(*words):
    print("KEYLAT-LOG", *words, flush=True)


def blocked(name, why):
    print(f"KEYLAT {name} blocked: {str(why)[:300]}", flush=True)


def rpc(sock_path, method, params=None, timeout=30.0):
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as conn:
            conn.settimeout(timeout)
            conn.connect(str(sock_path))
            conn.sendall((json.dumps({"id": 1, "method": method, "params": params or {}}) + "\n").encode())
            buf = b""
            while b"\n" not in buf:
                chunk = conn.recv(1 << 22)
                if not chunk:
                    break
                buf += chunk
        reply = json.loads(buf.split(b"\n", 1)[0])
        return reply.get("result") if reply.get("ok") else {"error": reply.get("error")}
    except (OSError, ValueError) as error:
        return {"error": str(error)}


def action(sock_path, name, focus=False, target=None, **args):
    params = {"action": name, "args": args, "origin": "script"}
    if focus:
        params["focus"] = True
    if target:
        params["target"] = target
    return rpc(sock_path, "action.run", params, timeout=60)


def created(reply, prefix):
    found = [str(item) for item in (reply or {}).get("created", []) if str(item).startswith(prefix)] if isinstance(reply, dict) else []
    return found[0] if found else None


def route_state() -> dict:
    try:
        with urllib.request.urlopen(route + "/keylat/state", timeout=5) as reply:
            return json.loads(reply.read())
    except (OSError, ValueError):
        return {}


def route_stop():
    try:
        urllib.request.urlopen(urllib.request.Request(route + "/keylat/stop", data=b"{}", method="POST"), timeout=5).read()
    except OSError as error:
        say(f"route stop: {error}")
    deadline = time.monotonic() + 20
    while route_state().get("streams_live") and time.monotonic() < deadline:
        time.sleep(0.5)


def wait_streams(want: int, seconds: float) -> int:
    """Until `want` replies stream at once (a long history takes a while to load before its request goes out)."""
    deadline = time.monotonic() + seconds
    live = 0
    while time.monotonic() < deadline:
        live = int(route_state().get("streams_live") or 0)
        if live >= want:
            break
        time.sleep(0.5)
    return live


def history(config_dir: str, cwd: str) -> str | None:
    done = subprocess.run([sys.executable, "-I", HISTORY, "--config-dir", config_dir, "--cwd", cwd, "--turns", turns,
                           "--version", claude_version], capture_output=True, text=True, timeout=300)
    try:
        made = json.loads(done.stdout)
    except ValueError:
        say(f"history: {(done.stderr or done.stdout).strip()[-300:]}")
        return None
    say(f"history {made['turns']} turns, {made['records']} records, {made['bytes']} bytes at {made['path']}")
    return made["session_id"]


# --- Claude Code in a terminal ---

class Tui:
    """One Claude Code prompt from its own fresh HOME: the command file a terminal runs, and what to end after."""

    def __init__(self, name: str, duress: str):
        self.name = name
        self.home = Path(work) / "homes" / name
        self.cwd = self.home / "project"
        config = self.home / ".claude"
        for folder in (self.cwd, config, self.home / "tmp"):
            folder.mkdir(parents=True, exist_ok=True)
        self.cwd = Path(os.path.realpath(self.cwd))
        # First-run pages answered ahead (theme, the key's approval, the folder's trust), so the prompt is what shows.
        (config / ".claude.json").write_text(json.dumps({
            "hasCompletedOnboarding": True, "theme": "dark",
            "customApiKeyResponses": {"approved": [KEY[-20:]], "rejected": []},
            "projects": {str(self.cwd): {"hasTrustDialogAccepted": True, "hasCompletedProjectOnboarding": True}}}))
        words = [claude, "--model", MODEL]
        self.ready = True
        if duress == "long-stream":
            session = history(str(config), str(self.cwd))
            self.ready = session is not None
            words += ["--resume", session or ""]
        if duress != "idle":
            words.append(PROMPT)
        env = {"HOME": str(self.home), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "TERM": "xterm-256color",
               "LANG": "en_US.UTF-8", "TMPDIR": str(self.home / "tmp") + "/", "CLAUDE_CONFIG_DIR": str(config),
               "USER": os.environ.get("USER") or os.environ.get("LOGNAME") or "", **ROUTE_ENV}
        self.command = self.home / "claude-code.command"
        self.command.write_text("#!/bin/bash\nclear\ncd " + shlex.quote(str(self.cwd)) + " && exec /usr/bin/env -i "
                                + " ".join(f"{k}={shlex.quote(v)}" for k, v in env.items()) + " "
                                + " ".join(shlex.quote(w) for w in words) + "\n")
        self.command.chmod(0o755)

    def claude_pids(self) -> list[int]:
        """The Claude Code processes of this home: their command line names nothing unique, their environment does,
        so they are found by the working directory only this run uses."""
        done = subprocess.run(["/usr/sbin/lsof", "-a", "-d", "cwd", "-c", "claude", "-Fpn"], capture_output=True, text=True)
        pids, pid = [], None
        for line in done.stdout.splitlines():
            if line.startswith("p"):
                pid = int(line[1:])
            elif line.startswith("n") and pid and line[1:] == str(self.cwd):
                pids.append(pid)
        return pids

    def end(self):
        for pid in self.claude_pids():
            try:
                os.kill(pid, signal.SIGTERM)
            except OSError:
                pass


def terminal_pids() -> set[int]:
    done = subprocess.run(["/usr/bin/pgrep", "-x", "Terminal"], capture_output=True, text=True)
    return {int(word) for word in done.stdout.split()}


def start_terminal(tui: Tui):
    """A Terminal.app instance of this run's own, running the command file. Through LaunchServices as a person opens
    one (`open -n`); where that starts nothing (a step outside a LaunchServices session), the binary itself with the
    file as its document. Returns (pid, popen or None, how)."""
    before = terminal_pids()
    opened = subprocess.run(["/usr/bin/open", "-n", "-a", TERMINAL, str(tui.command)], capture_output=True, text=True)
    deadline = time.monotonic() + 15
    while time.monotonic() < deadline:
        new = terminal_pids() - before
        if new:
            return max(new), None, "open -n"
        time.sleep(0.5)
    say(f"open -n Terminal started nothing ({(opened.stderr or '').strip()[:200]}); running its binary")
    log = open(Path(out) / f"{tui.name}.log", "wb")
    process = subprocess.Popen([TERMINAL + "/Contents/MacOS/Terminal", str(tui.command)], stdin=subprocess.DEVNULL,
                               stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
    time.sleep(5)  # harness: its first window
    return (process.pid, process, "binary") if process.poll() is None else (None, None, f"exit {process.returncode}")


def stop_pid(pid: int):
    for sig, wait in ((signal.SIGTERM, 5), (signal.SIGKILL, 3)):
        try:
            os.kill(pid, sig)
        except OSError:
            return
        deadline = time.monotonic() + wait
        while time.monotonic() < deadline:
            try:
                os.kill(pid, 0)
            except OSError:
                return
            time.sleep(0.2)


# --- the cmux chat ---

class Cmux:
    def __init__(self, process, socket_path, env, app):
        self.pid, self.socket, self.env, self.app = process.pid, socket_path, dict(env), Path(app)
        self.acpmux = next((str(self.app / rel) for rel in ("Contents/Resources/bin/acpmux", "Contents/MacOS/acpmux",
                                                             "Contents/Helpers/acpmux")
                            if os.access(self.app / rel, os.X_OK)), None)
        self.cwd = os.path.realpath(os.path.join(env["HOME"], "project"))

    def acp(self, *words, timeout=120):
        try:
            done = subprocess.run([self.acpmux, *words], capture_output=True, text=True, timeout=timeout, env=self.env,
                                  cwd=self.cwd)
            return done.returncode, done.stdout, done.stderr
        except subprocess.TimeoutExpired:
            return 124, "", f"timed out after {timeout} s"

    def chat(self, duress: str) -> tuple[str | None, str]:
        """The chat's acpmux session id: a new one whose first turn the route answered, or the history adopted."""
        if duress == "long-stream":
            if not HISTORY_SESSION.get("id"):
                return None, "the history could not be written"
            code, text, err = self.acp("chats", "open", "--json", "--cwd", self.cwd, f"claude-code:{HISTORY_SESSION['id']}", timeout=300)
        else:
            code, text, err = self.acp("new", "--json", "-d", "-m", f"claude/{MODEL}", "--cwd", self.cwd, "say ok", timeout=180)
        try:
            return json.loads(text)["sessionId"], ""
        except (ValueError, KeyError, TypeError):
            # The whole refusal: its head names what the agent said (the last 250 characters dropped it, d124a081).
            return None, f"acpmux exit {code}: {(err or text).strip()[:1500]}"

    def daemon(self) -> dict:
        """The serving daemon as `daemon status` reads it: pid, handoffs (restarts in place), exe."""
        try:
            status = json.loads(self.acp("--json", "daemon", "status", timeout=30)[1])
        except ValueError:
            return {}
        return {key: status.get(key) for key in ("pid", "handoffs", "exe", "build")} if isinstance(status, dict) else {}

    def with_route(self) -> None:
        """Put the route in the daemon's own environment. A restart in place (the same pid execs the build again)
        keeps the environment the app gave that daemon, not this CLI's; then only a stop and a start from this CLI
        make a daemon whose environment is this one."""
        before = self.daemon()
        code, text, err = self.acp("daemon", "restart", timeout=90)
        if code != 0:
            code, text, err = self.acp("daemon", "start", timeout=90)
        after = self.daemon()
        say(f"acpmux daemon with the route: exit {code} {(err or text).strip()[-200:]}; before {json.dumps(before)} "
            f"after {json.dumps(after)}")
        if code == 0 and before.get("pid") and before.get("pid") == after.get("pid"):
            self.fresh_daemon("the restart kept pid " + str(after.get("pid")))

    def fresh_daemon(self, why: str) -> None:
        stop = self.acp("daemon", "stop", "--end-agents", timeout=120)
        start = self.acp("daemon", "start", timeout=90)
        say(f"acpmux daemon stopped and started from this CLI ({why}): stop exit {stop[0]}, start exit {start[0]} "
            f"{(start[2] or start[1]).strip()[-200:]}; now {json.dumps(self.daemon())}")

    def why_refused(self) -> None:
        """What the daemon logged about a refused chat: the lines that name a sign-in, a login or the agent's exit."""
        home = Path(self.env["HOME"])
        logs = [Path(self.env["ACPMUX_HOME"]) / "daemon.log"] if self.env.get("ACPMUX_HOME") else []
        logs += [home / ".acpmux" / "daemon.log", *home.glob("*/daemon.log"), *home.glob(".*/daemon.log"),
                 *home.glob("Library/Application Support/*/daemon.log"), *home.glob("Library/Application Support/*/*/daemon.log")]
        words = ("sign", "logged in", "login", "auth", "exited", "anthropic", "claude")
        for log in dict.fromkeys(logs):
            try:
                lines = log.read_text(errors="replace").splitlines()
            except OSError:
                continue
            hits = [line for line in lines if any(word in line.lower() for word in words)]
            say(f"daemon log {log}: {len(lines)} lines, {len(hits)} on sign-in")
            for line in hits[-25:]:
                say(f"daemon log: {line[:400]}")

    def show(self, session: str) -> str | None:
        opened = action(self.socket, "agent.openSessionWorkspace", session=session)
        workspace = created(opened, "ws_")
        if not workspace:
            say(f"agent.openSessionWorkspace {session}: {json.dumps(opened)[:300]}")
            return None
        shown = action(self.socket, "goToWorkspace", focus=True, workspace=workspace)
        # The open answers the chat's tab (AgentSessionOpenAnswer `tab`), at the top or in the action's result.
        answer = opened if isinstance(opened, dict) else {}
        inner = answer.get("result") if isinstance(answer.get("result"), dict) else {}
        CHAT_TAB["id"] = answer.get("tab") or inner.get("tab") or created(opened, "tab_")
        say(f"cmux chat {session} in {workspace}: {json.dumps(shown)[:200]}")
        return workspace

    def send(self, session: str) -> str:
        code, text, err = self.acp("send", "--no-wait", session, PROMPT, timeout=60)
        return "" if code == 0 else f"acpmux send exit {code}: {(err or text).strip()[-250:]}"


HISTORY_SESSION: dict = {}
CHAT_TAB: dict = {}  # the shown chat's tab id (agent.openSessionWorkspace's created tab), for chatperf=1
SOCKET: dict = {}
APP_ENV: dict = {}


def prepare(env):
    """Before the app starts: the route in its environment (its acpmux daemon and every agent inherit it), Claude
    Code where acpmux looks for it, and the long history where Claude Code keeps conversations."""
    home = Path(env["HOME"])
    env.update(ROUTE_ENV)
    env["CLAUDE_CONFIG_DIR"] = str(home / ".claude")
    (home / ".local" / "bin").mkdir(parents=True, exist_ok=True)
    (home / ".claude").mkdir(parents=True, exist_ok=True)
    (home / "project").mkdir(parents=True, exist_ok=True)
    os.symlink(claude, home / ".local" / "bin" / "claude")
    # The route where Claude Code itself reads it, so the chat's agent has it whatever environment its daemon kept
    # (step d124a081: the chat ended "not signed in" and the route saw no request from it), and the first-run pages
    # answered ahead as the terminal rows' homes have them.
    (home / ".claude" / "settings.json").write_text(json.dumps({"env": ROUTE_ENV}))
    (home / ".claude" / ".claude.json").write_text(json.dumps({
        "hasCompletedOnboarding": True, "theme": "dark",
        "customApiKeyResponses": {"approved": [KEY[-20:]], "rejected": []},
        "projects": {os.path.realpath(home / "project"): {"hasTrustDialogAccepted": True,
                                                         "hasCompletedProjectOnboarding": True}}}))
    if TUNABLES:
        overrides = home / "keylat-debug-tunables.json"
        overrides.write_text(json.dumps({"version": 1, "values": {key: True for key in TUNABLES}}, sort_keys=True))
        env["CMUX_NEXT_DEBUG_TUNABLES_FILE"] = str(overrides)
    if "long-stream" in duress_list.split(","):
        HISTORY_SESSION["id"] = history(str(home / ".claude"), os.path.realpath(home / "project"))
    APP_ENV.update(env)


def start_samples(part: str, app_pid: int) -> list[tuple[str, subprocess.Popen]]:
    """`sample` (30 s, 1 ms) of the app, its Chromium helpers (the chat page may draw in Chromium: its
    renderer and GPU process) and each WebContent process, started as the keys start (sample=1)."""
    found = subprocess.run(["pgrep", "-f", "com.apple.WebKit.WebContent"], capture_output=True, text=True).stdout.split()
    targets = [("app", app_pid)] + [(f"webcontent-{pid}", int(pid)) for pid in found]
    # By `--type=`, not the helper's name: the GPU process may run from the plain Helper app (cef-helper-check.py),
    # and a name match left it out (step b68c33ea sampled four renderers and no GPU process).
    for row in subprocess.run(["ps", "-A", "-o", "pid=,ppid=,args="], capture_output=True, text=True).stdout.splitlines():
        pid, ppid, args = (row.split(None, 2) + ["", "", ""])[:3]
        kind = next((k for k, flag in (("renderer", "--type=renderer"), ("gpu", "--type=gpu-process")) if flag in args), None)
        if kind and ppid == str(app_pid):
            targets.append((f"{kind}-{pid}", int(pid)))
    started = []
    for name, pid in targets:
        path = str(Path(out) / f"sample-{part}-{name}.txt")
        started.append((path, subprocess.Popen(["/usr/bin/sample", str(pid), "30", "1", "-mayDie", "-file", path],
                                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)))
    say(f"sampling {part}: {', '.join(f'{n} {p}' for n, p in targets)}")
    return started


# Leaf frames of a waiting thread: `sample`'s top-of-stack list is mostly these, and they name no cost.
SAMPLE_WAITS = ("mach_msg2_trap", "__workq_kernreturn", "__psynch_cvwait", "kevent", "semaphore_wait_trap", "poll  (",
                "read  (", "__select", "__semwait_signal", "__psynch_mutexwait", "__ulock_wait")


def report_samples(started: list[tuple[str, subprocess.Popen]]):
    """Prints each sample's busiest leaf frames that are not a wait (its 'Sort by top of stack' list less
    SAMPLE_WAITS): the work each process did while the keys were typed."""
    for path, process in started:
        try:
            process.wait(timeout=120)
        except subprocess.TimeoutExpired:
            process.kill()
        try:
            text = Path(path).read_text(errors="replace")
        except OSError:
            safe_print(f"KEYLAT-SAMPLE {Path(path).name}: no report", flush=True)
            continue
        tail = text.split("Sort by top of stack", 1)
        rows = tail[1].split("Binary Images", 1)[0].splitlines()[1:] if len(tail) > 1 else []
        lines = [line.strip() for line in rows if line.strip() and not any(w in line for w in SAMPLE_WAITS)]
        for line in lines[:20]:
            safe_print(f"KEYLAT-SAMPLE {Path(path).name}: {line[:220]}", flush=True)


def start_chatperf(part: str):
    """`agent.chat.perf` on the shown chat's tab for CHATPERF_SECONDS, in a thread, as the keys start (chatperf=1)."""
    import threading
    tab, sock = CHAT_TAB.get("id"), SOCKET.get("path")
    if not tab or not sock:
        print(f"KEYLAT-CHATPERF {part}: no chat tab to capture ({tab=})", flush=True)
        return None
    got: dict = {}

    def capture():
        got["report"] = rpc(sock, "agent.chat.perf", {"tab": tab, "seconds": CHATPERF_SECONDS},
                            timeout=CHATPERF_SECONDS + 30)
    thread = threading.Thread(target=capture, daemon=True)
    thread.start()
    say(f"chat perf {part}: tab {tab} for {CHATPERF_SECONDS} s")
    return part, thread, got


def report_chatperf(started):
    """Prints the capture's key phases (p50/p95 of each), the stalled-key count each phase explains, and every
    stalled key with what held it; the whole report goes to chatperf-<part>.json."""
    if not started:
        return
    part, thread, got = started
    thread.join(timeout=CHATPERF_SECONDS + 40)
    report = got.get("report") or {"error": "no reply"}
    (Path(out) / f"chatperf-{part}.json").write_text(json.dumps(report, indent=2, sort_keys=True))
    if not isinstance(report, dict) or report.get("error"):
        print(f"KEYLAT-CHATPERF {part}: {json.dumps(report)[:300]}", flush=True)
        return
    phases = report.get("key_phases") or {}
    print(f"KEYLAT-CHATPERF {part} keys {phases.get('count')} stalled(>={phases.get('stalled_ms')}ms) "
          f"{phases.get('stalled_count')} explains {json.dumps(phases.get('explains'))} "
          f"keydown {json.dumps(report.get('keydown'))}", flush=True)
    for phase, got_phase in (phases.get("phases") or {}).items():
        print(f"KEYLAT-CHATPERF {part} phase {phase} p50 {got_phase.get('p50_ms')} p95 {got_phase.get('p95_ms')}", flush=True)
    for key in phases.get("stalled") or []:
        print(f"KEYLAT-CHATPERF {part} stalled {json.dumps(key, sort_keys=True)[:900]}", flush=True)
    print(f"KEYLAT-CHATPERF {part} long_tasks {json.dumps(report.get('long_tasks'))[:900]}", flush=True)


def run_keys(part: str, specs: list[str], duress: str, want_streams: int) -> int:
    before = route_state()
    sampled = []
    composer_typed = duress != "idle" and any(spec.startswith("cmux-composer") for spec in specs)
    if SAMPLE and composer_typed:
        sampled = start_samples(part, int(next(s for s in specs if s.startswith("cmux-composer")).split("|")[1]))
    chatperf = start_chatperf(part) if CHATPERF and composer_typed else None
    done = subprocess.run([keylat, str(Path(out) / f"keylat-{part}.json"), str(Path(out) / "shots"), rounds, per_round,
                           gap_ms, *specs], timeout=1500)
    report_samples(sampled)
    report_chatperf(chatperf)
    after = route_state()
    live = "n/a" if duress == "idle" else f"{after.get('streams_live')} of {want_streams}"
    print(f"KEYLAT-DURESS {duress} {part} streams {live} chunks {before.get('chunks')} -> {after.get('chunks')}", flush=True)
    return done.returncode


def report_tunables(socket_path, app_pid: int):
    """What shows that the override file reached this launch: Chromium's own launch switches as the app reports them
    (`debug.cef`) and as its child processes carry them. A key read per use adds no switch: its row says so, and its
    arm stands on the measured difference alone."""
    try:
        switches = (rpc(socket_path, "debug.cef") or {}).get("launch_switches")
    except Exception as error:  # noqa: BLE001 - a build without the call still measures
        switches = f"debug.cef: {error}"
    rows = subprocess.run(["ps", "-A", "-o", "ppid=,args="], capture_output=True, text=True).stdout.splitlines()
    carried = sorted({word for row in rows if row.split(None, 1)[:1] == [str(app_pid)] for word in row.split()
                      if word in ("--disable-gpu-vsync", "--disable-frame-rate-limit")})
    print(f"KEYLAT tunables {','.join(TUNABLES)} on; launch switches {json.dumps(switches)[:300]}; "
          f"child processes carry {carried}", flush=True)


def journey(process, socket_path, env, app, run_out, report):
    import plistlib
    with open(Path(app) / "Contents" / "Info.plist", "rb") as handle:
        info = plistlib.load(handle)
    print(f"KEYLAT version cmux {info.get('CFBundleShortVersionString')} ({info.get('CFBundleVersion')}) "
          f"{info.get('CFBundleIdentifier')}", flush=True)
    cmux = Cmux(process, socket_path, APP_ENV or env, app)
    SOCKET["path"] = socket_path
    if TUNABLES:
        report_tunables(socket_path, cmux.pid)
    say(f"acpmux {cmux.acpmux}; harnesses {cmux.acp('--json', 'harness', 'ls', timeout=60)[1][:400] if cmux.acpmux else ''}")
    if cmux.acpmux:
        # The daemon the app started does not carry the route (a new chat ended "The agent is not signed in" on
        # cmux12, step d881b809): restart it from this CLI, whose environment does, as local_chat_first_reply.py does.
        cmux.with_route()
    codes = {}
    for duress in duress_list.split(","):
        suffix = SUFFIX[duress]
        composer, in_terminal_app, in_pane = "cmux-composer" + suffix, "claude-code-terminal-app" + suffix, "claude-code-cmux-terminal" + suffix
        streams = 0 if duress == "idle" else 1

        # Part 1: Claude Code in Terminal.app and the cmux composer, in turn, under the same duress.
        specs, want = [], 0
        session, why = cmux.chat(duress) if cmux.acpmux else (None, "the app bundle has no acpmux")
        if not session and "signed in" in why:
            # Say what refused it, then once more on a daemon started from this CLI: which try works names the cause.
            say(f"{composer} first try refused: {why}")
            cmux.why_refused()
            cmux.fresh_daemon("the chat was refused as not signed in")
            session, why = cmux.chat(duress)
            say(f"{composer} second try: {'session ' + session if session else why}")
            if not session:
                cmux.why_refused()
        if session and cmux.show(session):
            time.sleep(8)  # harness: the chat page loads and its composer takes the caret
            if streams:
                failed = cmux.send(session)
                if failed:
                    blocked(composer, failed)
                    session = None
            if session:
                # No echo with the caret elsewhere: Tab moves it into the page's one input.
                specs.append(f"{composer}|{cmux.pid}||{composer}|tab")
                want += streams
        else:
            blocked(composer, why or "the chat's workspace did not open")
        tui = Tui("terminal-app" + suffix, duress)
        terminal_pid, terminal_process, how = start_terminal(tui) if tui.ready else (None, None, "the history could not be written")
        if terminal_pid:
            say(f"{in_terminal_app}: Terminal pid {terminal_pid} ({how})")
            specs.append(f"{in_terminal_app}|{terminal_pid}|")
            want += streams
        else:
            blocked(in_terminal_app, f"Terminal.app did not start: {how}")
        try:
            if streams:
                live = wait_streams(want, 180)
                say(f"{duress}: {live} of {want} replies streaming")
            else:
                time.sleep(10)  # harness: Claude Code draws its prompt
            if specs:
                codes[duress] = run_keys(duress, specs, duress, want)
        finally:
            route_stop()
            tui.end()
            if terminal_pid:
                stop_pid(terminal_pid)

        # Part 2: Claude Code in a cmux terminal pane (the same app process as the composer, so on its own).
        pane = Tui("cmux-terminal" + suffix, duress)
        tab = created(action(socket_path, "newTab", focus=True), "tab_")
        if not tab or not pane.ready:
            blocked(in_pane, "newTab returned no tab id" if pane.ready else "the history could not be written")
            continue
        time.sleep(3)  # harness: the shell draws its prompt
        sent = action(socket_path, "terminal.sendText", target=f"tab:{tab}", text=shlex.quote(str(pane.command)) + "\r")
        say(f"{in_pane}: Claude Code in {tab}: {json.dumps(sent)[:200]}")
        try:
            if streams:
                say(f"{duress}: {wait_streams(1, 180)} of 1 replies streaming in the pane")
            else:
                time.sleep(10)  # harness: Claude Code draws its prompt
            codes[duress + "-pane"] = run_keys(duress + "-pane", [f"{in_pane}|{cmux.pid}|"], duress, streams)
        finally:
            route_stop()
            pane.end()
    report["keylat_exit"] = codes
    if cmux.acpmux:
        cmux.acp("daemon", "stop", "--end-agents", timeout=120)
    return []


smoke.PREPARE_HOME = prepare
smoke.AFTER_RENDER = journey
sys.exit(smoke.main(["--dmg", dmg, "--out", str(Path(out) / "cmux-smoke"), "--seconds", "5", "--startup-timeout", "120"]))
