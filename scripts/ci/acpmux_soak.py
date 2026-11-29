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
"""
from __future__ import annotations

import argparse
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
    def __init__(self, acpmux: str, root: Path, call_seconds: float) -> None:
        self.bin = acpmux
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

    def at_once(self, calls: list[tuple[str, ...]]) -> None:
        threads = [threading.Thread(target=self.cli, args=c) for c in calls]
        for t in threads:
            t.start()
        for t in threads:
            t.join()


def soak(acpmux: str, out: Path, chats: int, rounds: int, load: float, call_seconds: float) -> int:
    root = Path(tempfile.mkdtemp(prefix="acpmux-soak-"))
    s = Soak(acpmux, root, call_seconds)
    report: dict = {"acpmux": acpmux, "chats": chats, "rounds": [], "verdict": None}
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
        # Chats with history: each answered once, and another agent's message in its inbox.
        s.at_once([("new", "-d", "-n", n, "-m", "soak", "--no-parent", "--quiet", "--timeout", "60", "hello")
                   for n in names])
        s.at_once([("send", "--no-wait", "--from", "soak-sender", "--class", "fyi", n, "a note for later")
                   for n in names])
        for r in range(rounds):
            s.cli("daemon", "stop", seconds=90)
            if s.cli("daemon", "start", seconds=90) is None:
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
            deadline = time.monotonic() + load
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
        failed = bool(s.hangs or stalls)
        report["verdict"] = "stall" if failed else "pass"
        return 1 if failed else 0
    finally:
        s.cli("daemon", "stop", "--end-agents", seconds=60)
        out.mkdir(parents=True, exist_ok=True)
        (out / "report.json").write_text(json.dumps(report, indent=1))
        print(json.dumps({k: report.get(k) for k in ("verdict", "version", "calls", "hangs", "stall_files",
                                                     "stall_log", "reason")}, indent=1))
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
    a = ap.parse_args()
    out = Path(a.out)
    if a.acpmux or a.app:
        binary = Path(a.acpmux) if a.acpmux else bundled(Path(a.app))
        if not binary.exists():
            print(f"acpmux-soak: no acpmux at {binary}", file=sys.stderr)
            return 3
        return soak(str(binary), out, a.chats, a.rounds, a.load, a.call_seconds)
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
