#!/usr/bin/env python3
"""Wait for a compile of the same pull request head that an older run is already doing, so this one reuses it.

A land-tier label event (ready-to-land, full-ci) starts cmux-next-fast-gates.yml again on a head whose push run is
still compiling. The new run's `compile (changed cmux-tui crates)` looked up a green result of its input tree before
the push run had saved one, missed, and compiled the same crates a second time: #70747 (2026-12-01) compiled
01:36-01:55Z for its push and again 01:53-02:14Z for its ready-to-land event, and `pr pipeline / linux`, the
landing tier's next job, waited behind the second compile (the head landable at 41 min instead of about 22).

So before the job keys and looks up its result, this finds the same job of an OLDER run on the same head that is
still producing a result and waits for it to publish (bounded). A job already waiting on another compile is not
a producer. Stop when the compile fails or the receipt step finishes, even while the job is still cleaning up.
The lookup after the wait still verifies the green result's key; a miss compiles as before.
Only an older run is waited for, so two runs never wait on each other. A failed read is no wait. pr_router.py's same-head rule (and
same_head_job.py) keep a job off only after an earlier run at the head FINISHED green; this is the in-flight case.

    same_head_compile_wait.py --repo OWNER/NAME --sha HEAD_SHA --run-id RUN_ID [--job-suffix NAME]
                              [--max-wait SECONDS] [--interval SECONDS]

Needs GH_TOKEN or GITHUB_TOKEN (public repository reads: no Actions scope). Tests:
tests/test_ci_same_head_compile_wait.py.
"""
from __future__ import annotations

import argparse
import json
import os
import sys
import time
import urllib.request
from pathlib import Path
from typing import Callable

sys.path.insert(0, str(Path(__file__).resolve().parent))

import gh_http  # noqa: E402

JOB = "compile (changed cmux-tui crates)"
API = "https://api.github.com"
WAIT_STEP = "Wait for an older run's compile of this head"
COMPILE_STEPS = {
    "Compile the changed cmux-tui crates and their dependents",
    "Finish the compile at -j1 after a memory kill",
}
LAST_RECEIPT_STEP = "Record this compile's inputs as green"


def read(path: str) -> dict | None:
    token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN") or ""
    req = urllib.request.Request(f"{API}{path}", headers={"Accept": "application/vnd.github+json",
                                                         **({"Authorization": f"Bearer {token}"} if token else {})})
    try:
        status, body, _headers = gh_http.request(req)
    except Exception as why:  # noqa: BLE001 - a failed read is no wait
        print(f"same-head compile wait: {path} unread ({why}); no wait")
        return None
    if status != 200:
        print(f"same-head compile wait: {path} answered {status}; no wait")
        return None
    return json.loads(body)


def producer_stop(job: dict | None) -> str:
    """A reason this job has no compile result left to wait for, or an empty string."""
    if job is None:
        return "unread"
    if job.get("status") == "completed":
        return job.get("conclusion") or "completed"
    for step in job.get("steps") or []:
        name = step.get("name")
        if name == WAIT_STEP and step.get("status") == "in_progress":
            return "waiting on another compile"
        if step.get("status") != "completed":
            continue
        conclusion = step.get("conclusion")
        if name in COMPILE_STEPS and conclusion in {"failure", "cancelled", "timed_out"}:
            return f"compile {conclusion}"
        if name == LAST_RECEIPT_STEP:
            return f"receipt step {conclusion or 'completed'}"
    return ""


def in_flight(repo: str, sha: str, run_id: int, suffix: str, get: Callable[[str], dict | None] = read) -> list[dict]:
    """The older in-progress pull_request jobs on SHA that can still publish a compile result."""
    found = []
    runs = get(f"/repos/{repo}/actions/runs?head_sha={sha}&status=in_progress&per_page=100") or {}
    for run in runs.get("workflow_runs") or []:
        if run.get("event") != "pull_request" or not isinstance(run.get("id"), int) or run["id"] >= run_id:
            continue
        jobs = get(f"/repos/{repo}/actions/runs/{run['id']}/jobs?filter=latest&per_page=100") or {}
        for job in jobs.get("jobs") or []:
            if (str(job.get("name", "")).endswith(suffix) and job.get("status") == "in_progress"
                    and not producer_stop(job)):
                found.append({"id": job["id"], "run": run["id"], "url": job.get("html_url", "")})
    return found


def wait(repo: str, jobs: list[dict], max_wait: float, interval: float, get: Callable[[str], dict | None] = read,
         sleep: Callable[[float], None] = time.sleep, clock: Callable[[], float] = time.monotonic) -> str:
    """Wait until no job can publish another result, or until MAX_WAIT has passed."""
    end = clock() + max_wait
    left = list(jobs)
    while left:
        done = []
        for job in left:
            reason = producer_stop(get(f"/repos/{repo}/actions/jobs/{job['id']}"))
            if reason:
                done.append(job)
                print(f"same-head compile wait: done waiting on run {job['run']} ({reason})")
        left = [job for job in left if job not in done]
        if not left:
            return "finished"
        if clock() + interval > end:
            return "timed out"
        sleep(interval)
    return "finished"


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--repo", required=True)
    parser.add_argument("--sha", required=True)
    parser.add_argument("--run-id", type=int, required=True)
    parser.add_argument("--job-suffix", default=JOB)
    parser.add_argument("--max-wait", type=float, default=1500)
    parser.add_argument("--interval", type=float, default=45)
    args = parser.parse_args(argv)
    jobs = in_flight(args.repo, args.sha, args.run_id, args.job_suffix)
    if not jobs:
        print("same-head compile wait: no older run can still publish a compile of this head; no wait")
        return 0
    for job in jobs:
        print(f"same-head compile wait: run {job['run']} is compiling this head ({job['url']}); waiting for it, "
              f"at most {args.max_wait / 60:.0f} min, so this job reuses its green result")
    print(f"same-head compile wait: {wait(args.repo, jobs, args.max_wait, args.interval)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
