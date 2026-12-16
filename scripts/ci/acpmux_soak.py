#!/usr/bin/env python3
"""Soak an app's bundled acpmux daemon: chats with history, a restart over them, every chat at once.

NIGHTLY 4614691423701 (cmux#65717) shipped an acpmux whose first read of a chat's inbox after a
start never returned (restore_inbox re-entered Session::inbox under its own inbox_load lock;
introduced by 95b1f3c94b7f, fixed by 59d6cff373b2, but the build bundled an older published
cmux-tui tree without the fix). After the update every chat with an agent message in its log
wedged the daemon: a list, a send, a wait never answered. The launch smoke and the update e2e
passed it: one chat, one turn, no other agent's message, nothing at once.

This runs the daemon the way an update leaves it, headless, with no account and no network:

  1. an isolated home (ACPMUX_HOME, HOME, XDG_CONFIG_HOME under one temp root; no ACPMUX_* or
     CMUX_* variable of the caller), a harness that is a small ACP agent this script writes
     (it echoes each prompt), CHATS chats each answered once, and an agent message (`send
     --from`) in each chat's inbox;
  2. ROUNDS times: stop the daemon and start it again over those chats, then every chat at once:
     a send, its history, its last reply, the pending list and the session list;
  3. LOAD seconds of mixed traffic (sends, steers, lists, waits, cancels) from several threads.

Every CLI call has a deadline (CALL_SECONDS). A call that misses it is a hang. The daemon's own
runtime stall recorder (acpmux daemon/runtime_stall.rs) writes `stalls/` under its home when its
runtime runs no task for 5 s; any file there is a stall.

  acpmux_soak.py (--app APP | --dmg DMG | --acpmux BIN) [--out DIR] [--chats N] [--rounds N]
                 [--load SECONDS] [--call-seconds S]

Exit 0 pass; 1 a hang or a stall (report.json in --out names each call and the stall files, which
are copied there); 3 could not run (no binary, the daemon never started). A publish gate treats 1
as a failure (scripts/ci/nightly-steps/launch-smoke-gate.sh).

A hang keeps its evidence. NIGHTLY 4687915490001's soak (run 46879154900) reported 8 `send --no-wait`
calls past their deadline after the third restart and nothing else: the runner's temp folder, with
daemon.log in it, went at the job's end, and the same acpmux passed the soak on the same host in the
next runs, so nothing said what held those sends. Now the first call that misses its deadline has the
daemon's threads taken while it still waits (macOS `/usr/bin/sample`, Linux /proc; `capture` in
report.json, the file in --out), each hang keeps the call's stderr and the host's load, and a failed
soak prints the threads, the daemon's own stall captures and daemon.log's tail into the step log.

A chat's first turn is bounded as a turn, not as a call. Nightly run 47089471319 (2026-12-03, a Mac at
load 10 under memory pressure) failed the soak on the 8 first `new ... hello` calls at 20 s: the daemon
answered all along (its log has every `session/new`), but its spawn gate ("agents may start") opened 10 s
after the calls came, and each call waits for its agent to start and answer. That first batch now has
TURN_SECONDS (its own `--timeout`); every other call keeps CALL_SECONDS. The daemon's startup phases
(`daemon status --json` `gauges.startup`) go into report.json after each start and into the evidence at a
hang, so a slow start names its phase instead of passing for a hang.
"""
from __future__ import annotations

import argparse
import contextlib
import json
import os
import random
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import uuid
from pathlib import Path
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
from ci_process_tree import run_bounded  # noqa: E402
from ci_process_tree import terminate as terminate_tree  # noqa: E402
sys.path.append(os.path.join(os.path.dirname(os.path.abspath(__file__)), '../cmux-next'))
try:
    from safe_log import safe_print  # noqa: E402  (a line in a cleanup path never skips the kill)
except ImportError:  # a copy of this script outside scripts/: the same helper (scripts/cmux-next/safe_log.py)
    def safe_print(*args, **kwargs):
        try:
            print(*args, **kwargs)
        except (BrokenPipeError, OSError, ValueError):
            pass

# The harness: an ACP agent over stdio (JSON-RPC, one object per line) that answers every prompt with
# its own text. Standard library only, so the soak needs nothing outside scripts/ci.
AGENT = r'''
import json, sys, threading
lock = threading.Lock()
cancelled = set()
def send(obj):
    with lock:
        sys.stdout.write(json.dumps(obj) + "\n"); sys.stdout.flush()
def prompt(rid, params):
    sid = params.get("sessionId")
    text = "".join(b.get("text", "") for b in params.get("prompt", []) if isinstance(b, dict))
    for word in ("echo: " + text).split(" "):
        if sid in cancelled:
            cancelled.discard(sid); send({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "cancelled"}}); return
        send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid,
              "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": word + " "}}}})
    send({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "end_turn"}})
n = 0
for line in sys.stdin:
    try:
        msg = json.loads(line)
    except ValueError:
        continue
    m, rid, params = msg.get("method"), msg.get("id"), msg.get("params") or {}
    if m == "initialize":
        send({"jsonrpc": "2.0", "id": rid, "result": {"protocolVersion": 1, "agentInfo": {"name": "soak", "version": "0"},
              "agentCapabilities": {"loadSession": True}, "authMethods": []}})
    elif m == "session/new":
        n += 1
        send({"jsonrpc": "2.0", "id": rid, "result": {"sessionId": "soak-%d" % n}})
    elif m in ("session/load", "session/resume"):
        send({"jsonrpc": "2.0", "id": rid, "result": {}})
    elif m == "session/prompt":
        threading.Thread(target=prompt, args=(rid, params), daemon=True).start()
    elif m == "session/cancel":
        cancelled.add(params.get("sessionId"))
    elif rid is not None and m is not None:
        send({"jsonrpc": "2.0", "id": rid, "error": {"code": -32601, "message": "no such method"}})
'''

# `sample`'s own bound. A hung call waits at most CAPTURE_WAIT for the capture before its kill, and the soak
# waits as long for a capture still running before it judges, reports or stops the daemon.
CAPTURE_SECONDS = 60
CAPTURE_WAIT = CAPTURE_SECONDS + 15
# A chat's first turn on a daemon just started: its spawn gate, the agent's start and its answer. The
# `new ... --timeout` the soak sends says the same bound.
TURN_SECONDS = 60
# The soak's own bound sits past the CLI's: a turn that never answers is the CLI's exit 3 (a hang, `turn`), and
# a CLI that cannot even give up is a hang at TURN_SECONDS + TURN_MARGIN.
TURN_MARGIN = 15
# A startup phase this long is named in the report and the evidence.
SLOW_PHASE_MS = 1000


def linux_threads(pid: int) -> str:
    """Each thread of `pid` from /proc: name, state, wait channel, syscall, and its kernel stack when readable.

    No cmdline: reading it takes the target's mmap lock, and a daemon stuck in memory management would hang
    the capture too. comm, stat, wchan, syscall and stack do not."""
    def read(path: Path) -> str:
        try:
            return path.read_text(errors="replace").strip()
        except OSError:
            return "?"
    proc = Path(f"/proc/{pid}")
    lines = [f"pid {pid}: {read(proc / 'comm')}"]
    tasks = sorted((proc / "task").iterdir(), key=lambda p: int(p.name)) if (proc / "task").is_dir() else []
    for task in tasks:
        stat = read(task / "stat")
        state = stat.rsplit(")", 1)[-1].split()[0] if ")" in stat else "?"
        lines.append(f"tid {task.name} {read(task / 'comm')} state={state} wchan={read(task / 'wchan')} "
                     f"syscall={read(task / 'syscall').split(' ')[0]}")
        stack = read(task / "stack")
        if stack != "?":
            lines += ["    " + line for line in stack.splitlines()]
    return "\n".join(lines) + "\n"


def sample_summary(text: str, limit: int) -> list[str]:
    """A macOS `sample` file without its header and binary image list: the "Sort by top of stack" section
    (where every thread sits), then the call graph (which frames got it there), `limit` lines at most."""
    lines = [line.rstrip() for line in text.splitlines()]
    def section(start: str, ends: tuple[str, ...]) -> list[str]:
        at = next((i for i, line in enumerate(lines) if line.startswith(start)), None)
        if at is None:
            return []
        part: list[str] = []
        for line in lines[at:]:
            if part and line.startswith(ends):
                break
            if line.strip():
                part.append(line)
        return part
    top = section("Sort by top of stack", ("Binary Images",))
    graph = section("Call graph:", ("Total number in stack", "Sort by top of stack", "Binary Images"))
    return (top + graph)[:limit] if top or graph else lines[:limit]


class Soak:
    def __init__(self, acpmux: str, root: Path, call_seconds: float, out: Path) -> None:
        self.bin = acpmux
        self.root = root
        self.home = root / "acpmux"
        self.out = out
        self.call_seconds = call_seconds
        self.hangs: list[dict] = []
        self.calls = 0
        self.failures: dict[str, list[str]] = {}
        self.lock = threading.Lock()
        # The daemon's stacks at the first hang, taken while that call still waited on it; set once it ends.
        self.capture: dict | None = None
        self.capture_done = threading.Event()
        for d in (self.home, root / "home", root / "xdg", root / "proj"):
            d.mkdir(parents=True, exist_ok=True)
        agent = root / "soak_agent.py"
        agent.write_text(AGENT)
        (self.home / "config.json").write_text(json.dumps({
            "harnesses": {"soak": {"argv": [sys.executable, "-I", str(agent)]}},
            "store": {"mode": "local"},
        }))
        # Only this synthetic harness uses the runner's Python as its agent. Its default
        # updater ran brew upgrade python@3.13 past the Sparkle fence (run 49140538771).
        choice = self.home / "harness-auto-update.json"
        choice.write_text(json.dumps({"off": ["soak"]}))
        choice.chmod(0o600)
        env = {k: v for k, v in os.environ.items() if not k.startswith(("ACPMUX_", "CMUX_"))}
        env.update(ACPMUX_HOME=str(self.home), ACPMUX_SOCKET=str(self.home / "acpmux.sock"),
                   HOME=str(root / "home"), XDG_CONFIG_HOME=str(root / "xdg"))
        self.env = env

    def cli(self, *args: str, seconds: float | None = None, capture: bool = True,
            turn: bool = False) -> subprocess.CompletedProcess | None:
        """One CLI call with a deadline; a call that misses it is a hang (None). `capture=False` takes no stacks:
        the closing stop comes after the verdict, and its capture would go in no report. `turn=True`: the call
        waits for a turn under its own `--timeout`, and its exit 3 (that turn never answered) is a hang too."""
        started = time.monotonic()
        call = " ".join(args)[:200]
        # errors="replace": a client killed mid-character must not lose its hang's stderr, or the report.
        proc = subprocess.Popen([self.bin, *args], env=self.env, cwd=self.root / "proj", stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, text=True, errors="replace", stdin=subprocess.DEVNULL, start_new_session=True)
        try:
            stdout, stderr = proc.communicate(timeout=seconds or self.call_seconds)
        except subprocess.TimeoutExpired:
            waited = round(time.monotonic() - started, 1)
            # The hang counts now, before the capture: the load phase judges from `hangs` once its threads'
            # joins time out, and a hang recorded only after a slow `sample` came out a pass.
            hang = {"call": call, "seconds": waited, "at": time.strftime("%H:%M:%S")}
            with self.lock:
                self.hangs.append(hang)
            # Before the kill: what holds the call may let go once its client is gone, and a stall
            # with no evidence names no cause (NIGHTLY 4687915490001: 8 sends hung, nothing kept).
            try:
                if capture:
                    self.capture_hang(call)
            except Exception as e:  # noqa: BLE001 - evidence only: the hang is recorded and the client still goes
                with self.lock:
                    if self.capture is not None:
                        self.capture.setdefault("error", f"capture failed: {e!r}")
            terminate_tree(proc)
            try:
                _, said = proc.communicate(timeout=5)
            except subprocess.TimeoutExpired:
                # A child of the call holds its pipes: what it said is not read.
                for pipe in (proc.stdout, proc.stderr):
                    if pipe:
                        pipe.close()
                proc.wait()
                said = ""
            load = [round(x, 1) for x in os.getloadavg()] if hasattr(os, "getloadavg") else None
            with self.lock:
                hang.update(stderr=(said or "").strip()[-300:], load=load)
            return None
        done = subprocess.CompletedProcess(proc.args, proc.returncode, stdout, stderr)
        with self.lock:
            self.calls += 1
            if turn and done.returncode == 3:
                # The CLI gave up on the turn itself: a daemon that takes chats and never starts their agents.
                self.hangs.append({"call": call, "seconds": round(time.monotonic() - started, 1),
                                   "at": time.strftime("%H:%M:%S"), "turn_timeout": True,
                                   "stderr": (done.stderr or "").strip()[-300:]})
            elif done.returncode not in (0, 2, 3):
                self.failures.setdefault(args[0], []).append((done.stderr or done.stdout).strip()[-300:])
        return done

    def capture_hang(self, call: str) -> None:
        """The daemon's threads while `call` still waits on it, once per soak, into --out.

        macOS: `/usr/bin/sample` (as the daemon's own stall recorder takes them); Linux: /proc. Evidence
        only: a capture that fails says why in the report and never changes the verdict. A call that hangs
        while the capture runs waits for it (CAPTURE_WAIT at most) before its kill: the sends that hang
        together (8 in run 46879154900) stay held while the stacks are taken."""
        with self.lock:
            first = self.capture is None
            if first:
                self.capture = capture = {"call": call, "at": time.strftime("%H:%M:%S")}
        if not first:
            self.capture_done.wait(CAPTURE_WAIT)
            return
        try:
            self._capture(capture)
        finally:
            # Where startup stood, whatever the stacks did: a phase still running (ms null) or a slow one is
            # what the hung calls waited on.
            capture["startup"] = self.startup(seconds=5)
            self.capture_done.set()

    def _capture(self, capture: dict) -> None:
        try:
            pid = int((self.home / "daemon.pid").read_text().strip())
        except (OSError, ValueError) as e:
            capture["error"] = f"no daemon pid: {e}"
            return
        capture["pid"] = pid
        path = self.out / "hang-daemon-stacks.txt"
        try:
            self.out.mkdir(parents=True, exist_ok=True)
            # A file an earlier soak left in --out is not this capture.
            path.unlink(missing_ok=True)
            if sys.platform == "darwin":
                done = run_bounded(["/usr/bin/sample", str(pid), "2", "-mayDie", "-file", str(path)],
                                      capture_output=True, text=True, timeout=CAPTURE_SECONDS,
                                      stdin=subprocess.DEVNULL)
                if not path.is_file():
                    capture["error"] = f"sample exit {done.returncode}: {(done.stderr or done.stdout).strip()[-300:]}"
                    return
                if done.returncode != 0:
                    # A file `sample` wrote before it failed may be cut short: kept, and said.
                    capture["sample_exit"] = done.returncode
            elif Path(f"/proc/{pid}").is_dir():
                path.write_text(linux_threads(pid))
            else:
                capture["error"] = f"no stack reader here for pid {pid}"
                return
        except (OSError, subprocess.SubprocessError) as e:
            capture["error"] = f"capture failed: {e}"
            return
        capture["file"] = path.name
        # What the home held then: a journal or snapshot that grew without bound points at the store.
        home: dict[str, int] = {}
        try:
            entries = sorted(self.home.iterdir())[:60]
        except OSError:
            entries = []
        for p in entries:
            try:
                if p.is_file():
                    home[p.name] = p.stat().st_size
            except OSError:
                continue  # a temporary file the daemon removed meanwhile
        capture["home"] = home

    def evidence(self, stalls: list[Path]) -> None:
        """A failed soak's evidence, printed into the step log: the runner's temp folder goes at the job's
        end, so the log is the only copy anyone reads later. Workflow commands are off while it prints: a
        daemon.log line that starts with `::` is text here, not a command to the runner."""
        def say(line: str) -> None:
            print(line, file=sys.stderr)
        token = uuid.uuid4().hex
        say(f"::stop-commands::{token}")
        try:
            self._evidence(say, stalls)
        finally:
            say(f"::{token}::")
            sys.stderr.flush()

    def _evidence(self, say, stalls: list[Path]) -> None:
        capture = self.capture or {}
        if capture.get("file"):
            text = (self.out / capture["file"]).read_text(errors="replace")
            body = sample_summary(text, 1500) if sys.platform == "darwin" else text.splitlines()[:1500]
            say(f"acpmux-soak: the daemon's threads (pid {capture.get('pid')}) while `{capture['call']}` hung, "
                f"{capture['at']} ({capture['file']}):")
            for line in body:
                say("  " + line)
        elif capture:
            say(f"acpmux-soak: no stacks at the hang of `{capture['call']}`: {capture.get('error')}")
        startup = capture.get("startup")
        if startup:
            say(f"acpmux-soak: the daemon's startup at the hang: agents may spawn at "
                f"{startup.get('agents_may_spawn_ms')} ms; slow or running phases: "
                f"{json.dumps(startup.get('slow', startup.get('error')))}")
        for p in stalls[:2]:
            # On macOS the stall recorder's file is `sample` output too: its first lines are the header and the
            # main thread, so the stuck workers come from its top-of-stack sort and call graph.
            text = p.read_text(errors="replace")
            body = sample_summary(text, 400) if sys.platform == "darwin" else text.splitlines()[:120]
            say(f"acpmux-soak: the daemon's own stall capture {p.name}:")
            for line in body:
                say("  " + line)
        log = self.home / "daemon.log"
        if log.exists():
            plain = re.sub(r"\x1b\[[0-9;]*m", "", log.read_text(errors="replace")).splitlines()
            say(f"acpmux-soak: daemon.log, its last {min(80, len(plain))} of {len(plain)} lines:")
            for line in plain[-80:]:
                say("  " + line[:400])

    def settle(self) -> None:
        """Wait (CAPTURE_WAIT at most) for a capture still running: a hung call's thread can outlive the load
        phase's joins, and the report, the evidence and the daemon's stop must come after its `sample`."""
        if self.capture is not None:
            self.capture_done.wait(CAPTURE_WAIT)

    def startup(self, seconds: float = 10) -> dict:
        """The daemon's startup phases (`daemon status --json` `gauges.startup`): the slow ones, the spawn gate's
        time, or why they could not be read. Outside `cli`: a status that does not answer is not a hang."""
        try:
            done = run_bounded([self.bin, "daemon", "status", "--json"], env=self.env, cwd=self.root / "proj",
                                  capture_output=True, text=True, errors="replace", timeout=seconds,
                                  stdin=subprocess.DEVNULL)
            phases = json.loads(done.stdout)["gauges"]["startup"]
        except (OSError, subprocess.SubprocessError, ValueError, KeyError, TypeError) as e:
            return {"error": f"no startup phases: {e!r}"[:300]}
        if not isinstance(phases, list):
            return {"error": "no startup phases: gauges.startup is not a list"}
        slow = [{"name": p.get("name"), "atMs": p.get("atMs"), "ms": p.get("ms")} for p in phases
                if isinstance(p, dict) and not (isinstance(p.get("ms"), (int, float)) and p["ms"] < SLOW_PHASE_MS)]
        gate = next((p.get("atMs") for p in phases if isinstance(p, dict) and p.get("name") == "agents may spawn"),
                    None)
        return {"agents_may_spawn_ms": gate, "slow": slow}

    def stalls(self) -> list[Path]:
        d = self.home / "stalls"
        return sorted(d.iterdir()) if d.is_dir() else []

    def at_once(self, calls: list[tuple[str, ...]], seconds: float | None = None, turn: bool = False) -> None:
        threads = [threading.Thread(target=self.cli, args=c, kwargs={"seconds": seconds, "turn": turn})
                   for c in calls]
        for t in threads:
            t.start()
        for t in threads:
            t.join()


def leftovers(root: Path, home: Path) -> dict[int, str]:
    """This user's processes the soak left: ACPMUX_HOME=<home> in the environment (everything the daemon starts
    inherits it) or a working directory under root, other than this process. pid -> command line."""
    marker, under = f"ACPMUX_HOME={home}", os.path.realpath(root).rstrip("/") + "/"
    found: dict[int, str] = {}
    if sys.platform.startswith("linux"):
        uid = os.getuid()
        for entry in Path("/proc").iterdir():
            if not entry.name.isdigit() or int(entry.name) == os.getpid():
                continue
            try:
                if entry.stat().st_uid != uid:
                    continue
                environ = (entry / "environ").read_bytes().split(b"\0")
                cwd = os.path.realpath(entry / "cwd") + "/"
                command = (entry / "cmdline").read_bytes().replace(b"\0", b" ").decode(errors="replace").strip()
            except OSError:
                continue  # it ended while being read, or it is not readable
            if marker.encode() in environ or cwd.startswith(under):
                found[int(entry.name)] = command
        return found
    uid = str(os.getuid())
    try:
        envs = subprocess.run(["/bin/ps", "-E", "-U", uid, "-ww", "-o", "pid=,command="], capture_output=True,
                              text=True, timeout=20, errors="replace", stdin=subprocess.DEVNULL).stdout
        plain = subprocess.run(["/bin/ps", "-U", uid, "-ww", "-o", "pid=,command="], capture_output=True,
                               text=True, timeout=20, errors="replace", stdin=subprocess.DEVNULL).stdout
        cwds = subprocess.run(["/usr/sbin/lsof", "-nP", "-w", "-a", "-u", uid, "-d", "cwd", "-Fpn"],
                              capture_output=True, text=True, timeout=20, errors="replace",
                              stdin=subprocess.DEVNULL).stdout
    except (OSError, subprocess.TimeoutExpired):
        return found
    commands = {int(pid): rest for pid, _, rest in (line.strip().partition(" ") for line in plain.splitlines())
                if pid.isdigit()}
    pid = 0
    for line in cwds.splitlines():
        if line[:1] == "p" and line[1:].isdigit():
            pid = int(line[1:])
        elif line[:1] == "n" and pid and (os.path.realpath(line[1:]) + "/").startswith(under):
            found[pid] = commands.get(pid, "")
    for line in envs.splitlines():
        head, _, rest = line.strip().partition(" ")
        if head.isdigit() and f" {marker} " in f" {rest} ":
            found[int(head)] = commands.get(int(head), rest)
    found.pop(os.getpid(), None)
    return found


def reap_leftovers(root: Path, home: Path, grace: float = 5.0) -> list[dict]:
    """End what the soak left past `daemon stop --end-agents` (SIGTERM, then SIGKILL after grace), so nothing it
    started outlives its step: run 49140538771's harness updater (`brew upgrade python@3.13`, in the soak's home)
    reached "Refuse stray processes before the Sparkle key" and failed the nightly. That fence stays as it is; the
    soak only ends its own. Each one is named in a warning and in report.json (`leftovers`): it is acpmux's bug."""
    import signal
    found = leftovers(root, home)
    for pid in found:
        with contextlib.suppress(OSError):
            os.kill(pid, signal.SIGTERM)
    deadline = time.monotonic() + grace
    left = set(found)
    while left and time.monotonic() < deadline:
        time.sleep(0.2)
        left &= set(leftovers(root, home))
    for pid in left:
        with contextlib.suppress(OSError):
            os.kill(pid, signal.SIGKILL)
    if found:
        safe_print(f"::warning title=acpmux soak::{len(found)} process(es) the soak started outlived `daemon stop "
                   f"--end-agents`; ended ({len(left)} needed SIGKILL): "
                   + "; ".join(f"{pid}: {command[:200]}" for pid, command in sorted(found.items())))
    return [{"pid": pid, "command": command[:400], "killed": pid in left} for pid, command in sorted(found.items())]


def soak(acpmux: str, out: Path, chats: int, rounds: int, load: float, call_seconds: float) -> int:
    root = Path(tempfile.mkdtemp(prefix="acpmux-soak-"))
    s = Soak(acpmux, root, call_seconds, out)
    report: dict = {"acpmux": acpmux, "chats": chats, "rounds": [], "starts": [], "verdict": None}
    names = [f"soak{i}" for i in range(chats)]
    try:
        version = s.cli("--version", seconds=30)
        report["version"] = version.stdout.strip() if version else None
        started = s.cli("daemon", "start", seconds=90)
        # `daemon start` gives up after 8 s; a first exec on a loaded Mac can take longer. The daemon it
        # spawned keeps starting: its status answering is the start.
        for _ in range(6):
            if started is not None and started.returncode == 0:
                break
            started = s.cli("daemon", "status", seconds=20)
        if started is None or started.returncode != 0:
            report.update(verdict="cannot-run", reason="the daemon did not start: " +
                          ((started.stderr or started.stdout).strip()[-300:] if started else "no answer in 90 s"))
            return 3
        # Chats with history: each answered once, and another agent's message in its inbox. Each `new` is a
        # whole turn on a daemon just started (its spawn gate, the agent's start, its answer): TURN_SECONDS.
        s.at_once([("new", "-d", "-n", n, "-m", "soak", "--no-parent", "--quiet", "--timeout", str(TURN_SECONDS),
                    "hello") for n in names], seconds=max(call_seconds, TURN_SECONDS + TURN_MARGIN), turn=True)
        report["starts"].append(s.startup())
        s.at_once([("send", "--no-wait", "--from", "soak-sender", "--class", "fyi", n, "a note for later")
                   for n in names])
        for r in range(rounds):
            s.cli("daemon", "stop", seconds=90)
            if s.cli("daemon", "start", seconds=90) is None:
                break
            report["starts"].append(s.startup())
            calls: list[tuple[str, ...]] = [("pending",), ("ls", "--all")]
            for n in names:
                calls += [("send", "--no-wait", "--from", "soak-sender", n, f"round {r}"),
                          ("history", n), ("last", n), ("ls", "--all", "--json")]
            s.at_once(calls)
            report["rounds"].append({"round": r, "hangs": len(s.hangs), "stalls": len(s.stalls())})
            if s.hangs or s.stalls():
                break
        if not s.hangs and not s.stalls() and load > 0:
            stop = threading.Event()

            def traffic(kind: str) -> None:
                while not stop.is_set():
                    n = random.choice(names)
                    if kind == "send":
                        s.cli("send", "--no-wait", random.choice(["--steer", "--no-steer"]), n, "more " * 20)
                    elif kind == "read":
                        s.cli(*random.choice([("ls", "--all", "--json"), ("pending",), ("history", n), ("last", n),
                                              ("daemon", "status")]))
                    elif kind == "wait":
                        s.cli("wait", n, "--timeout", "3")
                    else:
                        s.cli("session", "cancel", n)
                        stop.wait(0.5)

            threads = [threading.Thread(target=traffic, args=(k,), daemon=True)
                       for k in ["send"] * 3 + ["read"] * 3 + ["wait"] * 2 + ["cancel"]]
            for t in threads:
                t.start()
            deadline = time.monotonic() + load
            while time.monotonic() < deadline and not s.hangs and not s.stalls():
                stop.wait(1)
            stop.set()
            for t in threads:
                t.join(call_seconds + 5)
            # A hung call's thread kills its client only after the capture: wait for the capture, then for
            # those threads, so each hang's stderr and load are in the report.
            s.settle()
            for t in threads:
                t.join(call_seconds + 5)
        stalls = s.stalls()
        report.update(calls=s.calls, hangs=s.hangs[:20], failures={k: v[:3] for k, v in s.failures.items()},
                      stall_files=[p.name for p in stalls], capture=s.capture)
        log = s.home / "daemon.log"
        if log.exists():
            plain = re.sub(r"\x1b\[[0-9;]*m", "", log.read_text(errors="replace"))
            report["stall_log"] = [l for l in plain.splitlines() if "runtime has run no task" in l][-5:]
        out.mkdir(parents=True, exist_ok=True)
        for p in stalls:
            shutil.copy(p, out / p.name)
        if log.exists():
            shutil.copy(log, out / "daemon.log")
        failed = bool(s.hangs or stalls)
        report["verdict"] = "stall" if failed else "pass"
        if failed:
            s.evidence(stalls)
        return 1 if failed else 0
    finally:
        s.settle()
        s.cli("daemon", "stop", "--end-agents", seconds=60, capture=False)
        try:
            report["leftovers"] = reap_leftovers(root, s.home)
        except Exception as e:  # noqa: BLE001 - the reap never fails the soak; the stray fence still counts what is left
            report["leftovers_error"] = repr(e)
            print(f"::warning title=acpmux soak::could not end what the soak left: {e!r}")
        out.mkdir(parents=True, exist_ok=True)
        (out / "report.json").write_text(json.dumps(report, indent=1))
        print(json.dumps({k: report.get(k) for k in ("verdict", "version", "calls", "hangs", "stall_files",
                                                     "stall_log", "capture", "reason")}, indent=1))
        shutil.rmtree(root, ignore_errors=True)


def bundled(app: Path) -> Path:
    return app / "Contents/Resources/bin/acpmux"


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    src = ap.add_mutually_exclusive_group(required=True)
    src.add_argument("--app")
    src.add_argument("--dmg")
    # An app on a volume this run did not attach (the job's one mount of the final DMG): its bin folder is copied
    # out as from --dmg, and the volume is left attached.
    src.add_argument("--mounted-app")
    src.add_argument("--acpmux")
    ap.add_argument("--out", default="acpmux-soak")
    ap.add_argument("--chats", type=int, default=8)
    ap.add_argument("--rounds", type=int, default=3)
    ap.add_argument("--load", type=float, default=30)
    ap.add_argument("--call-seconds", type=float, default=20)
    a = ap.parse_args()
    out = Path(a.out)
    if a.acpmux or a.app:
        binary = Path(a.acpmux) if a.acpmux else bundled(Path(a.app))
        if not binary.exists():
            print(f"acpmux-soak: no acpmux at {binary}", file=sys.stderr)
            return 3
        return soak(str(binary), out, a.chats, a.rounds, a.load, a.call_seconds)
    if a.mounted_app:
        copy = Path(tempfile.mkdtemp(prefix="acpmux-soak-app-"))
        try:
            bin_dir = copy / "bin"
            try:
                shutil.copytree(Path(a.mounted_app) / "Contents/Resources/bin", bin_dir, symlinks=True)
            except OSError as error:
                print(f"acpmux-soak: cannot copy the bin folder of {a.mounted_app}: {error}", file=sys.stderr)
                return 3
            return soak(str(bin_dir / "acpmux"), out, a.chats, a.rounds, a.load, a.call_seconds)
        finally:
            shutil.rmtree(copy, ignore_errors=True)
    mount = Path(tempfile.mkdtemp(prefix="acpmux-soak-dmg-"))
    copy = Path(tempfile.mkdtemp(prefix="acpmux-soak-app-"))
    try:
        attach = subprocess.run(["hdiutil", "attach", "-nobrowse", "-readonly", "-mountpoint", str(mount), a.dmg],
                                capture_output=True, text=True)
        if attach.returncode != 0:
            print(f"acpmux-soak: cannot mount {a.dmg}: {attach.stderr.strip()}", file=sys.stderr)
            return 3
        apps = list(mount.glob("*.app"))
        if not apps:
            print(f"acpmux-soak: {a.dmg} holds no app", file=sys.stderr)
            return 3
        # The bin folder alone, copied out, so the DMG detaches at once and nothing runs from it.
        bin_dir = copy / "bin"
        shutil.copytree(apps[0] / "Contents/Resources/bin", bin_dir, symlinks=True)
        subprocess.run(["hdiutil", "detach", str(mount)], capture_output=True)
        return soak(str(bin_dir / "acpmux"), out, a.chats, a.rounds, a.load, a.call_seconds)
    finally:
        subprocess.run(["hdiutil", "detach", "-force", str(mount)], capture_output=True)
        shutil.rmtree(copy, ignore_errors=True)
        shutil.rmtree(mount, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
