#!/usr/bin/env python3
"""handoff-gap-path8 (RFD 0082 path 8): the gap a client sees while scripts/cmux-next/rust-live.py swaps the
acpmux daemon (`acpmux daemon restart`, the step swap_acpmux runs). A client keeps one connection and asks the
cheap `_acpmux/status` read every 10 ms, redialing at once on a refused connect, a closed socket or a read
unanswered for 2 s (each counts one failed request), as the handoff_gap harness in
cmux-tui/crates/acpmux/tests/durable_agents/handoff_gap.rs does. A swap's gap is the time from the last
answer of the old daemon (told apart by the pid in the answer) to the first answer of the new one.

    handoff-gap-path8.py --acpmux PATH [--swaps 10]

Prints `handoff-gap-path8: p95_ms=... failed=...` and one JSON line with p50/p95/max. Asserts nothing: this is
the baseline the take-over fix is measured against.
"""
import argparse
import json
import os
import socket
import subprocess
import sys
import tempfile
import threading
import time
sys.path.append(os.path.join(os.path.dirname(os.path.abspath(__file__)), '.'))
try:
    from safe_log import safe_print  # noqa: E402  (a line in a cleanup path never skips the kill)
except ImportError:  # a copy of this script outside scripts/: the same helper (scripts/cmux-next/safe_log.py)
    def safe_print(*args, **kwargs):
        try:
            print(*args, **kwargs)
        except (BrokenPipeError, OSError, ValueError):
            pass

PROBE_EVERY = 0.010
READ_BOUND = 2.0


def status_pid(conn: socket.socket, buf: bytearray, n: int):
    conn.sendall((json.dumps({"jsonrpc": "2.0", "id": n, "method": "_acpmux/status", "params": {}}) + "\n").encode())
    deadline = time.monotonic() + READ_BOUND
    while True:
        while b"\n" in buf:
            line, _, rest = bytes(buf).partition(b"\n")
            buf[:] = rest
            try:
                msg = json.loads(line)
            except ValueError:
                continue
            if msg.get("id") == n:
                return msg.get("result", {}).get("pid")
        left = deadline - time.monotonic()
        if left <= 0:
            return None
        conn.settimeout(left)
        chunk = conn.recv(65536)
        if not chunk:
            return None
        buf.extend(chunk)


class Probe(threading.Thread):
    def __init__(self, sock: str):
        super().__init__(daemon=True)
        self.sock, self.stop, self.failed, self.answers, self.fails = sock, threading.Event(), 0, [], []
        self.kinds: dict[str, int] = {}

    def run(self):
        conn, buf, n = None, bytearray(), 0
        while not self.stop.is_set():
            pid = None
            try:
                if conn is None:
                    conn = socket.socket(socket.AF_UNIX)
                    conn.settimeout(READ_BOUND)
                    conn.connect(self.sock)
                    buf = bytearray()
                n += 1
                pid = status_pid(conn, buf, n)
                kind = "no-answer"
            except ConnectionRefusedError:
                pid, kind = None, "refused"
            except FileNotFoundError:
                pid, kind = None, "no-socket"
            except socket.timeout:
                pid, kind = None, "timeout"
            except OSError as e:
                pid, kind = None, type(e).__name__
            if pid is None:
                self.failed += 1
                self.fails.append(time.monotonic())
                self.kinds[kind] = self.kinds.get(kind, 0) + 1
                if conn:
                    conn.close()
                conn = None
            else:
                self.answers.append((time.monotonic(), pid))
            time.sleep(PROBE_EVERY)


def pct(xs, p):
    return xs[max(0, min(len(xs) - 1, -(-len(xs) * p // 100) - 1))]


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--acpmux", required=True)
    ap.add_argument("--swaps", type=int, default=10)
    ap.add_argument("--start", choices=("run", "start"), default="run",
                    help="run: `daemon run` as this script's child; start: `daemon start`, detached as owners start it")
    a = ap.parse_args()
    home = tempfile.mkdtemp(prefix="hgap8-")
    sock = os.path.join(home, "s")
    env = dict(os.environ, ACPMUX_HOME=home, ACPMUX_SOCKET=sock)
    if a.start == "start":
        subprocess.run([a.acpmux, "daemon", "start"], env=env, capture_output=True, timeout=60)
        daemon = None
    else:
        daemon = subprocess.Popen([a.acpmux, "daemon", "run"], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        # Reap it the moment it exits, as a supervisor does: an unreaped child stays a zombie that
        # answers kill(pid, 0), and the next daemon's start then waits its whole START_BUDGET (8 s)
        # for an owner that is gone (run 48066012058: the first swap of every `run` pass, 797 failed).
        threading.Thread(target=daemon.wait, daemon=True).start()
    try:
        for _ in range(300):
            if os.path.exists(sock):
                break
            time.sleep(0.05)
        probe = Probe(sock)
        probe.start()
        time.sleep(0.3)
        windows = []
        for i in range(a.swaps):
            t0 = time.monotonic()
            r = subprocess.run([a.acpmux, "daemon", "restart"], env=env, capture_output=True, text=True, timeout=60)
            if r.returncode != 0:
                safe_print(f"swap {i}: daemon restart failed: {(r.stderr or r.stdout).strip()[:200]}", file=sys.stderr)
            time.sleep(0.4)
            windows.append((t0, time.monotonic(), round((time.monotonic() - t0) * 1000)))
        probe.stop.set()
        probe.join()
        pids = []
        for _, pid in probe.answers:
            if not pids or pids[-1] != pid:
                pids.append(pid)
        gaps = []
        for old, new in zip(pids, pids[1:]):
            last_old = max(t for t, p in probe.answers if p == old)
            first_new = min(t for t, p in probe.answers if p == new and t >= last_old)
            gaps.append(round((first_new - last_old) * 1000))
        if not gaps:
            safe_print("handoff-gap-path8: no swap heard from both daemons", file=sys.stderr)
            return 1
        s = sorted(gaps)
        safe_print(f"handoff-gap-path8: p95_ms={pct(s, 95)} failed={probe.failed}")
        safe_print(json.dumps({"path": "acpmux-daemon-restart", "n": len(gaps), "p50_ms": pct(s, 50), "p95_ms": pct(s, 95),
                          "max_ms": s[-1], "failed_requests": probe.failed, "gaps_ms": gaps, "start": a.start,
                          "failed_per_swap": [sum(t0 <= t < t1 for t in probe.fails) for t0, t1, _ in windows],
                          "swap_ms": [ms for _, _, ms in windows],
                          "failed_kinds": probe.kinds, "home": home}))
        return 0
    finally:
        subprocess.run([a.acpmux, "daemon", "stop"], env=env, capture_output=True, timeout=30)
        if daemon:
            daemon.kill()


if __name__ == "__main__":
    sys.exit(main())
