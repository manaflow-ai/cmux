#!/usr/bin/env python3
"""Time from an acpmux daemon start to its first agent's answered turn, idle and under CPU load.

acpmux-spawn-gate-bench.py --acpmux BIN [--label L] [--reps N] [--load-factor F]

Each rep: an isolated home (as scripts/ci/acpmux_soak.py makes one: a small stdio ACP agent as the
harness), `daemon start`, then at once `new -d ... hello` for 4 chats at the same time; it records the
seconds from the start's exec to each `new` answering, and the daemon's startup phases
(`gauges.phases` of `daemon status`). Then the daemon stops and starts again in the same home (a
restart, with login-env.json written) and the same is measured. "load" runs F x cores `yes` processes
for the whole of that pass, killed at its end. One JSON line per sample on stdout.
"""
import argparse, json, os, subprocess, sys, tempfile, time, threading, shutil
from pathlib import Path

AGENT = r'''
import json, sys
def send(o):
    sys.stdout.write(json.dumps(o) + "\n"); sys.stdout.flush()
n = 0
for line in sys.stdin:
    try: m = json.loads(line)
    except Exception: continue
    rid, meth = m.get("id"), m.get("method")
    if meth == "initialize":
        send({"jsonrpc": "2.0", "id": rid, "result": {"protocolVersion": 1, "agentInfo": {"name": "bench", "version": "0"}, "agentCapabilities": {}}})
    elif meth == "session/new":
        n += 1; send({"jsonrpc": "2.0", "id": rid, "result": {"sessionId": "bench-%d" % n}})
    elif meth == "session/prompt":
        sid = m["params"]["sessionId"]
        send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "ok"}}}})
        send({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "end_turn"}})
    elif rid is not None:
        send({"jsonrpc": "2.0", "id": rid, "result": {}})
'''


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--acpmux", required=True)
    ap.add_argument("--label", default="")
    ap.add_argument("--reps", type=int, default=3)
    ap.add_argument("--chats", type=int, default=4)
    ap.add_argument("--load-factor", type=float, default=2.0)
    a = ap.parse_args()
    cores = os.cpu_count() or 4
    for mode in ("idle", "load"):
        hogs = []
        if mode == "load":
            n = max(1, int(cores * a.load_factor))
            hogs = [subprocess.Popen(["yes"], stdout=subprocess.DEVNULL) for _ in range(n)]
            time.sleep(5)
        try:
            for rep in range(a.reps):
                run(a, mode, rep, cores)
        finally:
            for h in hogs:
                h.kill()
            for h in hogs:
                h.wait()


def find(v, key):
    """The first value under `key` anywhere in a JSON value."""
    if isinstance(v, dict):
        if key in v:
            return v[key]
        v = list(v.values())
    if isinstance(v, list):
        for x in v:
            got = find(x, key)
            if got is not None:
                return got
    return None


def run(a, mode, rep, cores):
    root = Path(tempfile.mkdtemp(prefix="spawnbench-"))
    home = root / "acpmux"
    for d in (home, root / "home", root / "xdg", root / "proj"):
        d.mkdir(parents=True, exist_ok=True)
    agent = root / "agent.py"
    agent.write_text(AGENT)
    (home / "config.json").write_text(json.dumps({
        "harnesses": {"bench": {"argv": [sys.executable, "-I", str(agent)]}}, "store": {"mode": "local"}}))
    env = {k: v for k, v in os.environ.items() if not k.startswith(("ACPMUX_", "CMUX_"))}
    env.update(ACPMUX_HOME=str(home), ACPMUX_SOCKET=str(home / "acpmux.sock"),
               HOME=str(root / "home"), XDG_CONFIG_HOME=str(root / "xdg"))

    def cli(*args, seconds=120):
        p = subprocess.run([a.acpmux, *args], env=env, cwd=root / "proj", capture_output=True, text=True,
                           errors="replace", timeout=seconds, stdin=subprocess.DEVNULL)
        return p

    try:
        for start in ("first", "restart"):
            t0 = time.monotonic()
            cli("daemon", "start", seconds=120)
            started = time.monotonic() - t0
            ends = {}

            def new(i):
                p = cli("new", "-d", "-n", f"b{start}{i}", "-m", "bench", "--no-parent", "--quiet",
                        "--timeout", "120", "hello", seconds=150)
                ends[i] = (round(time.monotonic() - t0, 2), p.returncode)

            ts = [threading.Thread(target=new, args=(i,)) for i in range(a.chats)]
            for t in ts: t.start()
            for t in ts: t.join()
            st = cli("--json", "daemon", "status", seconds=60)
            phases = None
            try:
                phases = find(json.loads(st.stdout), "phases")
            except Exception:
                pass
            loadavg = os.getloadavg()
            print(json.dumps({"label": a.label, "mode": mode, "rep": rep, "start": start, "cores": cores,
                              "load1": round(loadavg[0], 1), "daemon_start_s": round(started, 2),
                              "first_turn_s": sorted(v[0] for v in ends.values()),
                              "rcs": sorted(v[1] for v in ends.values()), "phases": phases}), flush=True)
            cli("daemon", "stop", seconds=60)
            time.sleep(1)
        log = home / "daemon.log"
        if log.exists():
            for line in log.read_text(errors="replace").splitlines():
                if any(k in line for k in ("login", "agents may", "catalog", "startup complete")):
                    print(f"# {a.label} {mode} {rep} {line[:220]}", file=sys.stderr)
    finally:
        shutil.rmtree(root, ignore_errors=True)


if __name__ == "__main__":
    main()
