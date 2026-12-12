#!/usr/bin/env python3
"""stalled_gate_redispatch: a dispatched gate workflow whose first job never starts is cancelled and dispatched again.

2026-12-11: cmux#79803's cmux-next-fast-gates dispatch sat 33 min queued (its `resolve` job asked a label no runner
served, after CI_GATE_LINUX moved at 04:29Z), so cmux-next/fast-gates never posted and nothing alarmed. land-judge reads
a missing gate as "running" forever. This reads the gate workflows' queued dispatch runs, and any older than STALL_S
with no job started is cancelled and dispatched again, at most MAX_REDISPATCH times a (workflow, input); the third
stall is printed as an ALARM line. Leo, 2026-12-11: "these need to be guarded and caught super fast".

usage: stalled_gate_redispatch.py [--repo manaflow-ai/cmux] [--dry-run]
"""
from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
import time
from datetime import datetime, timezone

GATES = {  # workflow file -> (input name, how to read it from the run's display title)
    "cmux-next-fast-gates.yml": ("pr", re.compile(r"pr=(\d+)")),
    "cmux-next-swift-typecheck.yml": ("ref", re.compile(r"([0-9a-f]{40})")),
    "cmux-next-cef-shim-compile.yml": ("ref", re.compile(r"([0-9a-f]{40})")),
}
STALL_S = 5 * 60
MAX_REDISPATCH = 2


def age_s(created_at: str, now: float) -> float:
    return now - datetime.fromisoformat(created_at.replace("Z", "+00:00")).replace(tzinfo=timezone.utc).timestamp()


def stalled(runs: list[dict], now: float) -> list[dict]:
    """The queued workflow_dispatch runs of a gate older than STALL_S with no job started: [{workflow, input, value, id}]."""
    out = []
    for run in runs:
        gate = GATES.get(run.get("workflow") or "")
        if not gate or run.get("status") != "queued" or run.get("event") != "workflow_dispatch":
            continue
        if age_s(run["createdAt"], now) < STALL_S:
            continue
        found = gate[1].search(run.get("displayTitle") or "")
        if found:
            out.append({"workflow": run["workflow"], "input": gate[0], "value": found.group(1), "id": run["id"]})
    return out


def gh(*args: str) -> str:
    done = subprocess.run(["gh", *args], capture_output=True, text=True, timeout=90, check=False)
    if done.returncode != 0:
        raise RuntimeError((done.stderr or done.stdout)[:300])
    return done.stdout


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--repo", default="manaflow-ai/cmux")
    ap.add_argument("--dry-run", action="store_true")
    args = ap.parse_args()
    runs = []
    for wf in GATES:
        for r in json.loads(gh("run", "list", "-R", args.repo, "--workflow", wf, "--status", "queued", "-L", "30",
                               "--json", "databaseId,status,event,createdAt,displayTitle")):
            runs.append({"workflow": wf, "id": r["databaseId"], **{k: r[k] for k in ("status", "event", "createdAt", "displayTitle")}})
    seen: dict[tuple, int] = {}
    for item in stalled(runs, time.time()):
        key = (item["workflow"], item["value"])
        seen[key] = seen.get(key, 0) + 1
        label = f"{item['workflow']} {item['input']}={item['value']} (run {item['id']})"
        if seen[key] > MAX_REDISPATCH:
            print(f"ALARM: {label}: stalled queued, {seen[key]} runs of it; not dispatched again")
            continue
        print(f"stalled {label}: cancel and dispatch again{' (dry run)' if args.dry_run else ''}")
        if not args.dry_run:
            gh("run", "cancel", str(item["id"]), "-R", args.repo)
            gh("workflow", "run", item["workflow"], "-R", args.repo, "--ref", "feat-cmux-next", "-f", f"{item['input']}={item['value']}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
