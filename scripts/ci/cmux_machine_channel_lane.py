#!/usr/bin/env python3
"""Pick a feat-cmux-next push's machine channel build lane: a free one, else the one that frees first (FREE_LANE).

`pick` prints a lane number in 0..LANES-1 for this run (.github/workflows/cmux-machine-channel.yml plan job).
Each target's build group is split by lane, so builds in different lanes run at once. Until cmux#60373's
follow-up the lane was run_number % 2, which sends a push to a lane whatever that lane is doing: with one build
running in each lane, a push waits for its own lane's build even when the other lane is idle or about to free, a
mean of half a build (about 7.5 min of a 15-min leg) against about a quarter for the sooner of two
(cmuxterm-hq goals/cloud-fix-to-machine.md, Ceiling, cut 3). Here the plan reads the in-flight runs of this
workflow on the ref and the x86_64 and aarch64 build calls each lane holds (any unfinished callee job), and takes:

1. the lowest free x86_64 lane, preferring one that is also free for aarch64, else
2. the lane whose running x86_64 build started first and that holds no waiting build (GitHub keeps one waiting
   job per group, and a newer push replaces it: a lane with one already waiting means this push replaces it, no
   worse than a lane with none), else
3. the lane whose running build started first.

A read that fails prints run_number % LANES, the old rule. Read-only: one runs read and one jobs read per in-flight
run (at most MAX_RUNS), on the plan job's App token (tests/test_ci_no_github_token_polling.py).

QUOTA_FALLBACK: the App's hourly quota runs out in bursts (4 of 34 plan jobs, 04:47-04:50Z 2026-12-01: "API rate
limit exceeded for installation"), and run 46394397070 (09:51Z 2026-11-30) then fell back to run_number % 3 and
queued 12.7 min behind a busy lane. A 403 or 429 on the App token is asked once more on GH_FALLBACK_TOKEN, the
run's own GITHUB_TOKEN: a handful of reads, no loop, so it polls nothing on the shared budget.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Callable

sys.path.insert(0, str(Path(__file__).resolve().parent))
import gh_http  # noqa: E402  (a GitHub read asked again after a refusal that can change)

LANES = 3
WORKFLOW = "cmux-machine-channel.yml"
MAX_RUNS = 12
# Each push's build call name carries its architecture and lane.
BUILD_LANE = re.compile(r"build-machine-channel (x86_64|aarch64) lane (\d+)(?: |/|$)")
# A job that holds its lane's running slot: running, or queued for a runner. Any other unfinished status
# (pending, waiting, requested) is the group's waiting job.
HOLDS = frozenset(("in_progress", "queued"))

Api = Callable[[str], object]
LaneOccupancy = dict[int, tuple[str, bool]]


def log(msg: str) -> None:
    print(f"lane: {msg}", file=sys.stderr)


def github_api(repo: str, token: str, fallback: str = "") -> Api:
    """GET on TOKEN; on a rate-limit refusal, once more on FALLBACK (QUOTA_FALLBACK, see the module doc)."""
    def once(path: str, tok: str, tries: int) -> object:
        req = urllib.request.Request(
            f"https://api.github.com/repos/{repo}/{path}",
            headers={"Authorization": f"Bearer {tok}", "Accept": "application/vnd.github+json"},
        )
        _, body, _ = gh_http.request(req, 20, raise_errors=True, tries=tries, rate_budget_s=None if tries > 1 else 0)
        return json.loads(body)

    def get(path: str) -> object:
        if not fallback:
            return once(path, token, gh_http.TRIES)
        try:
            # One try, no sleep on a spent App quota: the run token's own budget answers now.
            return once(path, token, 1)
        except urllib.error.HTTPError as exc:
            if exc.code not in (403, 429):
                raise
            log(f"{path}: HTTP {exc.code} on the App token; asking once on the run token")
            return once(path, fallback, 1)

    return get


def job_lane(name: str) -> tuple[str, int] | None:
    """The architecture and lane of a push build job."""
    if match := BUILD_LANE.search(name):
        return match[1], int(match[2])
    return None


def occupancy(api: Api, ref: str, own_run: int) -> dict[str, LaneOccupancy]:
    """Per architecture and lane: when the build started and whether one waits."""
    branch = urllib.parse.quote(ref, safe="")
    runs = (api(f"actions/workflows/{WORKFLOW}/runs?branch={branch}&event=push&status=in_progress&per_page=30")
            or {}).get("workflow_runs", [])
    lanes: dict[str, LaneOccupancy] = {"x86_64": {}, "aarch64": {}}
    for run in sorted(runs, key=lambda r: r.get("id", 0), reverse=True)[:MAX_RUNS]:
        if run.get("id") == own_run:
            continue
        for job in (api(f"actions/runs/{run['id']}/jobs?per_page=100") or {}).get("jobs", []):
            build = job_lane(job.get("name", ""))
            if build is None or job.get("status") == "completed":
                continue
            arch, lane = build
            started, waiting = lanes[arch].get(lane, ("", False))
            if job.get("status") in HOLDS:
                mine = job.get("started_at") or job.get("created_at") or ""
                started = min(started, mine) if started and mine else (started or mine)
            else:
                waiting = True
            lanes[arch][lane] = (started, waiting)
    return lanes


def choose(lanes: LaneOccupancy, arm_lanes: LaneOccupancy, count: int = LANES) -> int:
    free = [n for n in range(count) if n not in lanes or (not lanes[n][0] and not lanes[n][1])]
    if free:
        return next((n for n in free if n not in arm_lanes), free[0])
    running = [n for n in range(count) if lanes[n][0]]
    if not running:
        return 0  # every lane only waits (none started yet): any is as good
    clear = [n for n in running if not lanes[n][1]]
    return min(clear or running, key=lambda n: lanes[n][0])


def pick(api: Api, ref: str, own_run: int, run_number: int, count: int = LANES) -> int:
    try:
        lanes = occupancy(api, ref, own_run)
    except (urllib.error.URLError, OSError, ValueError, KeyError, TypeError) as exc:
        log(f"read failed ({exc}): run_number % {count}")
        return run_number % count
    lane = choose(lanes["x86_64"], lanes["aarch64"], count)
    log(f"lanes {json.dumps(lanes, sort_keys=True)}: lane {lane}")
    return lane


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("pick")
    p.add_argument("--lanes", type=int, default=LANES)
    args = ap.parse_args(argv)
    run_number = int(os.environ.get("GITHUB_RUN_NUMBER", "0") or 0)
    token = os.environ.get("GH_TOKEN", "")
    if not token:
        log(f"no token: run_number % {args.lanes}")
        print(run_number % args.lanes)
        return 0
    api = github_api(os.environ.get("GITHUB_REPOSITORY", "manaflow-ai/cmux"), token,
                     os.environ.get("GH_FALLBACK_TOKEN", ""))
    ref = os.environ.get("GITHUB_REF_NAME", "feat-cmux-next")
    print(pick(api, ref, int(os.environ.get("GITHUB_RUN_ID", "0") or 0), run_number, args.lanes))
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
