#!/usr/bin/env python3
"""Remote host matrix: the host side of a Remote Space, checked over SSH from a headless client.

Runs from a Linux or macOS client against ONE SSH destination (macOS, Linux or Windows host) and prints one
line per check: PASS, FAIL or SKIP, the host OS, the check, and the evidence. The client path is the one the
Mac app uses: `cmux-tui remote connect ssh://DEST` serves a local socket, and a raw daemon client speaks the
v12 JSON-line protocol over it (identify, set-client-info, create-terminal, send, attach-surface, copy,
terminal-ports, loopback-open). Nothing here is a mock: every check talks to the real daemon on the host.

    python3 scripts/cmux-next/remote-host-matrix.py --dest user@host --client-bin ./cmux-tui [--json out.json]

The destination comes from --dest or CMUX_MATRIX_DEST. SSH options (a key, a port) come from ~/.ssh/config,
SSH_AUTH_SOCK or repeated --ssh-arg. Everything the run makes on the host lives in one scratch folder
(--host-scratch) and one daemon session (--session), and is removed at the end unless --keep.
--remote-binary and --remote-state-dir keep the installed binary and the daemon state inside that scratch
folder too (use them on a machine that is not disposable). --doctor also runs `acp host enroll` and
`acp host doctor`, which install a service on the host: only for disposable hosts.

Measurements (printed as evidence, also in --json): first connect time; link drop -> usable terminal; client
restart -> usable terminal; a --cut-seconds network cut (iptables on a Linux client with passwordless sudo,
else an ssh wrapper that refuses to dial for the cut) -> usable terminal, and whether the shell and a dev
server survive it; the localhost forward's 50 MB download throughput and the daemon's CPU during it; the
median of 10 1 KiB request round trips over new forwarded streams.

The chat lane (--no-chat skips it) starts a chat on the host's acpmux as the app does (new-conversation-tab
on the host's registry, agent-session-trust, -start, -attach, -prompt) with the repo's fake ACP agent (no
credentials, no model), runs a turn whose edit tool calls append to a host file, kills the carrier and then
the client mid-turn, and checks the turn's log and the file. It writes a "fake" harness into the host's
~/.acpmux/config.json (the link passes the daemon no environment) and restores that folder after.

A Windows host has no `remote-link` today (the SSH link's host side is Unix-only), so on Windows the
script records the connect failure and then checks the host side natively over plain SSH with
--windows-binary (a local cmux-tui .exe it uploads): daemon start and survival of the SSH session's end,
a terminal in a given folder, scrollback across a daemon restart, terminal-ports, and the agent daemon.
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import json
import os
import re
import secrets
import shlex
import shutil
import signal
import socket
import statistics
import subprocess
import sys
import tempfile
import threading
import time
import uuid
from pathlib import Path

HERE = Path(__file__).resolve().parent
DEVSERVER = HERE / "remote-host-matrix-devserver.py"
DOWNLOAD_BYTES = 50 * 1024 * 1024
UPLOAD_BYTES = 8 * 1024 * 1024
LINES = 2000
mono = time.monotonic


class Results:
    def __init__(self, host_os: str):
        self.host_os = host_os
        self.rows: list[dict] = []
        self.metrics: dict[str, object] = {}

    def add(self, status: str, check: str, evidence: str, **metrics):
        self.rows.append({"status": status, "os": self.host_os, "check": check, "evidence": evidence, **metrics})
        self.metrics.update(metrics)
        print(f"{status:4} {self.host_os:8} {check:26} {evidence}", flush=True)


# ---------------------------------------------------------------- SSH to the host (plain, for setup and probes)

class Host:
    def __init__(self, args):
        self.dest = args.dest
        self.ssh = args.ssh_binary
        self.ssh_args = list(args.ssh_arg)
        self.os = "unknown"
        self.arch = ""

    def base(self, prog=None):
        return [prog or self.ssh, "-o", "BatchMode=yes", "-o", "ConnectTimeout=15", *self.ssh_args]

    def raw(self, command: str, stdin: bytes | None = None, timeout=120) -> subprocess.CompletedProcess:
        return subprocess.run(self.base() + [self.dest, command], input=stdin, capture_output=True, timeout=timeout)

    def sh(self, script: str, timeout=120) -> tuple[int, str]:
        """A POSIX script through `sh -s` (any login shell can start sh)."""
        done = self.raw("sh -s", script.encode(), timeout)
        return done.returncode, (done.stdout + done.stderr).decode(errors="replace")

    def ps(self, script: str, timeout=120) -> tuple[int, str]:
        """A PowerShell script, encoded (cmd.exe or PowerShell may be the login shell)."""
        enc = base64.b64encode(("$ProgressPreference='SilentlyContinue'\n" + script).encode("utf-16-le")).decode()
        done = self.raw(f"powershell -NoProfile -NonInteractive -EncodedCommand {enc}", None, timeout)
        return done.returncode, (done.stdout + done.stderr).decode(errors="replace")

    def put(self, local: Path, remote: str, timeout=600):
        done = subprocess.run(self.base(prog="scp")[:1] + ["-B", "-q", *self.ssh_args, str(local), f"{self.dest}:{remote}"],
                              capture_output=True, timeout=timeout)
        if done.returncode:
            raise RuntimeError(f"scp {local} -> {remote}: {done.stderr.decode(errors='replace').strip()}")

    def detect(self):
        done = self.raw("uname -sm", timeout=60)
        out = done.stdout.decode(errors="replace").strip().splitlines()[0] if done.stdout.strip() else \
            done.stderr.decode(errors="replace").strip()
        if done.returncode == 0 and out.split()[:1] in (["Linux"], ["Darwin"]):
            self.os, self.arch = ("linux" if out.startswith("Linux") else "macos"), out.split()[-1]
        elif "not recognized" in out or "CommandNotFoundException" in out:
            self.os = "windows"
            self.arch = self.ps("$env:PROCESSOR_ARCHITECTURE")[1].strip()
        else:
            raise RuntimeError(f"cannot tell the host OS: ssh exit {done.returncode}: {out[:300]}")
        return out


# ---------------------------------------------------------------- the raw daemon client over the link's local socket

class Conn:
    def __init__(self, path: str, timeout=20):
        self.s = socket.socket(socket.AF_UNIX)
        self.s.settimeout(timeout)
        self.s.connect(path)
        self.buf = b""
        self.n = 0
        self.stash: dict[int, dict] = {}
        self.events: list[dict] = []

    def send(self, obj: dict, reply=True) -> int | None:
        if reply:
            self.n += 1
            obj = dict(obj, id=self.n)
        self.s.sendall((json.dumps(obj) + "\n").encode())
        return self.n if reply else None

    def line(self, timeout: float) -> dict:
        self.s.settimeout(max(0.01, timeout))
        while b"\n" not in self.buf:
            chunk = self.s.recv(1 << 20)
            if not chunk:
                raise EOFError("the local socket closed")
            self.buf += chunk
        raw, self.buf = self.buf.split(b"\n", 1)
        return json.loads(raw)

    def reply(self, rid: int, timeout=30) -> dict:
        deadline = mono() + timeout
        while rid not in self.stash:
            m = self.line(deadline - mono())
            if "id" in m and ("ok" in m or "error" in m):
                self.stash[m["id"]] = m
            else:
                self.events.append(m)
        return self.stash.pop(rid)

    def req(self, obj: dict, timeout=30) -> dict:
        m = self.reply(self.send(obj), timeout)
        if not m.get("ok"):
            raise RuntimeError(f"{obj.get('cmd')}: {m.get('error') or m}")
        return m.get("data") or {}

    def event(self, timeout: float) -> dict:
        if self.events:
            return self.events.pop(0)
        while True:
            m = self.line(timeout)
            if "event" in m:
                return m
            if "id" in m:
                self.stash[m["id"]] = m

    def close(self):
        try:
            self.s.close()
        except OSError:
            pass


def handshake(path: str, loopback=False) -> Conn:
    c = Conn(path)
    c.req({"cmd": "identify"})
    info = {"cmd": "set-client-info", "name": "remote-host-matrix", "kind": "bench"}
    if loopback:
        info["capabilities"] = ["loopback-forward-v1"]
    c.req(info)
    return c


def find_surface(c: Conn, terminal_id: str) -> int | None:
    def walk(node):
        if isinstance(node, dict):
            if node.get("terminal_id") == terminal_id and node.get("surface") is not None:
                return node["surface"]
            for v in node.values():
                hit = walk(v)
                if hit is not None:
                    return hit
        elif isinstance(node, list):
            for v in node:
                hit = walk(v)
                if hit is not None:
                    return hit
        return None
    return walk(c.req({"cmd": "list-workspaces"}))


def named_tab(tree: dict, workspace: str, name: str) -> dict | None:
    """The first tab called `name` in the workspace called `workspace` of a `list-workspaces` tree."""
    for w in tree.get("workspaces", []):
        if w.get("name") != workspace:
            continue
        for sc in w.get("screens", []):
            for p in sc.get("panes", []):
                for t in p.get("tabs", []):
                    if t.get("name") == name:
                        return t
    return None


class Terminal:
    """One terminal on the host, driven through `send`; output is read from an attach-surface byte stream."""

    def __init__(self, sock: str, terminal_id: str, surface: int):
        self.sock, self.terminal_id, self.surface = sock, terminal_id, surface

    @classmethod
    def create(cls, sock: str, key: str, cwd: str, name: str):
        c = handshake(sock)
        try:
            d = c.req({"cmd": "create-terminal", "key": key, "create_workspace": True, "origin": "remote-host-matrix",
                       "mutation_id": f"{name}-{key}", "cwd": cwd, "name": name, "cols": 120, "rows": 40,
                       "workspace_name": "remote-host-matrix"})
        finally:
            c.close()
        t = cls(sock, d["terminal_id"], d["surface"])
        t.wait_quiet()
        return t

    def wait_quiet(self, quiet=0.4, limit=10.0):
        """The shell is ready once it printed and then stayed quiet (input sent earlier can be flushed)."""
        a = handshake(self.sock)
        try:
            a.send({"cmd": "attach-surface", "surface": self.surface, "mode": "bytes", "cols": 120, "rows": 40})
            deadline, seen = mono() + limit, False
            while mono() < deadline:
                try:
                    m = a.event(quiet if seen else deadline - mono())
                except (socket.timeout, TimeoutError):
                    if seen:
                        return
                    continue
                seen = seen or m.get("event") in ("output", "vt-state")
        finally:
            a.close()

    def refresh(self) -> bool:
        """A restarted daemon numbers its surfaces again: find this terminal's surface by its stable id."""
        c = handshake(self.sock)
        try:
            surface = find_surface(c, self.terminal_id)
        finally:
            c.close()
        if surface is not None:
            self.surface = surface
        return surface is not None

    def run(self, text: str, marker: str | re.Pattern, timeout=20.0) -> str:
        try:
            return self._run(text, marker, timeout)
        except RuntimeError as e:
            if "unknown surface" in str(e) and self.refresh():
                return self._run(text, marker, timeout)
            raise

    def _run(self, text: str, marker: str | re.Pattern, timeout=20.0) -> str:
        """Type `text` + Return and wait for `marker` in the output; returns the output seen."""
        pattern = marker if isinstance(marker, re.Pattern) else re.compile(re.escape(marker))
        a = handshake(self.sock)
        c = handshake(self.sock)
        # Wall-clock moments of this run, for `recovery_steps`: the attach, the send, and the first
        # output byte that is the terminal's echo of the typed text (not the attach's screen).
        self.attached_at, self.sent_at, self.first_output_at = time.time(), None, None
        try:
            a.req({"cmd": "attach-surface", "surface": self.surface, "mode": "bytes", "cols": 120, "rows": 40})
            self.sent_at = time.time()
            c.req({"cmd": "send", "surface": self.surface, "text": text + "\r"})
            out, deadline = b"", mono() + timeout
            echo_from = len(out)
            while mono() < deadline:
                try:
                    m = a.event(deadline - mono())
                except (socket.timeout, TimeoutError):
                    break
                if m.get("event") == "output" and m.get("surface") == self.surface:
                    out += base64.b64decode(m.get("data") or "")
                    if self.first_output_at is None and text[:4].encode() in out[echo_from:]:
                        self.first_output_at = time.time()
                    text_out = out.decode(errors="replace")
                    if pattern.search(text_out.replace(text, "")):
                        return text_out
            raise TimeoutError(f"no {pattern.pattern!r} within {timeout}s; tail {out[-200:]!r}")
        finally:
            a.close()
            c.close()

    def scrollback(self) -> str:
        self.refresh()
        c = handshake(self.sock)
        try:
            return c.req({"cmd": "copy", "surface": self.surface, "mode": "scrollback"}).get("text", "")
        finally:
            c.close()


# ---------------------------------------------------------------- the link: `cmux-tui remote connect ssh://`

class Link:
    def __init__(self, args, host: Host, workdir: Path):
        self.args, self.host, self.workdir = args, host, workdir
        self.sock = str(workdir / "link.sock")
        self.state = workdir / "state"
        self.state.mkdir(mode=0o700, exist_ok=True)
        self.proc: subprocess.Popen | None = None
        self.ssh_binary = args.ssh_binary
        self.cut_flag = workdir / "cut"
        self.leaked: list[int] = []

    def start(self, install=True):
        cmd = [self.args.client_bin, "remote", "connect", f"ssh://{self.host.dest}", "--session", self.args.session,
               "--headless", "--json", "--lanes", "single", "--state-dir", str(self.state), "--local-socket", self.sock,
               "--ssh-binary", self.ssh_binary]
        for a in self.host.ssh_args:
            cmd += ["--ssh-arg", a]
        if self.args.remote_binary:
            cmd += ["--remote-binary", self.args.remote_binary]
        if self.args.remote_state_dir:
            cmd += ["--remote-state-dir", self.args.remote_state_dir]
        if not install:
            cmd.append("--no-install")
        log = open(self.workdir / "connect.log", "ab")
        # Every line gets the wall clock it arrived at, so a slow recovery can be read step by step.
        self.proc = subprocess.Popen(cmd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                     start_new_session=True)

        def pump(stream, sink):
            for raw in iter(stream.readline, b""):
                sink.write(f"{time.time():.3f} ".encode() + raw)
                sink.flush()
            sink.close()

        threading.Thread(target=pump, args=(self.proc.stdout, log), daemon=True).start()

    def admin(self, request: dict, timeout: float) -> dict:
        path = self.sock + ".admin"
        deadline = mono() + timeout
        while not os.path.exists(path):  # bounded: the connect process makes it at startup
            if self.proc and self.proc.poll() is not None:
                raise RuntimeError(f"remote connect exited {self.proc.returncode}: {self.log_tail()}")
            if mono() > deadline:
                raise TimeoutError("no admin socket")
            time.sleep(0.05)
        while True:  # a killed client leaves its socket file until the new one binds it again
            s = socket.socket(socket.AF_UNIX)
            s.settimeout(timeout + 10)
            try:
                s.connect(path)
                break
            except (ConnectionRefusedError, FileNotFoundError):
                s.close()
                if self.proc and self.proc.poll() is not None:
                    raise RuntimeError(f"remote connect exited {self.proc.returncode}: {self.log_tail()}")
                if mono() > deadline:
                    raise
                time.sleep(0.05)
        s.sendall(json.dumps(request).encode() + b"\n")
        line = s.makefile().readline()
        s.close()
        return json.loads(line or "{}")

    def await_ready(self, timeout=180.0) -> dict:
        r = self.admin({"method": "await-ready", "within_ms": int(timeout * 1000)}, timeout)
        return (r.get("result") or {}) if r.get("ok") else {"state": "error", "reason": r}

    def ssh_children(self) -> list[int]:
        if not self.proc:
            return []
        out = subprocess.run(["pgrep", "-P", str(self.proc.pid)], capture_output=True, text=True).stdout
        return [int(p) for p in out.split()]

    def drop(self):
        """End the transport (the ssh child) the way a dead network ends it; the connect process stays."""
        kids = self.ssh_children()
        for pid in kids:
            os.kill(pid, signal.SIGKILL)
        print(f"     t={time.time():.3f} drop: SIGKILL ssh {kids}", flush=True)
        return kids

    def stop(self, sig=signal.SIGTERM):
        if self.proc and self.proc.poll() is None:
            kids = self.ssh_children()
            self.proc.send_signal(sig)
            try:
                self.proc.wait(10)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait(10)
            # An ssh the dead client started and nobody ends: recorded, ended in cleanup. The client's
            # ssh ends after it (its tether's watchdog reads end of file, then kills the group), so
            # each recorded PID gets LEAK_GRACE to exit, waited on as an exit event.
            self.leaked.extend(still_running(kids, LEAK_GRACE))

    def end_leaked(self) -> list[int]:
        """End the ssh processes a killed client left running (PIDs recorded at the kill, no pattern match)."""
        ended = []
        for pid in self.leaked:
            try:
                os.kill(pid, signal.SIGTERM)
                ended.append(pid)
            except OSError:
                pass
        self.leaked = []
        return ended

    def log_text(self) -> str:
        try:
            return (self.workdir / "connect.log").read_text(errors="replace")
        except OSError:
            return ""

    def log_tail(self) -> str:
        try:
            return (self.workdir / "connect.log").read_text(errors="replace")[-600:].replace("\n", " | ")
        except OSError:
            return ""


LEAK_GRACE = 2.0


def still_running(pids: list[int], limit: float) -> list[int]:
    """The PIDs that have not exited within `limit` seconds, each waited on as an exit event (Linux: a pidfd;
    macOS: kqueue NOTE_EXIT), not polled. A PID that is already gone counts as exited."""
    import select
    deadline = mono() + limit
    left = []
    for pid in pids:
        remaining = max(0.0, deadline - mono())
        try:
            if hasattr(os, "pidfd_open"):
                fd = os.pidfd_open(pid)
                try:
                    poller = select.poll()
                    poller.register(fd, select.POLLIN)
                    if not poller.poll(int(remaining * 1000)):
                        left.append(pid)
                finally:
                    os.close(fd)
            else:
                kq = select.kqueue()
                try:
                    ev = select.kevent(pid, filter=select.KQ_FILTER_PROC, flags=select.KQ_EV_ADD | select.KQ_EV_ONESHOT,
                                       fflags=select.KQ_NOTE_EXIT)
                    if not kq.control([ev], 1, remaining):
                        left.append(pid)
                finally:
                    kq.close()
        except (ProcessLookupError, FileNotFoundError):
            continue
        except OSError as e:  # ESRCH from kevent: gone
            if e.errno != 3:
                raise
    return left


# The kinds of ssh run (`ssh-runs.log`) that log in to the host: a new control master, a run on its own
# connection, a run whose control socket is gone (ssh then connects itself), a run with no sharing.
LOGIN_KINDS = {"master", "own", "fallback", "plain"}


# Watches one ssh run that logs in, from a detached process with no stdio of the run's: `start PID T`, then
# `end PID T` once its login ended (a master's control socket listens, or the run ended). T is wall-clock
# seconds, comparable across processes. The intervals give the most logins in flight at once. The watcher
# leaves ssh's process group first: the client ends a master's whole group once its login failed, and a
# watcher in that group died before it wrote `end` (a failed login then counted as in flight to the end).
LOGIN_WATCHER = r"""
import os, subprocess, sys, time
try:
    os.setsid()
except OSError:
    pass
pid, runs, socket_path = int(sys.argv[1]), sys.argv[2], sys.argv[3]
def note(word):
    with open(runs, "a") as log:
        log.write(f"{word} {pid} {time.time():.3f}\n")
def running():
    try:
        os.kill(pid, 0)
    except OSError:
        return False
    try:
        with open(f"/proc/{pid}/stat") as stat:
            return stat.read().rsplit(")", 1)[1].split()[0] != "Z"
    except OSError:
        state = subprocess.run(["ps", "-o", "stat=", "-p", str(pid)], capture_output=True, text=True).stdout
        return bool(state.strip()) and not state.strip().startswith("Z")
note("start")
while running() and not (socket_path and os.path.exists(socket_path)):
    time.sleep(0.02)
note("end")
"""


def wrapper_ssh(workdir: Path, real_ssh: str) -> str:
    """The client's ssh: writes one line for each run to `ssh-runs.log` (its kind: a login, a run through a
    live control master, `ssh -G` reading the configuration, or a run the cut refused), starts a watcher of
    each login's start and end (`LOGIN_WATCHER`), and refuses to dial while the cut flag exists (a network
    cut a non-root client can make)."""
    path = workdir / "ssh-cut-wrapper"
    runs = shlex.quote(str(workdir / "ssh-runs.log"))
    watcher = workdir / "ssh-login-watcher.py"
    watcher.write_text(LOGIN_WATCHER)
    real = shlex.quote(shutil.which(real_ssh) or real_ssh)
    path.write_text(f"""#!/bin/sh
for a in "$@"; do
  if [ "$a" = "-G" ]; then echo config >> {runs}; exec {real} "$@"; fi
done
if [ -e {shlex.quote(str(workdir / 'cut'))} ]; then
  echo refused >> {runs}
  echo "ssh: connect to host: Network is unreachable" >&2
  exit 255
fi
master=; own=; control=; take=; nofallback=
for a in "$@"; do
  if [ -n "$take" ]; then control=$a; take=; continue; fi
  case "$a" in
    -M|*ControlMaster=yes*) master=1 ;;
    *ProxyCommand=false*) nofallback=1 ;;
    *ControlPath=none*) own=1 ;;
    *ControlPath=*) control=${{a#*ControlPath=}} ;;
    -S) take=1 ;;
  esac
done
case "$control" in *%%*) control=$(printf '%s' "$control" | sed 's/%%/%/g') ;; esac
if [ -n "$master" ]; then kind=master
elif [ -n "$own" ]; then kind=own
elif [ -n "$control" ] && [ -S "$control" ]; then kind=mux
elif [ -n "$control" ] && [ -n "$nofallback" ]; then kind=nofallback
elif [ -n "$control" ]; then kind=fallback
else kind=plain
fi
echo $kind >> {runs}
case $kind in
  master) watch_socket=$control ;;
  *) watch_socket= ;;
esac
if [ "$kind" != mux ] && [ "$kind" != nofallback ]; then
  detach=; command -v setsid >/dev/null 2>&1 && detach=setsid
  $detach python3 {shlex.quote(str(watcher))} $$ {runs} "$watch_socket" </dev/null >/dev/null 2>&1 &
fi
exec {real} "$@"
""")
    path.chmod(0o700)
    return str(path)


def runs_mark(link: "Link", tag: str):
    """Marks this moment in the client's ssh runs log."""
    with open(link.workdir / "ssh-runs.log", "a") as runs:
        runs.write(f"mark {tag}\n")


def logins_since(link: "Link", tag: str) -> int:
    """The client's ssh logins since `runs_mark(tag)`: ssh runs that started a login (a login refused by
    the network counts too; the wrapper cut refuses before ssh starts)."""
    try:
        lines = (link.workdir / "ssh-runs.log").read_text().splitlines()
    except OSError:
        return 0
    marks = [i for i, line in enumerate(lines) if line == f"mark {tag}"]
    after = lines[marks[-1] + 1:] if marks else lines
    return sum(1 for line in after if line in LOGIN_KINDS)


def max_logins_in_flight_since(link: "Link", tag: str) -> int:
    """The most logins in flight at once since `runs_mark(tag)`, from the watcher's start and end lines (a
    login with no end yet counts as in flight to the end)."""
    try:
        lines = (link.workdir / "ssh-runs.log").read_text().splitlines()
    except OSError:
        return 0
    marks = [i for i, line in enumerate(lines) if line == f"mark {tag}"]
    after = lines[marks[-1] + 1:] if marks else lines
    starts: dict[str, float] = {}
    ends: dict[str, float] = {}
    for line in after:
        parts = line.split()
        if len(parts) == 3 and parts[0] in ("start", "end"):
            (starts if parts[0] == "start" else ends).setdefault(parts[1], float(parts[2]))
    events = []
    for pid, at in starts.items():
        events.append((at, 1))
        events.append((ends.get(pid, float("inf")), -1))
    most = now = 0
    for _, step in sorted(events, key=lambda event: (event[0], event[1])):
        now += step
        most = max(most, now)
    return most


def recovery_steps(link: "Link", tag: str, restored: float, usable: float, term: "Terminal | None" = None) -> str:
    """Where a recovery's time went, from the wall-clock moment the network came back or the carrier
    dropped (`restored`) to the moment the terminal echoed (`usable`): until the first login started (the
    client noticing the path, its probe or its backoff), the ssh login itself (the watcher's start and
    end), the channel open (the login's end to the link's first byte path, `link-open`: the remote exec
    of the session's link command), the session open (`link-open` to `link-ready`: the handshake and the
    resume), the first byte, and the echo (the first byte to the marker). The first byte is the send of
    the echo run to the terminal's first echo of the typed text; the wait before it (the connected state,
    the attach, any echo run that failed) is "link ready to send". A recovery with no login says so."""
    try:
        runs = (link.workdir / "ssh-runs.log").read_text().splitlines()
        log = (link.workdir / "connect.log").read_text(errors="replace").splitlines()
    except OSError:
        return "steps unknown"
    marks = [i for i, line in enumerate(runs) if line == f"mark {tag}"]
    starts, ends = {}, {}
    for line in runs[marks[-1] + 1:] if marks else runs:
        parts = line.split()
        if len(parts) == 3 and parts[0] in ("start", "end"):
            (starts if parts[0] == "start" else ends).setdefault(parts[1], float(parts[2]))
    # The link that became ready: its `link-ready:<lane>` and the last `link-open:<lane>` before it
    # (an earlier attempt that opened and failed is part of the channel open's wait, not of the
    # session open).
    opens: dict[str, float] = {}
    opened = ready = None
    for line in log:
        head, _, rest = line.partition(" ")
        try:
            at = float(head)
        except ValueError:
            continue
        if at < restored or not rest.startswith("cmux-remote-timing "):
            continue
        phase = rest.split()[1] if len(rest.split()) > 1 else ""
        name, _, lane = phase.partition(":")
        if name == "link-open":
            opens[lane] = at
        elif name == "link-ready":
            ready, opened = at, opens.get(lane)
            break
    words = []
    first = min(starts.items(), key=lambda item: item[1], default=None)
    login_end = None
    if first is not None:
        pid, began = first
        words.append(f"to login start {max(0.0, began - restored):.2f}s")
        if pid in ends:
            login_end = ends[pid]
            words.append(f"ssh login {login_end - began:.2f}s")
    if opened is not None and ready is not None and opened <= ready:
        if login_end is not None:
            words.append(f"channel open {max(0.0, opened - login_end):.2f}s")
        else:
            words.append(f"no login; to channel open {max(0.0, opened - restored):.2f}s")
        words.append(f"session open {ready - opened:.2f}s")
    elif ready is not None:
        if login_end is not None:
            words.append(f"login end to link ready {max(0.0, ready - login_end):.2f}s")
        else:
            words.append(f"no login; to link ready {max(0.0, ready - restored):.2f}s")
    first_output = getattr(term, "first_output_at", None) if term is not None else None
    sent = getattr(term, "sent_at", None) if term is not None else None
    if ready is not None and first_output is not None and sent is not None and sent >= ready:
        # The send is the last echo run's: earlier runs that failed are in "link ready to send".
        words.append(f"link ready to send {sent - ready:.2f}s")
        words.append(f"first byte {max(0.0, first_output - sent):.2f}s")
        words.append(f"first byte to echo {max(0.0, usable - first_output):.2f}s")
    elif ready is not None:
        words.append(f"link ready to echo {max(0.0, usable - ready):.2f}s")
    return "steps: " + ", ".join(words) if words else "steps unknown"


def time_to_usable(link: Link, term: Terminal, tag: str, timeout=240.0) -> float:
    """Seconds until the link is connected again and the terminal echoes a marker."""
    t0 = mono()
    deadline = t0 + timeout
    last = ""
    errors: list[str] = []
    while mono() < deadline:
        if link.proc and link.proc.poll() is not None:
            raise RuntimeError(f"remote connect EXITED {link.proc.returncode}: {link.log_tail()[-200:]}")
        try:
            state = link.await_ready(min(170.0, deadline - mono()))
        except OSError as e:  # the admin socket can reset while the link replaces its session
            last = f"admin: {e}"
            errors.append(last)
            continue
        if state.get("state") != "connected":
            last = str(state)
            continue
        try:
            term.run(f"echo {tag}-$((6*7))", f"{tag}-42", timeout=15)
            if errors:
                print(f"     note: {tag}: transient errors before usable: {errors[:3]}", flush=True)
            return mono() - t0
        except (OSError, EOFError, TimeoutError, RuntimeError) as e:
            last = str(e)
            errors.append(last[:120])
    raise TimeoutError(f"not usable within {timeout}s: {last[:200]}")


# ---------------------------------------------------------------- loopback-forward-v1

class Stream:
    """One loopback-forward-v1 stream. It sends at most the daemon's window before credit returns, and grants
    credit back as it consumes the target's bytes (the protocol's flow control in both directions)."""

    def __init__(self, c: Conn, stream: int, host: str, port: int, window=4 << 20):
        self.c, self.id = c, stream
        opened = c.req({"cmd": "loopback-open", "stream": stream, "host": host, "port": port, "window": window}, timeout=15)
        self.credit = int(opened.get("window") or 256 * 1024)
        self.eof = False
        self.closed: dict | None = None
        self.unacked = 0
        self.inbox: list[bytes] = []

    def _pump(self, timeout: float):
        m = self.c.event(timeout)
        if m.get("stream") != self.id:
            return
        ev = m.get("event")
        if ev == "loopback-data":
            data = base64.b64decode(m["data"])
            self.unacked += len(data)
            if self.unacked >= 256 * 1024:
                self.c.send({"cmd": "loopback-credit", "stream": self.id, "bytes": self.unacked}, reply=False)
                self.unacked = 0
            self.inbox.append(data)
        elif ev == "loopback-credit":
            self.credit += int(m.get("bytes") or 0)
        elif ev == "loopback-eof":
            self.eof = True
        elif ev == "loopback-closed":
            self.closed = m

    def write(self, data: bytes, timeout=120.0):
        deadline = mono() + timeout
        for i in range(0, len(data), 60 * 1024):
            chunk = data[i:i + 60 * 1024]
            while self.credit < len(chunk):
                if self.closed:
                    raise RuntimeError(f"stream closed while sending: {self.closed}")
                self._pump(deadline - mono())
            self.credit -= len(chunk)
            self.c.send({"cmd": "loopback-data", "stream": self.id, "data": base64.b64encode(chunk).decode()}, reply=False)

    def shutdown(self):
        self.c.send({"cmd": "loopback-shutdown", "stream": self.id}, reply=False)

    def read(self, timeout=30.0) -> bytes | None:
        """The next target bytes; None at EOF or close."""
        deadline = mono() + timeout
        while not self.inbox and not (self.eof or self.closed):
            self._pump(deadline - mono())
        return self.inbox.pop(0) if self.inbox else None

    def close(self):
        if not self.closed:
            self.c.send({"cmd": "loopback-close", "stream": self.id}, reply=False)


def http(c: Conn, sid: int, port: int, method: str, path: str, body=b"", sink=None, timeout=120.0):
    """One HTTP/1.1 request on a new forwarded stream; returns (status, headers, body or digest)."""
    s = Stream(c, sid, "localhost", port)
    req = (f"{method} {path} HTTP/1.1\r\nHost: localhost:{port}\r\nConnection: close\r\n"
           f"Content-Length: {len(body)}\r\n\r\n").encode() + body
    s.write(req)
    buf, head, h, got = b"", None, hashlib.sha256(), 0
    deadline = mono() + timeout
    while mono() < deadline:
        chunk = s.read(deadline - mono())
        if chunk is None:
            break
        if head is None:
            buf += chunk
            if b"\r\n\r\n" in buf:
                head, rest = buf.split(b"\r\n\r\n", 1)
                buf = b""
                chunk = rest
            else:
                continue
        got += len(chunk)
        if sink:
            h.update(chunk)
        else:
            buf += chunk
    s.close()
    if head is None:
        raise RuntimeError(f"no HTTP response (closed: {s.closed})")
    lines = head.decode(errors="replace").split("\r\n")
    headers = {k.strip().lower(): v.strip() for k, _, v in (ln.partition(":") for ln in lines[1:])}
    return int(lines[0].split()[1]), headers, (h.hexdigest(), got) if sink else buf


def websocket_echo(c: Conn, sid: int, port: int) -> str:
    s = Stream(c, sid, "localhost", port)
    key = base64.b64encode(secrets.token_bytes(16)).decode()
    s.write((f"GET /ws HTTP/1.1\r\nHost: localhost:{port}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
             f"Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n\r\n").encode())
    buf = b""
    while b"\r\n\r\n" not in buf:
        chunk = s.read(15)
        if chunk is None:
            raise RuntimeError("closed during the upgrade")
        buf += chunk
    head, buf = buf.split(b"\r\n\r\n", 1)
    if b" 101 " not in head.split(b"\r\n")[0]:
        raise RuntimeError(head.split(b"\r\n")[0].decode())
    msg, mask = b"cmux-matrix-ws", secrets.token_bytes(4)
    s.write(bytes([0x81, 0x80 | len(msg)]) + mask + bytes(b ^ mask[i % 4] for i, b in enumerate(msg)))
    while len(buf) < 2 + len(msg):
        chunk = s.read(15)
        if chunk is None:
            break
        buf += chunk
    s.close()
    if buf[2:2 + len(msg)] != msg:
        raise RuntimeError(f"echo mismatch {buf[:40]!r}")
    return msg.decode()


# ---------------------------------------------------------------- host-side helpers

def host_cpu_seconds(host: Host, pids: list[int]) -> dict[int, float]:
    if not pids:
        return {}
    script = "tck=$(getconf CLK_TCK 2>/dev/null || echo 100)\nfor p in " + " ".join(map(str, pids)) + """; do
  if [ -r /proc/$p/stat ]; then
    awk -v p=$p -v t=$tck '{print p, ($14+$15)/t}' /proc/$p/stat
  else
    echo "$p $(ps -o time= -p $p 2>/dev/null | tr -d ' ')"
  fi
done
"""
    out: dict[int, float] = {}
    for line in host.sh(script)[1].splitlines():
        parts = line.split()
        if len(parts) != 2:
            continue
        val = parts[1]
        try:
            if ":" in val:  # macOS ps: [[hh:]mm:]ss.cc
                secs = 0.0
                for part in val.replace("-", ":").split(":"):
                    secs = secs * 60 + float(part)
                out[int(parts[0])] = secs
            else:
                out[int(parts[0])] = float(val)
        except ValueError:
            pass
    return out


def session_pids(host: Host, session: str) -> list[int]:
    code, out = host.sh(f"ps -axo pid=,args= | grep -F -- {shlex.quote('--session ' + session)} | grep -v grep")
    return [int(line.split()[0]) for line in out.splitlines() if line.strip() and line.split()[0].isdigit()]


def host_pid_alive(host: Host, pid: int) -> bool:
    return host.sh(f"kill -0 {pid} 2>/dev/null && echo alive")[1].strip().endswith("alive")


def resolve_ip(host: Host) -> str:
    out = subprocess.run(host.base() + ["-G", host.dest], capture_output=True, text=True).stdout
    name = next((ln.split()[1] for ln in out.splitlines() if ln.startswith("hostname ")), host.dest)
    return socket.gethostbyname(name)


def iptables_cut(ip: str, on: bool):
    op = "-I" if on else "-D"
    for chain, flag in (("OUTPUT", "-d"), ("INPUT", "-s")):
        subprocess.run(["sudo", "-n", "iptables", op, chain, flag, ip, "-j", "DROP"], check=on, capture_output=True)


def summarize_workspaces(link) -> dict:
    c = handshake(link.sock)
    try:
        tree = c.req({"cmd": "list-workspaces"})
    finally:
        c.close()
    names, tabs = [], []
    for w in tree.get("workspaces", []):
        names.append(w.get("name"))
        for sc in w.get("screens", []):
            for p in sc.get("panes", []):
                for t in p.get("tabs", []):
                    tabs.append({"name": t.get("name"), "cwd": t.get("cwd"), "dead": t.get("dead")})
    return {"names": names, "tabs": tabs}


def boot_id(host) -> str:
    try:
        return host.raw("cat /proc/sys/kernel/random/boot_id 2>/dev/null || sysctl -n kern.boottime", timeout=30) \
            .stdout.decode(errors="replace").strip()
    except subprocess.TimeoutExpired:
        return ""


def wait_ssh_back(host, t0: float, before: str, limit=900.0) -> float:
    """Seconds until the host answers ssh again from a NEW boot (an answer from the old boot, before the
    reboot took effect, does not count); each attempt blocks for its connect timeout."""
    while mono() - t0 < limit:
        now = boot_id(host)
        if now and now != before:
            return mono() - t0
    raise TimeoutError(f"host not back from a new boot after {limit}s")


# ---------------------------------------------------------------- a chat on the host's acpmux, as the app runs it

FAKE_AGENT = HERE.parent.parent / "cmux-tui" / "crates" / "acpmux" / "tests" / "fake_agent.py"


class Chat:
    """One agent tab on the host, read as the Mac app reads it: agent-session-attach over the link's socket,
    live `agent-session-record` pushes, and `after_seq` pages after a break."""

    def __init__(self, sock: str, surface: int):
        self.sock, self.surface = sock, surface
        self.records: dict[int, dict] = {}
        self.live = 0
        self.a: Conn | None = None

    def _take(self, events):
        for r in events:
            if isinstance(r, dict) and isinstance(r.get("seq"), int):
                self.records[r["seq"]] = r

    def attach(self):
        """Attach (again) from the newest seq held, and page until the log has no more."""
        if self.a:
            self.a.close()
        self.a = handshake(self.sock)
        req = {"cmd": "agent-session-attach", "surface": self.surface, "limit": 500}
        if self.records:
            req["after_seq"] = max(self.records)
        page = self.a.req(req, 60)
        self._take(page.get("events", []))
        while page.get("hasMore"):
            page = self.a.req({"cmd": "agent-session-events", "surface": self.surface,
                               "after_seq": max(self.records), "limit": 500}, 60)
            self._take(page.get("events", []))

    def prompt(self, text: str) -> dict:
        return self.a.req({"cmd": "agent-session-prompt", "surface": self.surface,
                           "prompt_id": f"rsm-{secrets.token_hex(4)}", "text": text}, 60)

    def pump(self, done, timeout: float) -> bool:
        """Read live records until done(self) or the timeout; an ended attachment raises EOFError."""
        deadline = mono() + timeout
        while not done(self) and mono() < deadline:
            try:
                m = self.a.event(min(1.0, deadline - mono()))
            except (socket.timeout, TimeoutError):
                continue
            if m.get("event") == "agent-session-record" and m.get("surface") == self.surface:
                self.live += 1
                self._take([m.get("record")])
            elif m.get("event") == "agent-session-closed" and m.get("surface") == self.surface:
                raise EOFError(f"attachment closed: {m.get('reason')}")
        return done(self)

    def text(self, after: int = 0) -> str:
        return "\n".join(json.dumps(self.records[s]) for s in sorted(self.records) if s > after)

    def close(self):
        if self.a:
            self.a.close()


def turn_report(chat: Chat, after: int, file_text: str) -> tuple[bool, str]:
    """A turn of "edit-for:" is complete when it ended, every edit's reply chunk and finished tool call is in the
    log, and the host file has exactly those edits."""
    text = chat.text(after)
    total = re.search(r"edited (\d+) lines", text)
    n = int(total.group(1)) if total else -1
    chunks = {int(x) for x in re.findall(r"edited (\d+);", text)}
    calls = {int(x) for ln in text.splitlines() if "completed" in ln for x in re.findall(r"edit-\d+-(\d+)", ln)}
    lines = re.findall(r"^edit (\d+)$", file_text, re.M)
    seqs = sorted(s for s in chat.records if s > after)
    gaps = sum(1 for a, b in zip(seqs, seqs[1:]) if b != a + 1)
    ended = "end_turn" in text or total is not None
    ok = ended and n > 0 and chunks == set(range(n)) and calls == set(range(n)) and lines == [str(i) for i in range(n)]
    return ok, (f"turn {'ended' if ended else 'NOT ended'} with {n} edits; reply chunks {len(chunks)}/{n}; "
                f"finished edit calls {len(calls)}/{n}; host file {len(lines)} lines {'match' if lines == [str(i) for i in range(n)] else 'DIFFER'}; "
                f"records {len(seqs)} (seq {seqs[0] if seqs else '-'}..{seqs[-1] if seqs else '-'}, {gaps} gap(s)); {chat.live} live")


def chat_lane(args, host: Host, res: Results, link: "Link", term: "Terminal", scratch_abs: str, rb_sh: str):
    """The agent chat on the host through the daemon path the Mac app uses (new-conversation-tab on this
    host's registry, agent-session-trust/start/attach/prompt), with the repo's fake ACP agent: no credentials,
    no model. One turn edits a file on the host; the carrier dies mid-turn; then the client dies mid-turn."""
    chat_dir = f"{scratch_abs}/chat"
    host.sh(f'mkdir -p "{chat_dir}/work" && : > "{chat_dir}/edits.txt" && : > "{chat_dir}/edits2.txt"')
    host.put(Path(args.fake_agent), f"{chat_dir}/fake_agent.py")
    # acpmux of the daemon the link started lives in the host's default home (the link passes no environment):
    # keep what was there, refuse to touch a running agent daemon, restore everything in cleanup.
    code, out = host.sh(f'''py=$(command -v {shlex.quote(args.host_python)}) || exit 3
h="$HOME/.acpmux"; [ -e "$h" ] && echo existed=1 || echo existed=0
if [ -S "$h/acpmux.sock" ] && "$py" -c 'import socket,sys; s=socket.socket(socket.AF_UNIX); s.connect(sys.argv[1])' "$h/acpmux.sock" 2>/dev/null; then echo live=1; exit 0; fi
[ -e "$h/config.json" ] && cp -p "$h/config.json" "{chat_dir}/config.json.before"
[ -e "$h" ] && ls -A "$h" > "{chat_dir}/acpmux-before.txt"
mkdir -p "$h" && chmod 700 "$h"
printf '{{"harnesses":{{"fake":{{"argv":["env","FAKE_NO_MODES=1","%s","%s"],"family":"fake"}}}},"defaultHarness":"fake"}}' "$py" "{chat_dir}/fake_agent.py" > "$h/config.json"
chmod 600 "$h/config.json"; echo py=$py''')
    if "live=1" in out:
        res.add("SKIP", "chat-*", "an agent daemon already runs in the host's default acpmux home; not touched")
        return
    if code:
        res.add("FAIL", "chat-setup", f"exit {code}: {out.strip()[-200:]}")
        return
    args.chat_restore = {"existed": "existed=1" in out, "dir": chat_dir}
    work = f"{chat_dir}/work"
    path1, path2 = f"{chat_dir}/edits.txt", f"{chat_dir}/edits2.txt"
    read_file = lambda p: host.sh(f'cat "{p}"')[1]
    ended = lambda after: (lambda ch: bool(re.search(r"edited \d+ lines", ch.text(after))))

    # 1. Start the chat and run one streamed turn that edits a host file; the carrier dies 4 s into it.
    try:
        c = handshake(link.sock)
        ident = c.req({"cmd": "identify"})
        caps = set(ident.get("capabilities") or [])
        c.req({"cmd": "new-workspace", "name": "remote-host-matrix-chat"})
        tab = c.req({"cmd": "new-conversation-tab", "agent_session": {"host": "registry:" + ident["session_id"]}})["surface"]
        trust = c.req({"cmd": "agent-session-trust", "surface": tab, "cwd": work, "level": "trusted"})
        t0 = mono()
        started = c.req({"cmd": "agent-session-start", "surface": tab, "cwd": work, "harness": "fake"}, 120)
        start_s = mono() - t0
        c.close()
        chat = Chat(link.sock, tab)
        chat.attach()
        chat.prompt(f"edit-for: 12 {path1}")  # on the attached connection, as the app sends it
        streamed = chat.pump(lambda ch: ch.live >= 6, 15)
        res.add("PASS" if streamed else "FAIL", "chat-start+stream",
                f"tab {tab}, session {str(started.get('session'))[:16]}, started in {start_s:.2f}s; trust {str(trust)[:60]}; "
                f"{chat.live} records streamed live in the first seconds; attach-v1 {'agent-session-attach-v1' in caps}")
    except Exception as e:
        res.add("FAIL", "chat-start+stream", str(e)[:300])
        return
    try:
        killed = link.drop()
        dt = time_to_usable(link, term, "RSM-CHATDROP")
        live0, note = chat.live, "the attachment stayed open across the drop"
        try:
            chat.pump(lambda ch: ch.live >= live0 + 2, 5)
        except (EOFError, OSError) as e:
            note = f"the attachment ended at the drop ({str(e)[:50]}), attached again after_seq"
            chat.attach()
        chat.pump(ended(0), 60)
        ok, ev = turn_report(chat, 0, read_file(path1))
        res.add("PASS" if ok else "FAIL", "chat-carrier-drop-mid-turn",
                f"killed ssh {killed} mid-turn (12 s turn); terminal usable {dt:.2f}s later; {note}; {ev}")
    except Exception as e:
        res.add("FAIL", "chat-carrier-drop-mid-turn", str(e)[:300])
    # 2. The client (the app) dies mid-turn and starts again: the tab, its chat and the turn are still there.
    try:
        mark = max(chat.records) if chat.records else 0
        live0 = chat.live
        chat.prompt(f"edit-for: 8 {path2}")
        chat.pump(lambda ch: ch.live >= live0 + 4, 15)
        chat.close()
        link.stop(signal.SIGKILL)
        link.start(install=False)
        dt = time_to_usable(link, term, "RSM-CHATRESTART")
        chat2 = Chat(link.sock, tab)
        chat2.records = {s: r for s, r in chat.records.items() if s <= mark}
        chat2.attach()
        chat2.pump(ended(mark), 60)
        ok, ev = turn_report(chat2, mark, read_file(path2))
        whole = Chat(link.sock, tab)
        whole.attach()
        kept = len(whole.records) >= len(chat2.records) and re.search(r"edited 0;", whole.text()) is not None
        whole.close()
        chat2.close()
        res.add("PASS" if ok and kept else "FAIL", "chat-client-restart",
                f"client killed 2 s into an 8 s turn, started again, usable {dt:.2f}s later; {ev}; "
                f"full transcript from seq 0 after restart: {len(whole.records)} records, first turn {'kept' if kept else 'LOST'}")
    except Exception as e:
        res.add("FAIL", "chat-client-restart", str(e)[:300])


def chat_restore(args, host: Host, rb_sh: str):
    r = getattr(args, "chat_restore", None)
    if not r:
        return
    host.sh(f'''h="$HOME/.acpmux"; env -u ACPMUX_HOME "{rb_sh}" acp daemon shutdown --end-agents >/dev/null 2>&1
if [ -e "{r['dir']}/config.json.before" ]; then cp -p "{r['dir']}/config.json.before" "$h/config.json"; else rm -f "$h/config.json"; fi
if [ -e "{r['dir']}/acpmux-before.txt" ]; then
  ls -A "$h" | while IFS= read -r e; do grep -qxF "$e" "{r['dir']}/acpmux-before.txt" || rm -rf "$h/$e"; done
else case "$h" in */.acpmux) rm -rf "$h" ;; esac; fi''')


# ---------------------------------------------------------------- the POSIX (macOS, Linux) host matrix

def posix_matrix(args, host: Host, res: Results, workdir: Path):
    scratch = args.host_scratch
    rb = args.remote_binary or "$HOME/.local/bin/cmux-tui"
    rb_sh = rb.replace("~/", "$HOME/", 1) if rb.startswith("~/") else rb
    host.sh(f"mkdir -p {scratch}/folder-a {scratch}/folder-b && chmod 700 {scratch}")
    host.put(DEVSERVER, f"{scratch.replace('$HOME/', '')}/devserver.py" if scratch.startswith("$HOME/") else f"{scratch}/devserver.py")
    home = host.sh("printf %s \"$HOME\"")[1].strip()
    folder = scratch.replace("$HOME", home) + "/folder-a"
    before = host.sh(f'"{rb_sh}" --version 2>&1 || true')[1].strip().splitlines()[-1:] or ["?"]

    cut_mode = args.cut
    if cut_mode == "auto":
        cut_mode = "iptables" if sys.platform.startswith("linux") and subprocess.run(
            ["sudo", "-n", "iptables", "-S", "OUTPUT"], capture_output=True).returncode == 0 else "ssh-wrapper"
    link = Link(args, host, workdir)
    # Every run of the client's ssh is counted (logins per recovery); it refuses only in ssh-wrapper cuts.
    link.ssh_binary = wrapper_ssh(workdir, args.ssh_binary)

    # 1. First connect: probe, install if missing or stale, start the daemon, serve the local socket.
    t0 = mono()
    runs_mark(link, "first")
    link.start(install=True)
    state = link.await_ready(240)
    first = mono() - t0
    if state.get("state") != "connected":
        res.add("FAIL", "connect+install", f"{state} | {link.log_tail()}")
        return
    c = handshake(link.sock)
    ident = c.req({"cmd": "identify"})
    c.close()
    client_build = subprocess.run([args.client_bin, "--version"], capture_output=True, text=True).stdout.strip()
    same = ident.get("build_commit") and ident["build_commit"] in client_build
    res.add("PASS" if same else "FAIL", "connect+install",
            f"before: {before[0][:60]!r}; after: build {str(ident.get('build_commit'))[:12]} (client {client_build[:40]!r}); "
            f"ready in {first:.1f}s; daemon pid {ident.get('pid')}; {logins_since(link, 'first')} ssh login(s), at most "
            f"{max_logins_in_flight_since(link, 'first')} in flight", first_connect_s=round(first, 2),
            first_connect_logins=logins_since(link, "first"),
            first_connect_logins_in_flight=max_logins_in_flight_since(link, "first"))
    daemon_pid = ident.get("pid")
    # The daemon's socket: a daemon the link started under --remote-state-dir is not at the session's
    # default socket, and cleanup must reach it to end its terminals.
    sock_arg = re.search(r"--socket (\S+)", host.sh(f"ps -o args= -p {daemon_pid}")[1])
    args.daemon_socket = sock_arg.group(1) if sock_arg else None

    # 2. A new terminal in a given folder.
    key = str(uuid.uuid4())
    try:
        t1 = Terminal.create(link.sock, key, folder, "shell")
        out = t1.run("pwd; echo RSM-PID-$$", re.compile(r"RSM-PID-(\d+)"))
        shell_pid = re.search(r"RSM-PID-(\d+)", out.replace("RSM-PID-$$", "")).group(1)
        res.add("PASS" if folder in out else "FAIL", "terminal-in-folder", f"cwd {folder!r} {'seen' if folder in out else 'missing'}; shell pid {shell_pid}")
    except Exception as e:
        res.add("FAIL", "terminal-in-folder", str(e)[:300])
        return
    t1.run(f"i=1; while [ $i -le {LINES} ]; do echo rsm-line-$i; i=$((i+1)); done; echo RSM-LINES-DONE", "RSM-LINES-DONE", 60)

    # 3. A dev server in a second terminal, found by terminal-ports.
    t2 = Terminal.create(link.sock, key, folder, "devserver")
    py = args.host_python
    out = t2.run(f"{py} {scratch.replace('$HOME', home)}/devserver.py", re.compile(r"http://127\.0\.0\.1:(\d+)/"))
    port = int(re.search(r"http://127\.0\.0\.1:(\d+)/", out).group(1))
    c = handshake(link.sock)
    try:
        ports = c.req({"cmd": "terminal-ports", "surface": t2.surface})
        hit = [x for x in ports.get("listeners", []) if x.get("port") == port]
        res.add("PASS" if hit else "FAIL", "terminal-ports", f"server on {port}; reported {[x.get('port') for x in ports.get('listeners', [])]}")
    except Exception as e:
        res.add("FAIL", "terminal-ports", str(e)[:300])
    finally:
        c.close()

    # 4. loopback-forward-v1: HTTP, WebSocket, a large body each way, latency, throughput and daemon CPU.
    sid = iter(range(1, 10_000))
    server_pid = None
    c = handshake(link.sock, loopback=True)
    try:
        status, _, body = http(c, next(sid), port, "GET", "/healthz")
        server_pid = json.loads(body).get("pid")
        res.add("PASS" if status == 200 else "FAIL", "forward-http", f"GET /healthz {status} {body[:60]!r}")
    except Exception as e:
        res.add("FAIL", "forward-http", str(e)[:300])
    try:
        res.add("PASS", "forward-websocket", f"echoed {websocket_echo(c, next(sid), port)!r}")
    except Exception as e:
        res.add("FAIL", "forward-websocket", str(e)[:300])
    try:
        pids = session_pids(host, args.session)
        cpu0 = host_cpu_seconds(host, pids)
        t0 = mono()
        status, headers, (dig, got) = http(c, next(sid), port, "GET", f"/bytes?n={DOWNLOAD_BYTES}", sink=True, timeout=600)
        wall = mono() - t0
        cpu1 = host_cpu_seconds(host, pids)
        dcpu = cpu1.get(daemon_pid, 0) - cpu0.get(daemon_pid, 0)
        allcpu = sum(cpu1.get(p, 0) - cpu0.get(p, 0) for p in pids)
        up = secrets.token_bytes(UPLOAD_BYTES)
        ustatus, _, ubody = http(c, next(sid), port, "POST", "/sink", body=up, timeout=600)
        uok = json.loads(ubody).get("sha256") == hashlib.sha256(up).hexdigest()
        ok = status == 200 and got == DOWNLOAD_BYTES and dig == headers.get("x-sha256") and uok
        mbps = DOWNLOAD_BYTES / wall / 1e6
        res.add("PASS" if ok else "FAIL", "forward-large-body",
                f"50 MB down {got} B sha {'ok' if dig == headers.get('x-sha256') else 'BAD'} in {wall:.2f}s = {mbps:.1f} MB/s; "
                f"8 MiB up sha {'ok' if uok else 'BAD'}; host CPU during download: daemon {dcpu:.2f}s "
                f"({100 * dcpu / wall:.0f}%), all session processes {allcpu:.2f}s ({100 * allcpu / wall:.0f}%)",
                download_mb_s=round(mbps, 1), download_s=round(wall, 2), daemon_cpu_pct=round(100 * dcpu / wall),
                session_cpu_pct=round(100 * allcpu / wall))
    except Exception as e:
        res.add("FAIL", "forward-large-body", str(e)[:300])
    try:
        samples = []
        for _ in range(10):
            t0 = mono()
            st, _, b = http(c, next(sid), port, "POST", "/echo", body=b"x" * 1024)
            samples.append((mono() - t0) * 1000)
            assert st == 200 and len(b) == 1024
        med = statistics.median(samples)
        res.add("PASS", "forward-latency-1k", f"median {med:.1f} ms of 10 (min {min(samples):.1f}, max {max(samples):.1f}), new stream each",
                request_1k_median_ms=round(med, 1))
    except Exception as e:
        res.add("FAIL", "forward-latency-1k", str(e)[:300])
    c.close()

    # 4b. The agent chat lane: a turn that edits a host file, through a carrier drop and a client restart.
    if args.chat:
        chat_lane(args, host, res, link, t1, scratch.replace("$HOME", home), rb_sh)
        if args.chat_only:
            link.stop()
            report_leaks(res, link)
            return
    else:
        res.add("SKIP", "chat-*", "--no-chat")

    def survivors(tag: str) -> str:
        out = t1.run("echo RSM-PID-$$", re.compile(r"RSM-PID-(\d+)"))
        now = re.search(r"RSM-PID-(\d+)", out.replace("RSM-PID-$$", "")).group(1)
        c = handshake(link.sock, loopback=True)
        try:
            spid = json.loads(http(c, 1, port, "GET", "/healthz")[2]).get("pid")
        except Exception as e:
            spid = f"error {e}"
        finally:
            c.close()
        sb = t1.scrollback()
        lines_ok = "rsm-line-1\n" in sb and f"rsm-line-{LINES}\n" in sb
        ok = now == shell_pid and spid == server_pid and lines_ok
        return ("PASS" if ok else "FAIL"), (f"shell {'same' if now == shell_pid else f'NEW {now}'} ({shell_pid}); "
                                             f"dev server {'same' if spid == server_pid else f'CHANGED {spid}'}; "
                                             f"scrollback {LINES} lines {'kept' if lines_ok else 'LOST'}")

    ip = resolve_ip(host) if cut_mode == "iptables" else None

    def cut(on: bool):
        """A network cut between client and host: packets dropped (iptables), or the ssh carrier killed and
        every redial refused (ssh-wrapper)."""
        if ip:
            iptables_cut(ip, on)
        elif on:
            link.cut_flag.touch()
            link.drop()
        else:
            link.cut_flag.unlink(missing_ok=True)

    # A plain `ssh host true` login on this path, five times: the recovery budget scales with it.
    login_samples = []
    for _ in range(5):
        t_login = mono()
        host.raw("true", timeout=60)
        login_samples.append(mono() - t_login)
    plain_login = statistics.median(login_samples)
    limit = 1.0 if plain_login < 0.4 else plain_login + 0.3
    res.add("PASS", "plain-ssh-login", f"median {plain_login:.2f}s of 5 (min {min(login_samples):.2f}, max "
            f"{max(login_samples):.2f}); recovery budget {'1 s' if plain_login < 0.4 else f'{limit:.2f}s (login + 0.3 s)'}",
            plain_ssh_login_s=round(plain_login, 2), recovery_budget_s=round(limit, 2))

    # What the usable check itself costs on a link that is up (the terminal echo through the link):
    # part of every "usable" time below, and of no plain ssh login.
    probe_samples = [time_to_usable(link, t1, f"RSM-BASE{i}") for i in range(3)]
    probe = statistics.median(probe_samples)
    res.add("PASS", "usable-check-baseline", f"median {probe:.2f}s of 3 on a link that is up (terminal echo)",
            usable_check_baseline_s=round(probe, 2))

    def budget(seconds: float, logins: int = 0, in_flight: int = 0) -> str:
        """Usable within the budget once the echo check's own time on an up link is taken off, at most one
        ssh login, never two logins in flight: below 1 s where a plain login takes below 0.4 s, else within
        one plain login + 0.3 s."""
        return "PASS" if seconds - probe < limit and logins <= 1 and in_flight <= 1 else "FAIL"

    def budget_words(seconds: float, logins: int, in_flight: int = 0) -> str:
        return (f"{seconds:.2f}s, {max(0.0, seconds - probe):.2f}s without the {probe:.2f}s echo check (judged); "
                f"{logins} ssh login(s), at most {in_flight} in flight (budget {limit:.2f}s, at most 1 login, "
                f"1 in flight; plain login {plain_login:.2f}s)")

    def keys_once(tag: str, during) -> tuple[str, str]:
        """Type `echo TAG-$((2+3))` while `during` breaks the link; the output line TAG-5 must appear once."""
        c = handshake(link.sock)
        try:
            during(lambda: c.send({"cmd": "send", "surface": t1.surface, "text": f"echo {tag}-$((2+3))\r"}))
            rid = c.n
            try:
                reply = c.reply(rid, timeout=60)
                answer = "ok" if reply.get("ok") else f"refused: {str(reply.get('error'))[:80]}"
            except Exception as e:
                answer = f"no reply: {e}"
        finally:
            c.close()
        time_to_usable(link, t1, f"{tag}-AFTER")
        n = len(re.findall(rf"^{tag}-5\s*$", t1.scrollback(), re.M))
        return ("PASS" if n == 1 else "FAIL"), f"`send` {answer}; output line seen {n} time(s) (want exactly 1)"

    # 5. Carrier drop: the ssh transport dies; the link redials by itself.
    try:
        runs_mark(link, "drop")
        dropped = time.time()
        killed = link.drop()
        dt = time_to_usable(link, t1, "RSM-DROP")
        steps = recovery_steps(link, "drop", dropped, time.time(), t1)
        logins = logins_since(link, "drop")
        in_flight = max_logins_in_flight_since(link, "drop")
        st, ev = survivors("drop")
        res.add(st, "carrier-drop", f"killed ssh {killed}; usable again in {dt:.2f}s; {ev}", carrier_drop_to_usable_s=round(dt, 2),
                carrier_drop_logins=logins, carrier_drop_logins_in_flight=in_flight)
        res.add(budget(dt, logins, in_flight), "usable<1s-after-drop", f"{budget_words(dt, logins, in_flight)}; {steps}")
    except Exception as e:
        res.add("FAIL", "carrier-drop", str(e)[:300])

    # 5b. Keys typed while the carrier is being redialed, and during a 1.5 s break.
    try:
        st, ev = keys_once("RSM-KREDIAL", lambda type_keys: (link.drop(), type_keys()))
        res.add(st, "keys-once-redial", f"ssh killed, keys typed at once; {ev}")
    except Exception as e:
        res.add("FAIL", "keys-once-redial", str(e)[:300])
    if cut_mode != "none":
        def short_break(type_keys):
            cut(True)
            t0 = mono()
            time.sleep(0.2)  # part of the fixed 1.5 s outage
            type_keys()
            time.sleep(max(0.0, 1.5 - (mono() - t0)))
            cut(False)
        try:
            st, ev = keys_once("RSM-KBREAK", short_break)
            res.add(st, "keys-once-1.5s-break", f"1.5 s cut ({cut_mode}), keys typed 0.2 s in; {ev}")
        except Exception as e:
            cut(False)
            res.add("FAIL", "keys-once-1.5s-break", str(e)[:300])

    # 6. (b) Client kill and restart: the connect process is killed (the app crashes); the daemon stays on the host.
    try:
        link.stop(signal.SIGKILL)
        alive = host_pid_alive(host, daemon_pid)
        link.start(install=False)
        dt = time_to_usable(link, t1, "RSM-RESTART")
        c = handshake(link.sock)
        pid_after = c.req({"cmd": "identify"}).get("pid")
        c.close()
        st, ev = survivors("restart")
        ok = alive and pid_after == daemon_pid and st == "PASS"
        res.add("PASS" if ok else "FAIL", "client-kill-restart",
                f"daemon {'alive' if alive else 'GONE'} while no client; same daemon pid {pid_after == daemon_pid}; usable in {dt:.2f}s; {ev}",
                client_restart_to_usable_s=round(dt, 2))
    except Exception as e:
        res.add("FAIL", "client-kill-restart", str(e)[:300])

    # 7. (a) Network cuts of --cut-seconds (several lengths), then the network returns.
    for seconds in ([] if cut_mode == "none" else args.cut_seconds):
        row = f"network-cut-{seconds}s"
        try:
            if link.await_ready(120).get("state") != "connected":
                raise RuntimeError(f"link not connected before the cut: {link.log_tail()}")
            cut(True)
            time.sleep(seconds)  # the cut itself: a fixed outage, not a synchronization wait
            runs_mark(link, f"cut{seconds}")
            cut(False)
            restored = time.time()
            alive = link.proc.poll() is None
            if not alive:
                ev0 = f"client EXITED {link.proc.returncode} during the cut ({link.log_tail()[-160:]}); restarted; "
                link.start(install=False)
            else:
                ev0 = ""
            dt = time_to_usable(link, t1, f"RSM-CUT{seconds}")
            steps = recovery_steps(link, f"cut{seconds}", restored, time.time(), t1)
            logins = logins_since(link, f"cut{seconds}")
            in_flight = max_logins_in_flight_since(link, f"cut{seconds}")
            st, ev = survivors("cut")
            res.add(st if alive else "FAIL", row, f"{seconds}s cut ({cut_mode}); {ev0}usable {dt:.2f}s after restore; {ev}",
                    **{f"cut{seconds}_restore_to_usable_s": round(dt, 2), f"cut{seconds}_logins": logins,
                       f"cut{seconds}_logins_in_flight": in_flight})
            res.add(budget(dt, logins, in_flight), f"usable<1s-after-{seconds}s-cut",
                    f"{budget_words(dt, logins, in_flight)}; {steps}")
        except Exception as e:
            cut(False)
            res.add("FAIL", row, str(e)[:300])

    # 7b. A client that starts while the host is unreachable (the app launched offline), then the network returns.
    if cut_mode != "none":
        try:
            link.stop(signal.SIGKILL)
            if ip:
                iptables_cut(ip, True)
            else:
                link.cut_flag.touch()
            runs_mark(link, "offline-start")
            link.start(install=False)
            time.sleep(args.offline_seconds)  # the outage itself
            runs_mark(link, "offline")
            cut(False)
            restored = time.time()
            alive = link.proc.poll() is None
            if not alive:
                res.add("FAIL", "client-start-offline", f"remote connect exited {link.proc.returncode} during a "
                        f"{args.offline_seconds}s outage at start: {link.log_tail()[-240:]}")
                link.start(install=False)
            dt = time_to_usable(link, t1, "RSM-OFFLINE")
            steps = recovery_steps(link, "offline", restored, time.time(), t1)
            logins = logins_since(link, "offline")
            in_flight = max_logins_in_flight_since(link, "offline-start")
            if alive:
                res.add("PASS", "client-start-offline", f"client started during a {args.offline_seconds}s outage, kept trying, "
                        f"usable {dt:.2f}s after restore; {logins} ssh login(s) after restore, at most {in_flight} "
                        "in flight from the start",
                        offline_start_to_usable_s=round(dt, 2), offline_logins=logins, offline_logins_in_flight=in_flight)
                res.add(budget(dt, logins, in_flight), "usable-budget-after-offline-start",
                        f"{budget_words(dt, logins, in_flight)}; {steps}")
        except Exception as e:
            cut(False)
            res.add("FAIL", "client-start-offline", str(e)[:300])

    def restart_daemon(row: str, binary: str, before_pid):
        """`<binary> daemon restart` on the host, then the terminal, its shell, the dev server and the scrollback."""
        argv = host.sh(f"ps -o args= -p {before_pid}")[1].strip()
        sock = re.search(r"--socket (\S+)", argv)
        cmd = f'"{binary}" daemon restart --session {shlex.quote(args.session)}' + (f" --socket {sock.group(1)}" if sock else "")
        t0 = mono()
        runs_mark(link, row)
        code, out = host.sh(cmd + " 2>&1", timeout=180)
        # The link's logical session lives in the host's sidecar, which ends with its daemon. The link opens
        # a new session by itself (`session-renewed` on its JSON stream); an older client reported
        # `session-unavailable` and exited, and the app started a new connect. Measure that path too.
        # `daemon restart` returns once the new daemon answers: the time after it is "usable after back".
        relinked = ""
        after_back = None
        try:
            after_back = time_to_usable(link, t1, "RSM-DAEMON", timeout=30)
        except Exception as e:
            ended = link.proc.poll() is not None
            relinked = (f"link ENDED ({'session-unavailable' if 'session-unavailable' in link.log_tail() else e}), "
                        "a new connect was needed; ") if ended else f"link stuck: {str(e)[:80]}; "
            link.stop()
            link.start(install=False)
            time_to_usable(link, t1, "RSM-DAEMON2")
        dt = mono() - t0
        c = handshake(link.sock)
        ident = c.req({"cmd": "identify"})
        surface = find_surface(c, t1.terminal_id)
        c.close()
        if surface is not None:
            t1.surface = surface
        st, ev = survivors("daemon")
        ok = code == 0 and ident.get("pid") != before_pid and surface is not None and st == "PASS" and not relinked
        renewed = link.log_text().count('"session-renewed"')
        logins = logins_since(link, row)
        in_flight = max_logins_in_flight_since(link, row)
        back = f"{after_back:.2f}s after the daemon was back, " if after_back is not None else ""
        res.add("PASS" if ok else "FAIL", row,
                f"exit {code}; daemon pid {before_pid} -> {ident.get('pid')}, build {str(ident.get('build_commit'))[:12]}; "
                f"terminal {'kept' if surface is not None else 'GONE'}; {relinked}usable {back}{dt:.2f}s after the restart began; "
                f"session-renewed events so far {renewed}; {ev}",
                **{f"{row}_to_usable_s": round(dt, 2), f"{row}_logins": logins, f"{row}_logins_in_flight": in_flight,
                   **({f"{row}_after_back_s": round(after_back, 2)} if after_back is not None else {})})
        if after_back is not None:
            res.add(budget(after_back, logins, in_flight), f"usable-budget-after-{row}",
                    budget_words(after_back, logins, in_flight) + " from the daemon being back")
        else:
            res.add("FAIL", f"usable-budget-after-{row}", f"the link did not come back by itself; {logins} ssh login(s)")
        return ident

    # 8. (c) Daemon restart on the host.
    try:
        ident = restart_daemon("daemon-restart", rb_sh, daemon_pid)
        daemon_pid = ident.get("pid")
    except Exception as e:
        res.add("FAIL", "daemon-restart", str(e)[:300])

    # 8b. (d) The host's cmux binary is replaced by another build while terminals run, and that build takes over.
    if args.update_binary:
        try:
            staged = f"{scratch}/update-staged"
            host.put(Path(args.update_binary), staged.replace("$HOME/", "", 1))
            host.sh(f'chmod 755 "{staged}" && rm -f "{rb_sh}" && mv "{staged}" "{rb_sh}"')
            new_build = host.sh(f'"{rb_sh}" --version 2>&1')[1].strip()
            ident = restart_daemon("binary-update", rb_sh, daemon_pid)
            daemon_pid = ident.get("pid")
            res.rows[-1]["evidence"] = f"replaced with {new_build[:60]!r}; " + res.rows[-1]["evidence"]
            print(f"     ^ binary-update replaced with {new_build[:60]!r}", flush=True)
        except Exception as e:
            res.add("FAIL", "binary-update", str(e)[:300])
    else:
        res.add("SKIP", "binary-update", "needs --update-binary (another build for this host)")

    # 8c. (e) Host reboot: what comes back.
    if args.reboot:
        try:
            before_ws = summarize_workspaces(link)
            boot0 = boot_id(host)
            link.stop()
            host.sh("sudo -n shutdown -r now >/dev/null 2>&1 &", timeout=30)
            t0 = mono()
            back = wait_ssh_back(host, t0, boot0)
            starts, state = 0, {}
            while starts < 5 and state.get("state") != "connected":
                starts += 1
                link.stop()
                link.start(install=False)
                try:
                    state = link.await_ready(120)
                except RuntimeError as e:  # sshd answers before it accepts sessions: the first connect exits
                    state = {"state": "exited", "reason": str(e)[-160:]}
            dt = mono() - t0
            if state.get("state") != "connected":
                raise RuntimeError(f"no link {dt:.0f}s after the reboot after {starts} client starts: {state}")
            after_ws = summarize_workspaces(link)
            # Lazy start (terminal_respawn/lazy.rs): a plain shell of a workspace nobody shows is
            # parked after the reboot, not respawned: its tab has no terminal id until its first
            # need. Find the tab by its name, then read it through its surface: the read is a
            # need (server.rs get_surface wakes it), as the app's showing the workspace is.
            c = handshake(link.sock)
            parked = named_tab(c.req({"cmd": "list-workspaces"}), "remote-host-matrix", "shell")
            c.close()
            # Evidence only (the row's verdict stays on the first read): a tab that has no name yet
            # may get it later (a restore that finished after the link said connected) or never.
            late = ""
            if parked is None:
                waited = mono()
                while parked is None and mono() - waited < 15:
                    time.sleep(0.5)  # a bounded look again for evidence, not a synchronization
                    c = handshake(link.sock)
                    parked = named_tab(c.req({"cmd": "list-workspaces"}), "remote-host-matrix", "shell")
                    c.close()
                late = (f"; shell tab named {mono() - waited:.1f}s later" if parked is not None
                        else "; shell tab still unnamed 15s later")
                parked = None
            sb = ""
            if parked is not None and parked.get("surface") is not None:
                t1.surface = parked["surface"]
                sb = t1.scrollback()
            c = handshake(link.sock)
            surface = find_surface(c, t1.terminal_id)
            c.close()
            lines_ok = f"rsm-line-{LINES}\n" in sb
            restored = "session restored" in sb
            how = "parked, woken by a read" if parked is not None and parked.get("terminal_id") is None else "respawned"
            ok = state.get("state") == "connected" and after_ws.get("names") == before_ws.get("names") and lines_ok
            res.add("PASS" if ok else "FAIL", "host-reboot",
                    f"ssh back {back:.0f}s, link {state.get('state')} {dt:.0f}s after reboot after {starts} client start(s); before {before_ws}; after {after_ws}; "
                    f"shell tab {'not found' if parked is None else how}; same terminal id {surface is not None}; "
                    f"scrollback {'kept' if lines_ok else 'LOST'}; restored line {restored}{late}")
        except Exception as e:
            res.add("FAIL", "host-reboot", str(e)[:300])
    else:
        res.add("SKIP", "host-reboot", "needs --reboot (a disposable host)")

    # 9. The agent daemon (cmux-tui acp) on the host, isolated in the scratch folder.
    acp_env = f'ACPMUX_HOME="{scratch}/acpmux"'
    code, out = host.sh(f'{acp_env} "{rb_sh}" acp daemon start >/dev/null 2>&1; {acp_env} "{rb_sh}" acp daemon status --json 2>&1', timeout=120)
    res.add("PASS" if code == 0 and '"' in out else "FAIL", "acp-daemon", f"status exit {code}: {out.strip()[:200]!r}")

    if args.doctor:
        doctor(args, host, res)
    else:
        res.add("SKIP", "enroll+doctor", "needs --doctor (installs a user service on the host)")

    link.stop()
    report_leaks(res, link)


def report_leaks(res: Results, link: Link):
    """A killed client (an app crash) must not leave its ssh running on the client machine."""
    leaked = sorted(set(link.leaked))
    ended = link.end_leaked()
    res.add("FAIL" if leaked else "PASS", "no-ssh-left-after-kill",
            f"ssh processes alive after their client was killed: {leaked or 'none'}" + (f"; ended {ended}" if ended else ""))


def doctor(args, host: Host, res: Results):
    name = f"matrix-{args.session}"
    home = Path(args.workdir) / "acpmux-client"
    home.mkdir(mode=0o700, exist_ok=True)
    env = dict(os.environ, ACPMUX_HOME=str(home))
    for verb, extra in (("enroll", ["--name", name, "--accept-new-host-key"]), ("doctor", [])):
        target = host.dest if verb == "enroll" else name
        done = subprocess.run([args.client_bin, "acp", "host", verb, target, *extra, "--json"], capture_output=True,
                              text=True, timeout=900, env=env)
        report = next((json.loads(ln)["report"] for ln in reversed(done.stdout.splitlines()) if ln.startswith('{"report"')), None)
        steps = {s.get("step"): s.get("state") for s in (report or {}).get("steps", [])}
        bad = {k: v for k, v in steps.items() if v not in ("ok", "fixed", "skip", "warn")}
        fails = [f"{s.get('step')}: {str(s.get('detail'))[:120]}" for s in (report or {}).get("steps", []) if s.get("state") == "fail"]
        res.add("PASS" if report and report.get("ok") and not bad else "FAIL", f"acp-host-{verb}",
                f"exit {done.returncode}; steps {steps}; {fails or (done.stderr.strip()[-200:] if not report else '')}")


# ---------------------------------------------------------------- the Windows host: link failure, then native host checks

def windows_matrix(args, host: Host, res: Results, workdir: Path):
    link = Link(args, host, workdir)
    t0 = mono()
    link.start(install=True)
    try:
        state = link.await_ready(120)
    except Exception as e:
        state = {"state": "error", "reason": str(e)}
    res.add("PASS" if state.get("state") == "connected" else "FAIL", "connect+install",
            f"after {mono() - t0:.1f}s: {state.get('state')}: {str(state.get('reason'))[:120]} | {link.log_tail()[-300:]}")
    link.stop()
    if state.get("state") == "connected":
        return  # a working link: the POSIX path would apply; not reached today
    if args.doctor:
        doctor(args, host, res)
    if not args.windows_binary:
        res.add("SKIP", "native-host-checks", "needs --windows-binary")
        res.add("SKIP", "chat-*", "no SSH link to a Windows host, so no agent tab of the host's registry over the link")
        return
    root = f"$env:LOCALAPPDATA\\cmuxnp-matrix-{args.session}"
    exe = f"{root}\\bin\\cmux-tui.exe"
    s = args.session
    code, out = host.ps(f"New-Item -ItemType Directory -Force \"{root}\\bin\",\"{root}\\folder-a\",\"{root}\\acpmux\" | Out-Null; "
                        f"Write-Output \"$env:LOCALAPPDATA\"")
    local_appdata = out.strip().splitlines()[-1]
    rel = f"AppData/Local/cmuxnp-matrix-{s}"
    host.put(Path(args.windows_binary), f"{rel}/bin/cmux-tui.exe")
    for helper in ("cmux-tui-host", "cmux-tui-hook"):  # the per-terminal host and hook helpers, when beside it
        found = sorted(Path(args.windows_binary).parent.glob(f"{helper}*.exe"))
        if found:
            host.put(found[0], f"{rel}/bin/{helper}.exe")
    host.put(DEVSERVER, f"{rel}/devserver.py")
    folder = f"{local_appdata}\\cmuxnp-matrix-{s}\\folder-a"
    code, out = host.ps(f"& \"{exe}\" --version")
    res.add("PASS" if code == 0 else "FAIL", "native-install", f"uploaded to %LOCALAPPDATA%: {out.strip()[:120]!r}")

    def raw(req: dict, timeout=60) -> dict:
        body = json.dumps(req).replace("'", "''")
        code, out = host.ps(f"& \"{exe}\" --session {s} --json raw command --request-json '{body}'", timeout)
        line = next((ln for ln in reversed(out.splitlines()) if ln.startswith("{")), "")
        try:
            m = json.loads(line)
        except ValueError:
            raise RuntimeError(f"{req['cmd']}: exit {code}: {out.strip()[-200:]}")
        if m.get("ok") is False or m.get("error"):
            raise RuntimeError(f"{req['cmd']}: {m}")
        return m.get("data", m)

    code, out = host.ps(f"& \"{exe}\" --session {s} daemon ensure; & \"{exe}\" --session {s} daemon status")
    pid0 = (re.search(r"pid\D+(\d+)", out) or [None, None])[1]
    # A new SSH session: the daemon started by the last one must still be there.
    code2, out2 = host.ps(f"& \"{exe}\" --session {s} daemon status")
    pid1 = (re.search(r"pid\D+(\d+)", out2) or [None, None])[1]
    res.add("PASS" if pid0 and pid0 == pid1 else "FAIL", "native-daemon-survives-ssh",
            f"ensure pid {pid0}; after the SSH session ended pid {pid1}; {out2.strip()[:120]!r}")

    key = str(uuid.uuid4())
    try:
        d = raw({"cmd": "create-terminal", "key": key, "create_workspace": True, "origin": "remote-host-matrix",
                 "mutation_id": f"shell-{key}", "cwd": folder, "cols": 120, "rows": 40,
                 "argv": ["cmd.exe", "/k", f"cd & for /L %i in (1,1,{LINES}) do @echo rsm-line-%i"]})
        surface, tid = d["surface"], d["terminal_id"]
        host.ps("Start-Sleep -Seconds 4")  # cmd prints its lines; a fixed bound for a one-shot CLI client
        sb = raw({"cmd": "copy", "surface": surface, "mode": "scrollback"}).get("text", "")
        res.add("PASS" if folder.lower() in sb.lower() else "FAIL", "native-terminal-in-folder",
                f"cwd {folder!r} {'seen' if folder.lower() in sb.lower() else 'missing'}; terminal {tid}")
    except Exception as e:
        res.add("FAIL", "native-terminal-in-folder", str(e)[:300])
        return
    py = args.host_python
    try:
        d2 = raw({"cmd": "create-terminal", "key": key, "origin": "remote-host-matrix", "mutation_id": f"dev-{key}",
                  "cwd": folder, "cols": 120, "rows": 40, "argv": [py, f"{local_appdata}\\cmuxnp-matrix-{s}\\devserver.py"]})
        host.ps("Start-Sleep -Seconds 3")
        ports = raw({"cmd": "terminal-ports", "surface": d2["surface"]})
        text = raw({"cmd": "copy", "surface": d2["surface"], "mode": "scrollback"}).get("text", "")
        want = re.search(r"127\.0\.0\.1:(\d+)", text)
        got = [x.get("port") for x in ports.get("listeners", [])]
        res.add("PASS" if want and int(want.group(1)) in got else "FAIL", "native-terminal-ports",
                f"server printed {want.group(1) if want else None}; reported {got}")
    except Exception as e:
        res.add("FAIL", "native-terminal-ports", str(e)[:300])
    try:
        code, out = host.ps(f"& \"{exe}\" --session {s} daemon restart 2>&1", timeout=180)
        surface2 = None
        tree = raw({"cmd": "list-workspaces"})
        for line in json.dumps(tree).split("{"):
            if tid in line:
                m = re.search(r'"surface": (\d+)', line)
                surface2 = int(m.group(1)) if m else surface2
        sb = raw({"cmd": "copy", "surface": surface2, "mode": "scrollback"}).get("text", "") if surface2 else ""
        kept = f"rsm-line-{LINES}" in sb
        res.add("PASS" if surface2 and kept else "FAIL", "native-daemon-restart",
                f"restart exit {code}; terminal {'kept' if surface2 else 'GONE'}; scrollback {'kept' if kept else 'LOST'}; {out.strip()[-160:]!r}")
    except Exception as e:
        res.add("FAIL", "native-daemon-restart", str(e)[:300])
    code, out = host.ps(f"$env:ACPMUX_HOME='{root}\\acpmux'; & \"{exe}\" acp daemon start *> $null; & \"{exe}\" acp daemon status --json 2>&1")
    res.add("PASS" if code == 0 else "FAIL", "native-acp-daemon", f"status exit {code}: {out.strip()[:200]!r}")
    res.add("SKIP", "forward-*", "no SSH link to a Windows host (remote-link is Unix-only), so no loopback forward")
    res.add("SKIP", "chat-*", "no SSH link to a Windows host, so no agent tab of the host's registry over the link")


def cleanup(args, host: Host):
    if host.os == "windows":
        root = f"$env:LOCALAPPDATA\\cmuxnp-matrix-{args.session}"
        exe = f"{root}\\bin\\cmux-tui.exe"
        host.ps(f"if (Test-Path \"{exe}\") {{ $env:ACPMUX_HOME='{root}\\acpmux'; & \"{exe}\" acp daemon shutdown --end-agents *> $null; "
                f"& \"{exe}\" --session {args.session} daemon stop --end-terminals --force *> $null }}; "
                f"Remove-Item -Recurse -Force \"{root}\" -ErrorAction SilentlyContinue")
        return
    rb = args.remote_binary or "$HOME/.local/bin/cmux-tui"
    rb = rb.replace("~/", "$HOME/", 1) if rb.startswith("~/") else rb
    sc = args.host_scratch
    chat_restore(args, host, rb)
    sock = f" --socket {shlex.quote(args.daemon_socket)}" if getattr(args, "daemon_socket", None) else ""
    state = f" --state-dir {shlex.quote(args.remote_state_dir)}" if args.remote_state_dir else ""
    host.sh(f'ACPMUX_HOME="{sc}/acpmux" "{rb}" acp daemon shutdown --end-agents >/dev/null 2>&1; '
            f'"{rb}" --session {shlex.quote(args.session)}{sock} daemon stop --end-terminals --force >/dev/null 2>&1; '
            f'"{rb}" remote-stop --session {shlex.quote(args.session)}{state} >/dev/null 2>&1; '
            f'case "{sc}" in *cmuxnp-matrix-*) rm -rf "{sc}" ;; esac')


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[1], formatter_class=argparse.RawDescriptionHelpFormatter, epilog=__doc__)
    ap.add_argument("--dest", default=os.environ.get("CMUX_MATRIX_DEST"))
    ap.add_argument("--client-bin", default=os.environ.get("CMUX_MATRIX_CLIENT_BIN") or shutil.which("cmux-tui") or "cmux-tui")
    ap.add_argument("--session", default=f"cmuxnp-matrix-{secrets.token_hex(3)}")
    ap.add_argument("--ssh-binary", default="ssh")
    ap.add_argument("--ssh-arg", action="append", default=[])
    ap.add_argument("--remote-binary", help="install path on the host (default: the CLI's, ~/.local/bin/cmux-tui)")
    ap.add_argument("--remote-state-dir")
    ap.add_argument("--host-scratch", help="POSIX scratch folder on the host (default $HOME/.cmuxnp-matrix-<session>)")
    ap.add_argument("--host-python", default=None, help="python on the host for the dev server (python3; python.exe on Windows)")
    ap.add_argument("--cut", choices=["auto", "iptables", "ssh-wrapper", "none"], default="auto")
    ap.add_argument("--cut-seconds", type=int, nargs="+", default=[60, 600])
    ap.add_argument("--update-binary", help="another cmux-tui build for the host, to replace the installed one mid-run")
    ap.add_argument("--reboot", action="store_true", help="reboot the host (passwordless sudo; disposable hosts only)")
    ap.add_argument("--offline-seconds", type=int, default=30)
    ap.add_argument("--doctor", action="store_true")
    ap.add_argument("--no-chat", dest="chat", action="store_false",
                    help="skip the chat lane (it writes a fake-agent harness into the host's ~/.acpmux, restored after)")
    ap.add_argument("--fake-agent", default=str(FAKE_AGENT), help="the repo's fake ACP agent (cmux-tui/crates/acpmux/tests/fake_agent.py)")
    ap.add_argument("--chat-only", action="store_true", help="connect, terminal, forward and the chat lane; no recovery rows")
    ap.add_argument("--windows-binary")
    ap.add_argument("--keep", action="store_true")
    ap.add_argument("--json")
    args = ap.parse_args()
    if not args.dest:
        ap.error("--dest or CMUX_MATRIX_DEST is required")
    args.host_scratch = args.host_scratch or f"$HOME/.cmuxnp-matrix-{args.session}"
    if "cmuxnp-matrix-" not in args.host_scratch:
        ap.error("--host-scratch must contain 'cmuxnp-matrix-' (cleanup removes it)")
    args.workdir = tempfile.mkdtemp(prefix="cmuxnp-matrix-")
    workdir = Path(args.workdir)
    os.chmod(workdir, 0o700)
    host = Host(args)
    uname = host.detect()
    args.host_python = args.host_python or ("python.exe" if host.os == "windows" else "python3")
    res = Results(f"{host.os}-{host.arch}".lower())
    res.add("PASS", "host", f"{uname!r}; session {args.session}; client {sys.platform}")
    try:
        (windows_matrix if host.os == "windows" else posix_matrix)(args, host, res, workdir)
    finally:
        if not args.keep:
            cleanup(args, host)
    if args.json:
        Path(args.json).write_text(json.dumps({"os": res.host_os, "rows": res.rows, "metrics": res.metrics}, indent=2))
    return 1 if any(r["status"] == "FAIL" for r in res.rows) else 0


if __name__ == "__main__":
    raise SystemExit(main())
