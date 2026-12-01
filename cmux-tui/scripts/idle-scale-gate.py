#!/usr/bin/env python3
"""idle-scale-gate: fail when the headless daemon's processes or idle CPU grow with sessions beyond their bound.

    idle-scale-gate.py --bin target/debug/cmux-tui [--counts 1,50] [--out gate.json]
    idle-scale-gate.py --check bench.json            # judge a bench-scale.py result without running it

Runs bench-scale.py (one headless daemon, durable mode, every terminal idle) at each count and checks, at every step
against the first:

  processes   one daemon; at most one terminal host per terminal plus --standby-hosts (1: the spare host the
              owner keeps started ahead of the next new tab, R81, terminal_work/standby_host.rs, cap one); all
              processes <= 1 daemon + --procs-per-terminal per terminal (2: its host and its shell) + the spare.
              Absolute, not against the first step: the first step's terminal may not have launched its host yet
              (lazy), which would make "first + 2 per added terminal" 2 short. A helper, poller or watcher the
              daemon starts per session, per workspace or per minute still shows up here as more than 2.
  idle CPU    daemon + hosts + shells cpu% over the idle window <= first step's + --cpu-pct-floor
              + --cpu-pct-per-terminal per added terminal. An idle session costs a timer or a poll only if
              something polls; the bound is what N idle sessions may cost, not what they cost today.
  wakeups     the same shape for wakeups/s, where the platform reports them (macOS; Linux reports none).

Why (fanout-budget-gate, 2026-11-29): Leo's Mac (host-carbon) sat at load 243 on 15 cores, and nothing in cmux
CI noticed when a change made a process or a poll per session. Leo: "we need to improve cmux". The gate holds the
shape (flat in N), so it costs one short bench per run however many sessions a user opens.
"""
from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
ROLES = ("daemon", "hosts", "shells")


def role(step: dict, name: str, key: str) -> float:
    return float(((step.get("roles") or {}).get(name) or {}).get(key) or 0)


def procs(step: dict) -> int:
    return int(sum(role(step, r, "count") for r in ROLES))


def cpu(step: dict) -> float:
    return sum(role(step, r, "cpu_pct_window") for r in ROLES)


def wakeups(step: dict) -> float:
    return sum(role(step, r, "wakeups_per_s") for r in ROLES)


def judge(result: dict, a: argparse.Namespace) -> tuple[list[str], list[dict]]:
    """(failures, one summary row per step)."""
    steps = [s for s in result.get("steps") or [] if s.get("roles")]
    fails: list[str] = []
    if result.get("stopped"):
        fails.append(f"bench stopped: {json.dumps(result['stopped'])[:400]}")
    if len(steps) < 2:
        fails.append(f"need two measured steps to compare, got {len(steps)}")
        return fails, []
    first = steps[0]
    rows = []
    for s in steps:
        n, n0 = int(s.get("terminals") or 0), int(first.get("terminals") or 0)
        added = max(0, n - n0)
        row = {"terminals": n, "processes": procs(s), "daemon": int(role(s, "daemon", "count")),
               "hosts": int(role(s, "hosts", "count")), "cpu_pct": round(cpu(s), 3),
               "wakeups_per_s": round(wakeups(s), 1), "rss_kb": int(sum(role(s, r, "rss") for r in ROLES))}
        rows.append(row)
        if s.get("error"):
            fails.append(f"{n} terminals: step error {str(s['error'])[:300]}")
        if row["daemon"] != 1:
            fails.append(f"{n} terminals: {row['daemon']} daemon processes, want 1")
        spare = int(a.standby_hosts)
        if row["hosts"] > n + spare:
            fails.append(f"{n} terminals: {row['hosts']} terminal hosts for {n} terminals (+{spare} standby)")
        proc_bound = 1 + a.procs_per_terminal * n + spare
        if row["processes"] > proc_bound:
            fails.append(f"{n} terminals: {row['processes']} processes > {proc_bound:g} "
                         f"(1 daemon + {a.procs_per_terminal:g} per terminal + {spare} standby host)")
        cpu_bound = cpu(first) + a.cpu_pct_floor + a.cpu_pct_per_terminal * added
        if row["cpu_pct"] > cpu_bound:
            fails.append(f"{n} terminals: idle CPU {row['cpu_pct']}% > {round(cpu_bound, 3)}% "
                         f"({round(cpu(first), 3)}% at {n0} + {a.cpu_pct_floor} + {a.cpu_pct_per_terminal}/terminal)")
        wk_bound = wakeups(first) + a.wakeups_floor + a.wakeups_per_terminal * added
        if row["wakeups_per_s"] > wk_bound:
            fails.append(f"{n} terminals: {row['wakeups_per_s']} wakeups/s > {round(wk_bound, 1)}")
    return fails, rows


def run_bench(a: argparse.Namespace, out: Path) -> dict:
    argv = [sys.executable, str(HERE / "bench-scale.py"), "--bin", a.bin, "--counts", a.counts, "--mode", "durable",
            "--busy-fraction", "0", "--idle-seconds", str(a.idle_seconds), "--settle-seconds", "60",
            "--settle-seconds-min", str(a.settle_seconds_min), "--latency-samples", "5", "--topology-samples", "5",
            "--out", str(out)]
    if a.root_dir:
        argv += ["--root-dir", a.root_dir]
    subprocess.run(argv, check=False, timeout=a.timeout)
    return json.loads(out.read_text())


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--bin")
    ap.add_argument("--check", type=Path, help="judge this bench-scale.py --out JSON instead of running it")
    ap.add_argument("--counts", default="1,50")
    ap.add_argument("--idle-seconds", type=float, default=10)
    ap.add_argument("--settle-seconds-min", type=float, default=3)
    ap.add_argument("--root-dir", default=os.environ.get("RUNNER_TEMP") or "")
    ap.add_argument("--timeout", type=float, default=600)
    ap.add_argument("--procs-per-terminal", type=float, default=2)
    ap.add_argument("--standby-hosts", type=int, default=1,
                    help="spare terminal hosts the owner may keep ahead of the next new tab (R81: cap one)")
    ap.add_argument("--cpu-pct-floor", type=float, default=1.0)
    ap.add_argument("--cpu-pct-per-terminal", type=float, default=0.02)
    ap.add_argument("--wakeups-floor", type=float, default=50)
    ap.add_argument("--wakeups-per-terminal", type=float, default=1)
    ap.add_argument("--out", type=Path, help="write the judged summary here")
    a = ap.parse_args(argv)
    if a.check:
        result = json.loads(a.check.read_text())
    elif a.bin:
        with tempfile.TemporaryDirectory(prefix="idle-scale-gate-") as tmp:
            result = run_bench(a, Path(tmp) / "bench.json")
    else:
        ap.error("--bin or --check")
    fails, rows = judge(result, a)
    doc = {"ok": not fails, "failures": fails, "steps": rows,
           "bounds": {"procs_per_terminal": a.procs_per_terminal, "standby_hosts": a.standby_hosts, "cpu_pct_floor": a.cpu_pct_floor,
                      "cpu_pct_per_terminal": a.cpu_pct_per_terminal, "wakeups_floor": a.wakeups_floor,
                      "wakeups_per_terminal": a.wakeups_per_terminal}}
    text = json.dumps(doc, indent=1)
    if a.out:
        a.out.write_text(text + "\n")
    print(text)
    for f in fails:
        print(f"::error title=idle-scale-gate::{f}")
    return 0 if not fails else 1


if __name__ == "__main__":
    sys.exit(main())
