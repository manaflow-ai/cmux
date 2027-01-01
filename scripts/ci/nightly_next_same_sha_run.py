#!/usr/bin/env python3
"""Is this nightly-next commit already published, or being built, by another run of nightly.yml?

Exit 0 and print one line ("published RUN" or "building RUN") when another run at the same commit uploaded the
nightly-next appcasts, or (with --building) is past its leave step in nightly-next-one. Exit 1 otherwise, also
when GitHub does not answer: an unread answer keeps today's path (build, or dispatch the retry).

Why: e32a221ab (2026-12-07) had its push run 47822714535 plus loop retries 47825157470, 47829716862 and
47835895299. Retry 47825157470 published it at 13:44Z; the push run had queued at the signer since 12:45Z and
then took it at 13:24Z to build the same commit again, and later retries queued behind it. 517fad3d8 the same
morning: retry 47763973602 took the signer at 06:42:46Z, 3 s after push run 47762077688 published that commit,
and built it again for 27 min while newer landings waited. A same-commit build publishes nothing new.

Callers: retry-ask-push-group.sh and slot-left-retry.sh (nightly-steps). It lived at nightly_next_same_sha.py until
cmux-infra#1777 (2026-12-08) put the appcast proof at that name. Its CLI took only a sha, so both callers'
`REPO SHA RUN_ID --building` failed argparse (exit 2) behind 2>/dev/null and every retry was dispatched: run
48347851786's retry 48356768685 of e616fae8 started at 17:03Z (2026-12-09) beside two live runs of e616fae8.
"""
from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import os
import re
import subprocess
import urllib.parse
import sys  # noqa: E402
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
from ci_process_tree import run_bounded  # noqa: E402

APPCAST = "Upload nightly-next appcasts to R2"
LEAVE = "Leave the push slot to a newer nightly-next push"
MAX_RUNS = 10
API_TIMEOUT_SECONDS = 10


def api(path):
    output = run_bounded(
        ["gh", "api", path],
        env={**os.environ, "GH_BUDGET_WAIT_MAX_SECONDS": "0"},
        check=True, capture_output=True, text=True, timeout=API_TIMEOUT_SECONDS,
    ).stdout
    return json.loads(output)


def step(job, name):
    return next((s for s in job.get("steps") or [] if s.get("name") == name), None)


def published(job):
    s = step(job, APPCAST)
    return bool(s) and s.get("conclusion") == "success"


def building(job):
    """In nightly-next-one, past the leave step without leaving (the step after it ran, not skipped)."""
    if job.get("status") != "in_progress":
        return False
    steps = job.get("steps") or []
    names = [s.get("name") for s in steps]
    if LEAVE not in names:
        return False
    leave = steps[names.index(LEAVE)]
    after = steps[names.index(LEAVE) + 1:names.index(LEAVE) + 2]
    if leave.get("conclusion") != "success" or not after:
        return False
    nxt = after[0]
    return nxt.get("status") in ("in_progress", "completed") and nxt.get("conclusion") not in ("skipped", "failure",
                                                                                              "cancelled")


def find(repo, sha, own_run, want_building):
    query = urllib.parse.urlencode({"branch": "nightly-next", "head_sha": sha, "per_page": MAX_RUNS})
    runs = api(f"repos/{repo}/actions/workflows/nightly.yml/runs?{query}")["workflow_runs"]
    candidates = [
        run["id"] for run in runs[:MAX_RUNS]
        if isinstance(run.get("id"), int) and str(run["id"]) != str(own_run)
        and run.get("head_sha") == sha and run.get("head_branch") == "nightly-next"
    ]
    if not candidates:
        return None

    def _jobs(run_id):
        return api(f"repos/{repo}/actions/runs/{run_id}/jobs?filter=latest&per_page=100")["jobs"]

    if len(candidates) == 1:
        job_lists = [_jobs(candidates[0])]
    else:
        with ThreadPoolExecutor(max_workers=min(6, len(candidates))) as pool:
            job_lists = list(pool.map(_jobs, candidates))

    for run_id, jobs in zip(candidates, job_lists):
        for job in jobs:
            if job.get("name") != "nightly-next-one":
                continue
            if published(job):
                return f"published {run_id}"
            if want_building and building(job):
                return f"building {run_id}"
    return None


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("repo")
    parser.add_argument("sha")
    parser.add_argument("run_id")
    parser.add_argument("--building", action="store_true", help="also report a same-commit run that is building")
    args = parser.parse_args()
    if not re.fullmatch(r"[0-9a-f]{40}", args.sha):
        return 1
    try:
        hit = find(args.repo, args.sha, args.run_id, args.building)
    except (AttributeError, KeyError, OSError, TypeError, ValueError, subprocess.SubprocessError):
        return 1
    if hit is None:
        return 1
    print(hit)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
