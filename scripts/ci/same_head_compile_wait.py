#!/usr/bin/env python3
"""Wait for a compile of the same pull request head that an older run is already doing, so this one reuses it.

A land-tier label event (ready-to-land, full-ci) starts cmux-next-fast-gates.yml again on a head whose push run is
still compiling. The new run's `compile (changed cmux-tui crates)` looked up a green result of its input tree before
the push run had saved one, missed, and compiled the same crates a second time: #70747 (2026-12-01) compiled
01:36-01:55Z for its push and again 01:53-02:14Z for its ready-to-land event, and `pr pipeline / linux`, the
landing tier's next job, waited behind the second compile (the head landable at 41 min instead of about 22).

So before the job keys and looks up its result, this finds the same job of an OLDER run on the same head that is
still running and waits for it to finish (bounded). The lookup after it then finds that run's green result (or the
job compiles, as before, when it failed, was cancelled or the wait ran out). Only an older run is waited for, so two
runs never wait on each other. Exits 0 always: any read that fails is no wait. pr_router.py's same-head rule (and
same_head_job.py) keep a job off only after an earlier run at the head FINISHED green; this is the in-flight case.

    same_head_compile_wait.py --repo OWNER/NAME --sha HEAD_SHA --run-id RUN_ID [--job-suffix NAME]
                              [--max-wait SECONDS] [--interval SECONDS]

Needs GH_TOKEN or GITHUB_TOKEN (public repository reads: no Actions scope). Tests:
tests/test_ci_same_head_compile_wait.py.
"""
from __future__ import annotations

import argparse
import concurrent.futures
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


def in_flight(repo: str, sha: str, run_id: int, suffix: str, get: Callable[[str], dict | None] = read) -> list[dict]:
    """The running jobs named ...SUFFIX of OLDER in-progress pull_request runs on SHA."""
    runs = get(f"/repos/{repo}/actions/runs?head_sha={sha}&status=in_progress&per_page=100") or {}
    older = [
        run for run in runs.get("workflow_runs") or []
        if run.get("event") == "pull_request" and isinstance(run.get("id"), int) and run["id"] < run_id
    ]
    if len(older) > 1:
        with concurrent.futures.ThreadPoolExecutor(max_workers=min(6, len(older))) as pool:
            job_lists = list(pool.map(
                lambda r: (get(f"/repos/{repo}/actions/runs/{r['id']}/jobs?filter=latest&per_page=100") or {}).get("jobs") or [],
                older,
            ))
    else:
        job_lists = [
            (get(f"/repos/{repo}/actions/runs/{r['id']}/jobs?filter=latest&per_page=100") or {}).get("jobs") or []
            for r in older
        ]
    found = []
    for run, jobs in zip(older, job_lists):
        for job in jobs:
            if str(job.get("name", "")).endswith(suffix) and job.get("status") == "in_progress":
                found.append({"id": job["id"], "run": run["id"], "name": job["name"], "url": job.get("html_url", "")})
    return found


def wait(repo: str, jobs: list[dict], max_wait: float, interval: float, get: Callable[[str], dict | None] = read,
         sleep: Callable[[float], None] = time.sleep, clock: Callable[[], float] = time.monotonic) -> str:
    """Wait until every job in JOBS has completed or MAX_WAIT passed; say which."""
    end = clock() + max_wait
    left = list(jobs)
    while left:
        if len(left) > 1:
            with concurrent.futures.ThreadPoolExecutor(max_workers=min(6, len(left))) as pool:
                statuses = list(pool.map(lambda j: get(f"/repos/{repo}/actions/jobs/{j['id']}"), left))
        else:
            statuses = [get(f"/repos/{repo}/actions/jobs/{left[0]['id']}")]
        done = []
        for job, now in zip(left, statuses):
            if now is None or now.get("status") == "completed":
                done.append(job)
                print(f"same-head compile wait: run {job['run']}'s compile ended "
                      f"({(now or {}).get('conclusion') or 'unread'})")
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
        print("same-head compile wait: no older run is compiling this head; no wait")
        return 0
    for job in jobs:
        print(f"same-head compile wait: run {job['run']} is compiling this head ({job['url']}); waiting for it, "
              f"at most {args.max_wait / 60:.0f} min, so this job reuses its green result")
    print(f"same-head compile wait: {wait(args.repo, jobs, args.max_wait, args.interval)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
