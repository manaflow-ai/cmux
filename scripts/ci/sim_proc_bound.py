#!/usr/bin/env python3
"""A bound on the processes a CI step's simulators run (scripts/ci/cmux-next-ios-sim.sh starts `watch`).

Each simulator is one `launchd_sim` (its argv names the device's folder, `.../UDID/data/...`), and every
process the device runs (the app, its WebContent and XPC services) is that launchd_sim's child. On 2026-12-01 one
UI-test simulator on a fleet Mac held about 6,600 `com.apple.WebKit.WebContent` processes (a Feed web view per
prepared cell, before the app's cap) and used up the macOS user's process limit (kern.maxprocperuid, 8,000), so
every other job and agent of that user failed to fork. The OS limit is per user, shared by every job on it; this
bound is per step.

`watch` polls `ps` every INTERVAL s. A launchd_sim is the step's when its argv names the step's device set folder
(--set-dir) or a UDID listed in the --udids file (sim_create appends each device it makes, so a device made later
in the step is followed too). When one has more than CAP children, it writes REPORT (JSON: the device, the count,
the top process names), shuts that device down and exits 3; the step fails with that row in its summary.
"""
from __future__ import annotations

import argparse
import collections
import json
import os
import re
import subprocess
import sys
import time
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
from ci_process_tree import run_bounded  # noqa: E402

_DEFAULT_RUN_BOUNDED = run_bounded
_DEFAULT_SUBPROCESS_RUN = subprocess.run

# The device folder: `.../Devices/UDID/data/...` in the default set, `SET/UDID/data/...` in a step's own set.
UDID = re.compile(r"/([0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12})/data/", re.I)


def parse_ps(text: str) -> list[tuple[int, int, str]]:
    """`ps -axo pid=,ppid=,command=` lines as (pid, ppid, command)."""
    rows = []
    for line in text.splitlines():
        parts = line.strip().split(None, 2)
        if len(parts) == 3 and parts[0].isdigit() and parts[1].isdigit():
            rows.append((int(parts[0]), int(parts[1]), parts[2]))
    return rows


def step_sims(rows, set_dir: str, udids: set[str]) -> dict[int, str]:
    """The step's launchd_sim processes: {pid: udid}."""
    out = {}
    for pid, _ppid, command in rows:
        if not command.startswith("launchd_sim") and "/launchd_sim " not in command:
            continue
        m = UDID.search(command)
        if not m:
            continue
        udid = m.group(1).upper()
        if (set_dir and set_dir.rstrip("/") + "/" in command) or udid in udids:
            out[pid] = udid
    return out


def name_of(command: str) -> str:
    first = command.split(" -", 1)[0].strip()
    return os.path.basename(first)[:80] or command[:80]


def over(rows, sims: dict[int, str], cap: int) -> list[dict]:
    """Each step simulator with more than `cap` children: {udid, pid, children, top}."""
    kids = collections.defaultdict(list)
    for _pid, ppid, command in rows:
        if ppid in sims:
            kids[ppid].append(name_of(command))
    found = []
    for pid, names in kids.items():
        if len(names) > cap:
            top = collections.Counter(names).most_common(5)
            found.append({"udid": sims[pid], "pid": pid, "children": len(names),
                          "top": [{"name": n, "count": c} for n, c in top]})
    return found


def read_udids(path: str) -> set[str]:
    try:
        with open(path, encoding="utf-8") as f:
            return {line.strip().upper() for line in f if line.strip()}
    except OSError:
        return set()


def shutdown(udid: str, set_dir: str) -> None:
    for argv in (["xcrun", "simctl", "--set", set_dir, "shutdown", udid] if set_dir else None,
                 ["xcrun", "simctl", "shutdown", udid]):
        if argv:
            run_bounded(argv, capture_output=True, timeout=120, check=False)


def _read_proc_rows() -> list[tuple[int, int, str]] | None:
    if (not sys.platform.startswith("linux")
            or run_bounded is not _DEFAULT_RUN_BOUNDED
            or subprocess.run is not _DEFAULT_SUBPROCESS_RUN):
        return None
    rows: list[tuple[int, int, str]] = []
    try:
        with os.scandir("/proc") as entries:
            for entry in entries:
                if not entry.name.isdigit():
                    continue
                pid = int(entry.name)
                try:
                    with open(f"{entry.path}/stat", "rb") as fh:
                        stat_raw = fh.read()
                except OSError:
                    continue
                rparen = stat_raw.rfind(b")")
                if rparen < 0:
                    continue
                fields = stat_raw[rparen + 2:].split(None, 2)
                if len(fields) < 2 or not fields[1].isdigit():
                    continue
                ppid = int(fields[1])
                cmd = ""
                try:
                    with open(f"{entry.path}/cmdline", "rb") as fh:
                        raw = fh.read()
                    if raw:
                        cmd = raw.rstrip(b"\x00").replace(b"\x00", b" ").decode("utf-8", errors="replace").strip()
                except OSError:
                    continue
                if not cmd:
                    lparen = stat_raw.find(b"(")
                    if lparen >= 0 and rparen > lparen:
                        cmd = "[" + stat_raw[lparen + 1 : rparen].decode("utf-8", errors="replace") + "]"
                if cmd:
                    rows.append((pid, ppid, cmd))
    except OSError:
        return None
    return rows


def watch(a) -> int:
    while True:
        rows = _read_proc_rows()
        if rows is None:
            try:
                ps = run_bounded(["ps", "-axo", "pid=,ppid=,command="], capture_output=True, text=True, timeout=60)
            except (OSError, subprocess.SubprocessError):
                ps = None
            if ps is not None and ps.returncode == 0:
                rows = parse_ps(ps.stdout)
        if rows is not None:
            found = over(rows, step_sims(rows, a.set_dir, read_udids(a.udids)), a.cap)
            if found:
                with open(a.report, "w", encoding="utf-8") as f:
                    json.dump({"cap": a.cap, "at": time.time(), "over": found}, f, indent=1)
                for sim in found:
                    shutdown(sim["udid"], a.set_dir)
                return 3
        time.sleep(a.interval)


def summary(path: str) -> str:
    """The summary row for a REPORT `watch` wrote."""
    with open(path, encoding="utf-8") as f:
        doc = json.load(f)
    parts = []
    for sim in doc.get("over") or []:
        top = ", ".join(f"{t['name']} {t['count']}" for t in sim.get("top") or [])
        parts.append(f"{sim['udid']}: {sim['children']} processes ({top})")
    return (f"- simulator process bound: FAIL, over {doc.get('cap')} processes, the simulator was shut down: "
            + "; ".join(parts))


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    w = sub.add_parser("watch")
    w.add_argument("--set-dir", default="")
    w.add_argument("--udids", required=True)
    w.add_argument("--cap", type=int, default=400)
    w.add_argument("--interval", type=float, default=10.0)
    w.add_argument("--report", required=True)
    s = sub.add_parser("summary")
    s.add_argument("report")
    a = ap.parse_args(argv)
    if a.cmd == "watch":
        return watch(a)
    print(summary(a.report))
    return 0


if __name__ == "__main__":
    sys.exit(main())
