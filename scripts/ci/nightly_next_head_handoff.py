#!/usr/bin/env python3
"""Does a run of the moved nightly-next head take this run's pending place, or did it already end as a duplicate?

retry-nightly-next leaves the retry to the push run of a newer nightly-next head. That hand-off is only real while
the head's run can still build: a run whose admission already ended as a duplicate ("Another live run is building
source X ... this run ends as a duplicate") builds nothing, so deferring to it strands the source.

Exit 3 and print "duplicate RUN[,RUN...]" when every nightly.yml run at HEAD on nightly-next ended its admission as a
duplicate. Exit 0 otherwise (a run builds, waits its turn, has not reached admission yet, or GitHub did not answer):
today's path, no retry. Exit 3 is the only "retry" answer, so an argparse error or a crash keeps today's path too.

Why: 2026-12-10, source 3422f101ec28. Owner run 48591556095's signer job was refused at 16:55:32 (SIGNING_PACK:
"waits for this mini to drain") and its reservation was released only at 16:56:52. Push runs 48596190009 and
48597550271 had ended their admission as duplicates of it (16:53:50, 16:56:07), and the owner's retry logged
"push run takes the group's pending place, so no retry". NIGHTLY published nothing from 16:12Z to 17:38Z.
"""
from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import os
import re
import subprocess
import time
import urllib.parse
import sys  # noqa: E402
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
from ci_process_tree import run_bounded  # noqa: E402

ADMIT = "admit-nightly-next-source"
SIGNER = "nightly-next-one"
DUPLICATE = "this run ends as a duplicate"
MAX_RUNS = 10
API_TIMEOUT_SECONDS = 10
DEAD = 3


def api(path):
    output = run_bounded(
        ["gh", "api", path],
        env={**os.environ, "GH_BUDGET_WAIT_MAX_SECONDS": "0"},
        check=True, capture_output=True, text=True, timeout=API_TIMEOUT_SECONDS,
    ).stdout
    return json.loads(output)


def run_state(repo, run_id):
    """'live' when the run builds or still can, 'duplicate' when its admission ended as one, 'pending' while its
    admission job runs (it may yet end either way)."""
    jobs = api(f"repos/{repo}/actions/runs/{run_id}/jobs?filter=latest&per_page=100")["jobs"]
    by_name = {job.get("name"): job for job in jobs}
    signer = by_name.get(SIGNER)
    if signer is not None and signer.get("conclusion") != "skipped":
        return "live"
    admit = by_name.get(ADMIT)
    if admit is None:
        # Before admission (decide, resolve...): that admission sees this run's signer as ended and takes over.
        return "live"
    if admit.get("status") != "completed":
        return "pending"
    check = admit.get("check_run_url") or ""
    match = re.fullmatch(r"https://api\.github\.com/(repos/[^/]+/[^/]+/check-runs/[1-9][0-9]*)", check)
    if not match:
        return "live"
    notes = api(f"{match.group(1)}/annotations?per_page=50")
    if any(isinstance(n, dict) and DUPLICATE in (n.get("message") or "") for n in notes):
        return "duplicate"
    return "live"


def find(repo, head, wait, poll, sleep=time.sleep, clock=time.monotonic):
    query = urllib.parse.urlencode({"branch": "nightly-next", "head_sha": head, "per_page": MAX_RUNS})
    runs = [
        run["id"] for run in api(f"repos/{repo}/actions/workflows/nightly.yml/runs?{query}")["workflow_runs"][:MAX_RUNS]
        if isinstance(run.get("id"), int) and run.get("head_sha") == head and run.get("head_branch") == "nightly-next"
    ]
    if not runs:
        return None
    deadline = clock() + wait
    while True:
        if len(runs) == 1:
            states = {runs[0]: run_state(repo, runs[0])}
        else:
            with ThreadPoolExecutor(max_workers=min(6, len(runs))) as pool:
                states = dict(zip(runs, pool.map(lambda rid: run_state(repo, rid), runs)))
        if "live" in states.values():
            return None
        if all(state == "duplicate" for state in states.values()):
            return runs
        # An admission still running ends in seconds when it exits as a duplicate; one that waits its turn is live.
        if clock() >= deadline:
            return None
        sleep(poll)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("repo")
    parser.add_argument("head")
    parser.add_argument("--wait-seconds", type=int, default=int(os.environ.get("HANDOFF_ADMIT_WAIT_SECONDS", "90")))
    parser.add_argument("--poll-seconds", type=int, default=15)
    args = parser.parse_args()
    if not re.fullmatch(r"[0-9a-f]{40}", args.head) or not re.fullmatch(r"[\w.-]+/[\w.-]+", args.repo):
        return 0
    try:
        dead = find(args.repo, args.head, max(args.wait_seconds, 0), max(args.poll_seconds, 1))
    except (AttributeError, KeyError, OSError, TypeError, ValueError, subprocess.SubprocessError):
        return 0
    if not dead:
        return 0
    print("duplicate " + ",".join(str(run_id) for run_id in dead))
    return DEAD


if __name__ == "__main__":
    raise SystemExit(main())
