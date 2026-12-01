#!/usr/bin/env python3
"""Overload duress bench (RFD 0205, Building row "Duress"): N chats hit by a capacity storm, then
one of three blows, and a count of the chats whose cut turn goes on by itself once capacity is back.

Leo, 2026-11-29: "we can't be letting important rfds like that take breaks unless I put in fleet
wide pauses, esp when this is stuff that materially improves the app".

The storm is the stand-in agent's (`tests/fake_agent.py`): while FAKE_CAPACITY_FILE exists every
prompt fails with a capacity error (the provider's 529, the pool gateway's 503 "no non-exhausted
accounts", the worker gateway's 502), so every chat's turn is cut and `hub/auto_resume.rs` schedules
its continuation (reason `capacity`). Then, per case, on a fresh daemon home each:

  pool       exhaust the pool: the storm alone, held --storm seconds, then cleared.
  daemon     kill a daemon: once every chat's continuation is scheduled, SIGKILL the daemon (its
             agent hosts live on, as in a crash or an update), start it again, clear the storm.
  hibernate  hibernate a VM: SIGSTOP every process of the home (daemon, hosts, agents) for
             --hibernate seconds, clear the storm while they sleep, SIGCONT; wall time moved on.

A chat counts as resumed when its cut prompt's turn ends `completed` (the turn itself or a
`~resume-N` continuation of it) within --deadline seconds of the storm clearing (of SIGCONT for
hibernate). One that did not is stranded. `resumed_pct` is resumed / N, per case.

Runs anywhere acpmux runs; touches only processes of the homes it makes under --root. The throwaway
host is the home: nothing here reads or signals the caller's own daemon.

  python3 scripts/measure/overload-duress-bench.py --bin ~/.local/bin/acpmux --n 20 --json out.json
"""

from __future__ import annotations

import argparse
import concurrent.futures as cf
import importlib.util
import json
import os
import shutil
import signal
import socket
import statistics
import subprocess
import tempfile
import time
from pathlib import Path

HERE = Path(__file__).resolve()
_spec = importlib.util.spec_from_file_location("fleet_recovery_bench", HERE.parent / "fleet-recovery-bench.py")
frb = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(frb)  # Rpc, Machine (home, start, pids, signals), all_events, sessions

METRIC = "overload.duress.resumed_pct"
CASES = ("pool", "daemon", "hibernate")


class StormMachine(frb.Machine):
    """A Machine whose agents fail every prompt with a capacity error while `storm` exists."""

    def __init__(self, *a, **k):
        super().__init__(*a, **k)
        self.storm = self.home / "storm"

    def env(self) -> dict:
        e = super().env()
        e["FAKE_CAPACITY_FILE"] = str(self.storm)
        return e

    def kill_daemon(self):
        os.kill(self.proc.pid, signal.SIGKILL)
        self.proc.wait(timeout=30)
        try:
            self.sock.unlink()
        except FileNotFoundError:
            pass


def send(m: frb.Machine, sid: str, pid: str, text: str):
    """A person's turn, as a client sends it; the answer (a failure in the storm) is not needed."""
    try:
        r = m.rpc(60)
        try:
            r.call("initialize", {"protocolVersion": 1, "clientInfo": {"name": "overload-duress-bench"}})
            r.call("session/prompt", {"sessionId": sid, "prompt": [{"type": "text", "text": text}],
                                      "_meta": {"acpmux": {"promptId": pid}}})
        finally:
            r.close()
    except (OSError, RuntimeError, EOFError, TimeoutError):
        pass


def events(m: frb.Machine, sid: str) -> list[dict]:
    try:
        return frb.all_events(m, sid)
    except (OSError, RuntimeError, EOFError, TimeoutError):
        return []


def scheduled(evs: list[dict], pid: str) -> bool:
    return any(e.get("kind") == "auto_resume_scheduled"
               and str((e.get("msg") or {}).get("promptId", "")).startswith(pid) for e in evs)


def completed(evs: list[dict], pid: str) -> bool:
    for e in evs:
        msg = e.get("msg") or {}
        if (e.get("kind") == "turn_result" and msg.get("status") == "completed"
                and str(msg.get("promptId", "")).startswith(pid)):
            return True
    return False


def run_case(case: str, a, binary: Path, root: Path) -> dict:
    m = StormMachine(root, case, binary, None)
    delays = [int(x) for x in a.delays.split(",")]
    m.write_config({"autoResumeDelaysMs": delays})
    m.start()
    out: dict = {"case": case, "n": a.n}
    try:
        work = root / f"work-{case}"

        def make(i: int) -> str:
            cwd = work / f"c{i:03d}"
            cwd.mkdir(parents=True)
            name = f"duress-{i:03d}"
            r = m.cli("run", "-m", "fake", "-n", name, "--cwd", str(cwd), f"turn 0 of chat {i}", timeout=180)
            if r.returncode != 0:
                raise RuntimeError(f"{name}: {r.stderr.strip()[-300:]}")
            return next(x["sessionId"] for x in frb.sessions(m) if x["name"] == name)

        with cf.ThreadPoolExecutor(16) as ex:
            sids = list(ex.map(make, range(a.n)))
        pids = {sid: f"duress-{case}-{i:03d}-{os.urandom(4).hex()}" for i, sid in enumerate(sids)}

        m.storm.write_text("storm\n")
        t_storm = time.monotonic()
        with cf.ThreadPoolExecutor(min(64, a.n)) as ex:
            for i, sid in enumerate(sids):
                ex.submit(send, m, sid, pids[sid], f"duress turn of chat {i}")
        # Every chat's cut turn has its continuation scheduled.
        deadline = time.monotonic() + 120
        waiting = set(sids)
        while waiting and time.monotonic() < deadline:
            waiting = {s for s in waiting if not scheduled(events(m, s), pids[s])}
            if waiting:
                time.sleep(0.5)
        out["scheduled"] = a.n - len(waiting)
        out["schedule_s"] = round(time.monotonic() - t_storm, 1)

        if case == "pool":
            time.sleep(max(0.0, a.storm - (time.monotonic() - t_storm)))
            m.storm.unlink()
        elif case == "daemon":
            m.kill_daemon()
            hosts_alive = sum(1 for p in m.pids() if p != m.proc.pid)
            out["hosts_alive_after_kill"] = hosts_alive
            m.start()
            m.storm.unlink()
        elif case == "hibernate":
            out["frozen"] = m.signal_all(signal.SIGSTOP)
            time.sleep(a.hibernate)
            m.storm.unlink()
            m.signal_all(signal.SIGCONT)
        t0 = time.monotonic()

        resumed_at: dict[str, float] = {}
        end = t0 + a.deadline
        while len(resumed_at) < a.n and time.monotonic() < end:
            for s in sids:
                if s not in resumed_at and completed(events(m, s), pids[s]):
                    resumed_at[s] = time.monotonic() - t0
            if len(resumed_at) < a.n:
                time.sleep(1.0)
        took = sorted(resumed_at.values())
        out.update(
            resumed=len(took), stranded=a.n - len(took),
            resumed_pct=round(100.0 * len(took) / a.n, 1),
            resume_p50_s=round(statistics.median(took), 1) if took else None,
            resume_max_s=round(took[-1], 1) if took else None,
            stranded_sessions=[s for s in sids if s not in resumed_at][:10],
        )
        return out
    finally:
        if a.keep:
            print(f"{case}: kept {m.home}")
        m.stop()


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--bin", default=shutil.which("acpmux") or "acpmux")
    ap.add_argument("--n", type=int, default=20, help="chats per case")
    ap.add_argument("--cases", default=",".join(CASES))
    ap.add_argument("--delays", default="1000,2000,4000,8000",
                    help="autoResumeDelaysMs for the homes; past the last a capacity wait keeps backing off")
    ap.add_argument("--storm", type=float, default=20.0, help="pool: seconds the storm lasts")
    ap.add_argument("--hibernate", type=float, default=20.0, help="hibernate: seconds the home sleeps")
    ap.add_argument("--deadline", type=float, default=120.0, help="seconds after the clear to give a chat")
    ap.add_argument("--root")
    ap.add_argument("--keep", action="store_true")
    ap.add_argument("--json")
    a = ap.parse_args()

    binary = Path(os.path.expanduser(a.bin)).resolve()
    (Path.home() / ".cache").mkdir(parents=True, exist_ok=True)
    root = Path(a.root) if a.root else Path(tempfile.mkdtemp(prefix="overload-duress-", dir=Path.home() / ".cache"))
    root.mkdir(parents=True, exist_ok=True)
    root.chmod(0o700)
    result = {"schema": "overload-duress-bench.v1", "metric": METRIC,
              "host": socket.gethostname().split(".")[0],
              "at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
              "version": subprocess.run([str(binary), "--version"], capture_output=True, text=True).stdout.strip(),
              "n": a.n, "delays_ms": a.delays, "storm_s": a.storm, "hibernate_s": a.hibernate,
              "deadline_s": a.deadline, "cases": []}
    for case in a.cases.split(","):
        if case not in CASES:
            raise SystemExit(f"unknown case {case!r}; one of {', '.join(CASES)}")
        r = run_case(case, a, binary, root)
        result["cases"].append(r)
        print(json.dumps(r), flush=True)
    result["ok"] = all(c["stranded"] == 0 for c in result["cases"])
    if a.json:
        Path(a.json).write_text(json.dumps(result, indent=1))
    if not a.keep:
        shutil.rmtree(root, ignore_errors=True)
    print(json.dumps({k: result[k] for k in ("metric", "ok", "version")}))
    return 0 if result["ok"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
