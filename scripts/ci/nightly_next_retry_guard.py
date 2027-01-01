#!/usr/bin/env python3
"""Let a fresh, same-head nightly-next push finish, or preempt a doomed SHA retry."""
from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import datetime as dt
import json
import os
import re
import subprocess
import urllib.error
import urllib.parse
import urllib.request
import sys  # noqa: E402
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
import deadline_http  # noqa: E402
from ci_process_tree import run_bounded  # noqa: E402

_HTTP_POOL = deadline_http.ConnectionPool(max_per_host=4)


NOTARY = "Notarize app ticket through final DMG"
APPCAST = "Upload nightly-next appcasts to R2"
PUBLISH_PHASE_MAX_AGE = dt.timedelta(minutes=20)
MAX_PUSHES = 2
API_TIMEOUT_SECONDS = 5
DEFAULT_PRECHECK_URL = "https://gh-events.cmux.com/compile-checks/v1"
DOOMED_BUILD_JOBS = frozenset({"nightly-next-one", "build-nightly-app"})
DOOMED_BUILD_STEPS = frozenset({
    "Build nightly app (Release)",
    "Require the cmux-tui client build-nightly-app bundled",
})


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


def compile_check_failed(repo, sha):
    """Returns True iff the build fleet recorded a Release compile failure for `sha`."""
    base = os.environ.get("CMUX_NIGHTLY_NEXT_PRECHECK_RESULTS", DEFAULT_PRECHECK_URL).rstrip("/")
    url = f"{base}/{sha}?repo={urllib.parse.quote(repo, safe='')}"
    req = urllib.request.Request(url, headers={"User-Agent": "cmux-ci-fleet-compile-result/1"})
    try:
        status, raw, _ = _HTTP_POOL.request(req, API_TIMEOUT_SECONDS, follow_redirects=True)
        if status != 200:
            return False
        payload = json.loads(raw.decode("utf-8"))
    except (OSError, ValueError, urllib.error.URLError):
        return False
    return (
        isinstance(payload, dict)
        and payload.get("sha") == sha
        and payload.get("repo") == repo
        and payload.get("recipe_version") == 2
        and payload.get("configuration") == "release-onone"
        and payload.get("state") == "fail"
    )


def deterministic_build_failure(repo, own_run):
    """Returns the failed step name iff `own_run` failed on a deterministic compile/tree-client step."""
    if not own_run or not str(own_run).isdigit():
        return None
    jobs = api(f"repos/{repo}/actions/runs/{own_run}/jobs?filter=latest&per_page=100").get("jobs") or []
    for job in jobs:
        if job.get("name") not in DOOMED_BUILD_JOBS or job.get("conclusion") != "failure":
            continue
        for step in job.get("steps") or []:
            if step.get("conclusion") == "failure" and step.get("name") in DOOMED_BUILD_STEPS:
                return step["name"]
    return None


def doomed_reason(repo, sha, own_run, tip):
    """Returns a non-empty reason to skip retrying `sha` when `tip` has moved ahead and `sha` is broken."""
    if not tip or not re.fullmatch(r"[0-9a-f]{40}", tip) or tip == sha:
        return None

    def _safe_deterministic():
        try:
            return deterministic_build_failure(repo, own_run)
        except (AttributeError, KeyError, OSError, TypeError, ValueError, subprocess.SubprocessError):
            return None

    with ThreadPoolExecutor(max_workers=2) as pool:
        cc_fut = pool.submit(compile_check_failed, repo, sha)
        det_fut = pool.submit(_safe_deterministic)
        cc_failed = cc_fut.result()
        failed_step = det_fut.result()
    if cc_failed:
        return f"compile-checks recorded state=fail for {sha[:12]} while feat-cmux-next is at {tip[:12]}"
    if failed_step:
        return f"run {own_run} failed deterministically at '{failed_step}' while feat-cmux-next is at {tip[:12]}"
    return None


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("repo")
    parser.add_argument("sha")
    parser.add_argument("run_id")
    parser.add_argument("--tip", default="", help="Current feat-cmux-next tip SHA (after nightly-next-tick was asked).")
    args = parser.parse_args()
    if not re.fullmatch(r"[0-9a-f]{40}", args.sha):
        return 1
    try:
        # The push still owns failure recovery through its normal retry job.
        # Missing or stale evidence lets the existing retry path proceed.
        run_id = active_push(args.repo, args.sha, args.run_id, dt.datetime.now(dt.timezone.utc))
    except (AttributeError, KeyError, OSError, TypeError, ValueError, subprocess.SubprocessError):
        print("Could not verify a same-head push is publishing. Continuing the nightly retry.")
        run_id = None
    if run_id is not None:
        print(f"Nightly push {run_id} is still publishing {args.sha}. Leaving publication to that push.")
        return 0
    reason = doomed_reason(args.repo, args.sha, args.run_id, args.tip)
    if reason:
        print(f"Preempting doomed retry of {args.sha}: {reason}. Leaving advancement to nightly-next-tick.")
        return 0
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
