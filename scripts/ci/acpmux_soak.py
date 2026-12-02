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
                 [--load SECONDS] [--call-seconds S] [--budget SECONDS]

Exit 0 pass; 1 a hang, a stall, or a daemon that does not start again over its chats (report.json
in --out names each call and the stall files, which are copied there); 3 could not run: no binary,
the first start never answered, the chats could not be made (a CLI that changed under the soak
tests nothing, so it never passes), the BUDGET ran out first, or the script itself failed. A
publish gate treats 1 as a failure and 3 as a warning (scripts/ci/nightly-steps/launch-smoke-gate.sh).
Whatever the outcome, the daemon and agents the soak started are killed when it ends.
"""
from __future__ import annotations

import argparse
import json
import os
import random
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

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


class Soak:
    def __init__(self, acpmux: str, root: Path, call_seconds: float, budget: float = 600) -> None:
        self.bin = acpmux
        self.deadline = time.monotonic() + budget
        self.root = root
        self.home = root / "acpmux"
        self.call_seconds = call_seconds
        self.hangs: list[dict] = []
        self.calls = 0
        self.failures: dict[str, list[str]] = {}
        self.lock = threading.Lock()
        for d in (self.home, root / "home", root / "xdg", root / "proj"):
            d.mkdir(parents=True, exist_ok=True)
        agent = root / "soak_agent.py"
        agent.write_text(AGENT)
        (self.home / "config.json").write_text(json.dumps({
            "harnesses": {"soak": {"argv": [sys.executable, "-I", str(agent)]}},
            "store": {"mode": "local"},
        }))
        env = {k: v for k, v in os.environ.items() if not k.startswith(("ACPMUX_", "CMUX_"))}
        env.update(ACPMUX_HOME=str(self.home), ACPMUX_SOCKET=str(self.home / "acpmux.sock"),
                   HOME=str(root / "home"), XDG_CONFIG_HOME=str(root / "xdg"))
        self.env = env

    def cli(self, *args: str, seconds: float | None = None) -> subprocess.CompletedProcess | None:
        started = time.monotonic()
        try:
            done = subprocess.run([self.bin, *args], env=self.env, cwd=self.root / "proj", capture_output=True,
                                  text=True, timeout=seconds or self.call_seconds, stdin=subprocess.DEVNULL)
        except subprocess.TimeoutExpired:
            with self.lock:
                self.hangs.append({"call": " ".join(args)[:200], "seconds": round(time.monotonic() - started, 1),
                                   "at": time.strftime("%H:%M:%S")})
            return None
        with self.lock:
            self.calls += 1
            if done.returncode not in (0, 2, 3):
                self.failures.setdefault(args[0], []).append((done.stderr or done.stdout).strip()[-300:])
        return done

    def stalls(self) -> list[Path]:
        d = self.home / "stalls"
        return sorted(d.iterdir()) if d.is_dir() else []

    def reap(self) -> list[int]:
        """Kills what the soak started and a stop left running: a wedged daemon answers no `daemon stop`
        (NIGHTLY 4614691423701's kept running after every soak of it), and its agent hosts outlive it.
        Only this soak's: the daemon its own home's pid file names, the stub agents run from its root, and
        their agent hosts."""
        killed = []
        try:
            daemon = int((self.home / "daemon.pid").read_text().strip())
        except (OSError, ValueError):
            daemon = None
        try:
            rows = subprocess.run(["ps", "-Ao", "pid=,ppid=,command="], capture_output=True, text=True,
                                  timeout=30).stdout.splitlines()
        except (OSError, subprocess.TimeoutExpired):
            rows = []
        procs = {}
        for row in rows:
            parts = row.split(None, 2)
            if len(parts) == 3 and parts[0].isdigit() and parts[1].isdigit():
                procs[int(parts[0])] = (int(parts[1]), parts[2])
        mine = {pid for pid, (_, cmd) in procs.items() if str(self.root) in cmd}
        mine |= {procs[pid][0] for pid in list(mine) if "__agent-host" in procs.get(procs[pid][0], (0, ""))[1]}
        if daemon in procs and "daemon run" in procs[daemon][1] and self.bin in procs[daemon][1]:
            mine.add(daemon)
        mine.discard(os.getpid())
        for pid in sorted(mine):
            try:
                os.kill(pid, signal.SIGKILL)
                killed.append(pid)
            except OSError:
                pass
        return killed

    def late(self) -> bool:
        return time.monotonic() > self.deadline

    def start(self) -> bool:
        """`daemon start`, then its status: `daemon start` gives up after 8 s, and a first exec on a loaded Mac
        can take longer while the daemon it spawned keeps starting. A start's slowness is no hang."""
        before = len(self.hangs)
        up = self.cli("daemon", "start", seconds=90)
        for _ in range(6):
            if (up is not None and up.returncode == 0) or self.late():
                break
            up = self.cli("daemon", "status", seconds=20)
        with self.lock:
            del self.hangs[before:]
        self.last_start = up
        return up is not None and up.returncode == 0

    def at_once(self, calls: list[tuple[str, ...]],
                seconds: float | None = None) -> list[subprocess.CompletedProcess | None]:
        done: list[subprocess.CompletedProcess | None] = [None] * len(calls)

        def one(i: int, call: tuple[str, ...]) -> None:
            done[i] = self.cli(*call, seconds=seconds)

        threads = [threading.Thread(target=one, args=(i, c)) for i, c in enumerate(calls)]
        for t in threads:
            t.start()
        for t in threads:
            t.join()
        return done


def soak(acpmux: str, out: Path, chats: int, rounds: int, load: float, call_seconds: float,
         budget: float = 600) -> int:
    root = Path(tempfile.mkdtemp(prefix="acpmux-soak-"))
    s = Soak(acpmux, root, call_seconds, budget)
    report: dict = {"acpmux": acpmux, "chats": chats, "rounds": [], "verdict": None}
    names = [f"soak{i}" for i in range(chats)]
    try:
        version = s.cli("--version", seconds=30)
        report["version"] = version.stdout.strip() if version else None
        s.hangs.clear()
        if not s.start():
            started = s.last_start
            report.update(verdict="cannot-run", reason="the daemon did not start: " +
                          ((started.stderr or started.stdout).strip()[-300:] if started else "no answer in 90 s"))
            return 3
        # Chats with history: each answered once, and another agent's message in its inbox. A chat that
        # could not be made, or a note that did not go in, leaves nothing to soak: could not run.
        made = s.at_once([("new", "-d", "-n", n, "-m", "soak", "--no-parent", "--quiet", "--timeout", "60",
                           "hello") for n in names], seconds=90)
        noted = s.at_once([("send", "--no-wait", "--from", "soak-sender", "--class", "fyi", n,
                            "a note for later") for n in names], seconds=90)
        if not (s.hangs or s.stalls()) and not all(d is not None and d.returncode == 0
                                                   for d in made + noted):
            bad = next(d for d in made + noted if d is None or d.returncode != 0)
            report.update(verdict="cannot-run", reason="the soak's chats could not be made: " +
                          (bad.stderr or bad.stdout).strip()[-300:])
            return 3
        for r in range(rounds):
            if s.hangs or s.stalls():
                break
            if s.late():
                report.update(verdict="cannot-run", reason=f"the {budget:.0f} s budget ran out at round {r}")
                return 3
            s.cli("daemon", "stop", seconds=90)
            if not s.start():
                if s.late():
                    # Its status retries were cut by the budget, not answered "down": no verdict.
                    report.update(verdict="cannot-run",
                                  reason=f"the {budget:.0f} s budget ran out restarting at round {r}")
                    return 3
                report.update(restart_failed=r)
                break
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
            deadline = min(time.monotonic() + load, s.deadline)
            while time.monotonic() < deadline and not s.hangs and not s.stalls():
                stop.wait(1)
            stop.set()
            for t in threads:
                t.join(call_seconds + 5)
        stalls = s.stalls()
        report.update(calls=s.calls, hangs=s.hangs[:20], failures={k: v[:3] for k, v in s.failures.items()},
                      stall_files=[p.name for p in stalls])
        log = s.home / "daemon.log"
        if log.exists():
            plain = re.sub(r"\x1b\[[0-9;]*m", "", log.read_text(errors="replace"))
            report["stall_log"] = [l for l in plain.splitlines() if "runtime has run no task" in l][-5:]
        out.mkdir(parents=True, exist_ok=True)
        for p in stalls:
            shutil.copy(p, out / p.name)
        if log.exists():
            shutil.copy(log, out / "daemon.log")
        failed = bool(s.hangs or stalls or "restart_failed" in report)
        report["verdict"] = ("stall" if s.hangs or stalls else "no-restart") if failed else "pass"
        return 1 if failed else 0
    finally:
        s.cli("daemon", "stop", "--end-agents", seconds=60)
        report["reaped"] = s.reap()
        try:
            out.mkdir(parents=True, exist_ok=True)
            (out / "report.json").write_text(json.dumps(report, indent=1))
        except OSError as e:
            print(f"acpmux-soak: cannot write {out}/report.json: {e}", file=sys.stderr)
        print(json.dumps({k: report.get(k) for k in ("verdict", "version", "calls", "hangs", "stall_files",
                                                     "stall_log", "reason", "reaped")}, indent=1))
        shutil.rmtree(root, ignore_errors=True)


def bundled(app: Path) -> Path:
    return app / "Contents/Resources/bin/acpmux"


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    src = ap.add_mutually_exclusive_group(required=True)
    src.add_argument("--app")
    src.add_argument("--dmg")
    src.add_argument("--acpmux")
    ap.add_argument("--out", default="acpmux-soak")
    ap.add_argument("--chats", type=int, default=8)
    ap.add_argument("--rounds", type=int, default=3)
    ap.add_argument("--load", type=float, default=30)
    ap.add_argument("--call-seconds", type=float, default=20)
    ap.add_argument("--budget", type=float, default=480,
                    help="the soak's whole run, past which it could not run (exit 3)")
    a = ap.parse_args()
    out = Path(a.out)
    if a.acpmux or a.app:
        binary = Path(a.acpmux) if a.acpmux else bundled(Path(a.app))
        if not binary.exists():
            print(f"acpmux-soak: no acpmux at {binary}", file=sys.stderr)
            return 3
        return soak(str(binary), out, a.chats, a.rounds, a.load, a.call_seconds, a.budget)
    mount = Path(tempfile.mkdtemp(prefix="acpmux-soak-dmg-"))
    copy = Path(tempfile.mkdtemp(prefix="acpmux-soak-app-"))
    try:
        attach = subprocess.run(["hdiutil", "attach", "-nobrowse", "-readonly", "-mountpoint", str(mount), a.dmg],
                                capture_output=True, text=True, timeout=180)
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
        detach(mount)
        return soak(str(bin_dir / "acpmux"), out, a.chats, a.rounds, a.load, a.call_seconds, a.budget)
    finally:
        detach(mount, "-force")
        shutil.rmtree(copy, ignore_errors=True)
        shutil.rmtree(mount, ignore_errors=True)


def detach(mount: Path, *flags: str) -> None:
    try:
        subprocess.run(["hdiutil", "detach", *flags, str(mount)], capture_output=True, timeout=60)
    except (OSError, subprocess.TimeoutExpired):
        pass


def run() -> int:
    """main, where a failure of the soak itself could not run (3): a gate holds a build only for its daemon."""
    try:
        return main()
    except SystemExit:
        raise
    except BaseException as e:  # noqa: BLE001 - any failure of the script is "could not run"
        print(f"acpmux-soak: could not run: {type(e).__name__}: {e}", file=sys.stderr)
        return 3


if __name__ == "__main__":
    sys.exit(run())
