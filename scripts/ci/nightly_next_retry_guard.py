#!/usr/bin/env python3
"""Let a fresh, same-head nightly-next push finish before dispatching a retry."""
from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import re
import subprocess
import urllib.parse
import sys  # noqa: E402
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
from ci_process_tree import run_bounded  # noqa: E402


NOTARY = "Notarize app ticket through final DMG"
APPCAST = "Upload nightly-next appcasts to R2"
PUBLISH_PHASE_MAX_AGE = dt.timedelta(minutes=20)
MAX_PUSHES = 2
API_TIMEOUT_SECONDS = 5


def publishing(job, now):
    if job.get("name") != "nightly-next-one" or job.get("status") != "in_progress":
        return False
    steps = job.get("steps") or []
    names = [step.get("name") for step in steps]
    if NOTARY not in names or APPCAST not in names:
        return False
    phase = steps[names.index(NOTARY):names.index(APPCAST) + 1]
    if not phase or not any(step.get("status") == "in_progress" for step in phase):
        return False
    notary = phase[0]
    if not (notary.get("status") == "in_progress" or notary.get("conclusion") == "success"):
        return False
    if phase[-1].get("status") == "completed" or any(
        step.get("conclusion") in {"failure", "timed_out", "cancelled"} for step in phase
    ):
        return False
    try:
        started = dt.datetime.fromisoformat(notary["started_at"].replace("Z", "+00:00"))
        return dt.timedelta(0) <= now - started < PUBLISH_PHASE_MAX_AGE
    except (AttributeError, KeyError, TypeError, ValueError):
        return False


def api(path):
    output = run_bounded(
        ["gh", "api", path],
        env={**os.environ, "GH_BUDGET_WAIT_MAX_SECONDS": "0"},
        check=True,
        capture_output=True,
        text=True,
        timeout=API_TIMEOUT_SECONDS,
    ).stdout
    return json.loads(output)


def active_push(repo, sha, own_run, now):
    query = urllib.parse.urlencode({
        "branch": "nightly-next", "event": "push", "head_sha": sha,
        "status": "in_progress", "per_page": MAX_PUSHES,
    })
    runs = api(f"repos/{repo}/actions/workflows/nightly.yml/runs?{query}")["workflow_runs"]
    for run in runs[:MAX_PUSHES]:
        run_id = run.get("id")
        if (not isinstance(run_id, int) or str(run_id) == own_run
                or run.get("head_sha") != sha or run.get("head_branch") != "nightly-next"
                or run.get("event") != "push" or run.get("status") != "in_progress"):
            continue
        jobs = api(f"repos/{repo}/actions/runs/{run_id}/jobs?filter=latest&per_page=100")["jobs"]
        if any(publishing(job, now) for job in jobs):
            return run_id
    return None


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("repo")
    parser.add_argument("sha")
    parser.add_argument("run_id")
    args = parser.parse_args()
    if not re.fullmatch(r"[0-9a-f]{40}", args.sha):
        return 1
    try:
        # The push still owns failure recovery through its normal retry job.
        # Missing or stale evidence lets the existing retry path proceed.
        run_id = active_push(args.repo, args.sha, args.run_id, dt.datetime.now(dt.timezone.utc))
    except (AttributeError, KeyError, OSError, TypeError, ValueError, subprocess.SubprocessError):
        print("Could not verify a same-head push is publishing. Continuing the nightly retry.")
        return 1
    if run_id is None:
        return 1
    print(f"Nightly push {run_id} is still publishing {args.sha}. Leaving publication to that push.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
