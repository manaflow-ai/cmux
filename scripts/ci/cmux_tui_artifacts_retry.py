#!/usr/bin/env python3
"""Rerun the failed jobs of a completed, failed cmux-tui artifacts run.

A transient registry or R2 failure must not strand a tree key, so a failed run
gets up to two more attempts. A run cannot rerun itself while it is in
progress (GitHub answers 403 "This workflow is already running"), so the
cmux-tui-artifacts-retry workflow calls this after the run completes.
"Re-run failed jobs" also reruns the jobs that depend on them, so the publish
jobs are evaluated again.

Only tree-publishing runs (feat-cmux-next's workflow, with its tree preflight
job) are retried; main's own cmux-tui artifacts runs share the workflow name
and are left alone.

An immutable R2 conflict (annotation title immutable-r2-conflict, written by
scripts/ci/upload-r2-object.py) is never retried: a rebuild is not
byte-identical, so a retry cannot succeed. The run stays red and this script
names the job.

A build leg that failed on a rerun is not retried again. A rerun loses
attempt 1's runner pick, and on 2026-11-19 58 of the 67 build legs that
failed on a rerun died the same way (rustc killed by SIGKILL during the fat
LTO build), and attempts 2 and 3 together cost 3,096 runner-min and published
2 trees. A leg that ended cancelled or timed out is still retried (#42380).

A build leg that failed on a Rust compile error is not retried at all
(cmux_tui_tree_handoff.compile_error_failure): a rerun builds the same source
and fails on the same rustc error. The channel heal (#64931) and tree requests
hold the same way. An unreadable log is no evidence, and the run is retried as
before.

usage: cmux_tui_artifacts_retry.py --repo OWNER/NAME --run-id ID [--dry-run]
Needs GH_TOKEN with actions: write and checks: read.
"""
from __future__ import annotations
import os as _jd_os, sys as _jd_sys  # noqa: E402
_jd_sys.path.append(_jd_os.path.join(_jd_os.path.dirname(_jd_os.path.abspath(__file__))))
try:  # JOB_END_EPOCH: no rate-limit wait sleeps past the job's deadline
    import job_deadline  # noqa: E402
except ImportError:  # a sparse or one-file checkout without the sibling: the same check, inline
    class job_deadline:  # noqa: N801
        _real = __import__("time").sleep

        @staticmethod
        def sleep(want, what="a GitHub API call", *, reset_at=None, sleep=None, **_kw):
            import time as t
            fn = sleep or t.sleep
            end = int(float(_jd_os.environ.get("JOB_END_EPOCH") or 0))
            if fn is job_deadline._real and end and t.time() + want > end - 90:
                until = t.strftime("%H:%MZ", t.gmtime(reset_at or t.time() + want))
                print(f"::error title=GitHub rate limit::{what}: rate-limited until {until}; not waiting {int(want)}s: "
                      f"the job ends first (JOB_END_EPOCH). Rerun after {until}.", flush=True)
                raise SystemExit(1)
            fn(want)

import argparse
import concurrent.futures
from dataclasses import dataclass
import json
import re
import os
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from cmux_tui_tree_handoff import compile_error_failure  # noqa: E402
import gh_http  # noqa: E402

MAX_ATTEMPTS = 3
API_ATTEMPTS = 3
MAX_RATE_WAIT = 45
CONFLICT_TITLE = "immutable-r2-conflict"
TREE_PREFLIGHT_JOB = "cmux-tui tree preflight"
# A platform failure a rerun can outlast; anything else in a refusal is the commit's own (SAME_FAILURE_SKIP).
FLAKY_TEXT = re.compile(
    r"rate limit|too many requests|\bHTTP 5\d\d\b|server error|Bad Gateway|Service Unavailable|Gateway Time-?out|"
    r"lost communication|shutdown signal", re.IGNORECASE)
TREE_PUBLISH_JOBS = ("publish tree-addressed cmux-tui",)
# The reusable build workflow's legs: "build / build TARGET", "build-linux / build TARGET", and the
# macOS fallback's legs under its own caller job.
BUILD_LEG_MARK = " / build "
# QUEUED_LEG_STALL: cmux-tui-artifacts.yml's queued-leg watch fails this step, then cancels its run, when a build leg
# waited 15 min with no runner and no leg ran (scripts/ci/cmux_tui_queued_leg_watch.py). Its rerun is attempt 2, where
# the legs take the retry runner. 2026-12-10: the NIGHTLY's darwin leg sat 65 min queued on a label no runner took.
STALL_WATCH_JOB = "watch the build legs for a stalled queue"
STALL_WATCH_STEP = "Watch for a build leg queued past its bound"
STALL_BRANCHES = ("feat-cmux-next", "nightly-next")
# POOL_DISK_SHORT: scripts/ci/pool-disk-need.sh --r2 ends a build leg before its R2 restore when the pool VM has no
# room for the measured object (run 48855745452, 2026-12-11: a 5.36 GB delta on ~17 GiB free died "No space left on
# device"). That leg says nothing about the commit, so it reruns on another VM even past attempt 1.
POOL_DISK_SHORT = "pool-disk-short"


@dataclass(frozen=True)
class Decision:
    action: str  # "rerun-failed-jobs", "refuse" or "skip"
    reason: str


def stall_cancelled(jobs: list[dict]) -> bool:
    """Whether the queued-leg watch marked this run: its watch step failed (it cancels the run next)."""
    return any(job.get("name") == STALL_WATCH_JOB and any(
        st.get("name") == STALL_WATCH_STEP and st.get("conclusion") == "failure" for st in job.get("steps") or [])
        for job in jobs)


def vm_short(notes: list[dict]) -> bool:
    """Whether a job ended itself because its VM had no disk for it (POOL_DISK_SHORT), not on a build."""
    return any(note.get("title") == POOL_DISK_SHORT for note in notes)


def decide(run: dict, jobs: list[dict], annotations: dict[int, list[dict]], compile_red: bool = False) -> Decision:
    """Pure policy: what to do with one workflow run."""
    if (run.get("status") == "completed" and run.get("conclusion") == "cancelled" and run.get("event") == "push"
            and (run.get("head_branch") or "") in STALL_BRANCHES and stall_cancelled(jobs)):
        attempt = int(run.get("run_attempt") or 1)
        if attempt >= MAX_ATTEMPTS:
            return Decision("skip", f"attempt {attempt} reached the cap of {MAX_ATTEMPTS}")
        return Decision("rerun-failed-jobs", "the queued-leg watch cancelled it: a build leg waited past its bound "
                                             "with no runner; attempt 2 takes the retry runner")
    if run.get("status") != "completed" or run.get("conclusion") != "failure":
        return Decision("skip", f"run is {run.get('status')}/{run.get('conclusion')}, not a completed failure")
    # The pushes nightly-next promotes from; a red lane branch or PR is usually a real failure.
    branch = run.get("head_branch") or ""
    if run.get("event") != "push" or branch != "feat-cmux-next":
        return Decision("skip", f"{run.get('event')} on {branch or '?'}: only feat-cmux-next pushes are retried")
    # main's cmux-tui artifacts workflow has the same name but publishes no tree;
    # only feat-cmux-next's tree-publishing runs (they have this job) are retried.
    if not any(job.get("name") == TREE_PREFLIGHT_JOB for job in jobs):
        return Decision("skip", f"no {TREE_PREFLIGHT_JOB!r} job: not a tree-publishing run")
    # The macOS fallback publishes the tree while its Linux-cross legs stay red.
    # That is recovered unless the separate Mac delivery failed: a source tree
    # alone does not provide the signed per-commit file `app try` consumes.
    published = [job["name"] for job in jobs if job.get("name") in TREE_PUBLISH_JOBS and job.get("conclusion") == "success"]
    mac_delivery_failed = any(job.get("name") == "publish the Mac live update"
                              and job.get("conclusion") in ("failure", "cancelled", "timed_out")
                              for job in jobs)
    if published and not mac_delivery_failed:
        return Decision("skip", f"{published[0]} succeeded: the tree is published")
    attempt = int(run.get("run_attempt") or 1)
    if attempt >= MAX_ATTEMPTS:
        return Decision("skip", f"attempt {attempt} reached the cap of {MAX_ATTEMPTS}")
    # A job that its own timeout cancels ends `cancelled` in a run that ends `failure` (a cancelled run ends
    # `cancelled` and is skipped above), and "Re-run failed jobs" reruns it. 2026-11-13: run 43346255778's macOS
    # leg timed out, no job had failed, and the run was left as it was with its tree unpublished.
    failed = [job for job in jobs if job.get("conclusion") in ("failure", "cancelled", "timed_out")]
    if not failed:
        return Decision("skip", "no job failed (the failure is not a job failure)")
    if attempt >= 2:
        rebuilt_red = [job["name"] for job in failed
                       if job.get("conclusion") == "failure" and BUILD_LEG_MARK in (job.get("name") or "")
                       and not vm_short(annotations.get(job["id"], []))]
        if rebuilt_red:
            return Decision(
                "skip",
                "build leg failed on rerun attempt " + str(attempt) + ": " + ", ".join(rebuilt_red)
                + "; another rerun takes the same runner and fails the same way",
            )
    conflicts = [
        job["name"]
        for job in failed
        if any(note.get("title") == CONFLICT_TITLE for note in annotations.get(job["id"], []))
    ]
    if conflicts:
        return Decision(
            "refuse",
            "immutable R2 conflict in " + ", ".join(conflicts)
            + ": a rebuild is not byte-identical, so a retry cannot fix it",
        )
    if compile_red:
        return Decision(
            "skip",
            "a build leg failed on a Rust compile error: a rerun builds the same source and fails the same way",
        )
    # SAME_FAILURE_SKIP (as cmux_tui_tree_handoff.same_failure): a tree preflight that refused with a titled error
    # (an arm64-only commit manifest, an RC head that is a feat-cmux-next tip) refuses the same commit the same way.
    # Only a platform failure in its message (5xx, rate limit, lost runner) is worth another attempt.
    refused = [
        f"{job['name']} ({note.get('title')})"
        for job in failed
        if job.get("name") == TREE_PREFLIGHT_JOB and job.get("conclusion") == "failure"
        for note in annotations.get(job["id"], [])
        if note.get("annotation_level") == "failure" and note.get("title")
        and not FLAKY_TEXT.search(f"{note.get('title')} {note.get('message') or ''}")
    ]
    if refused:
        return Decision(
            "skip",
            "the tree preflight refused: " + ", ".join(refused)
            + "; a rerun of the same commit is refused the same way (SAME_FAILURE_SKIP)",
        )
    return Decision("rerun-failed-jobs", "failed: " + ", ".join(job["name"] for job in failed))


def _api(method: str, url: str, token: str) -> object:
    request = urllib.request.Request(
        url,
        method=method,
        headers={
            "Authorization": f"Bearer {token}",
            "Accept": "application/vnd.github+json",
            "X-GitHub-Api-Version": "2022-11-28",
        },
    )
    # A 403/429 with a rate-limit signal is the token's REST budget, not a missing permission
    # (the job holds actions: write, which includes read). Run 46120896444 (a49c3280) died on a
    # bare "HTTP Error 403" with no body printed, so the cause could not be told. Print the body,
    # and wait out a short limit instead of leaving the failed publish unretried.
    for attempt in range(1, API_ATTEMPTS + 1):
        try:
            _, body, _ = gh_http.request(request, 30, raise_errors=True)
            return json.loads(body) if body else None
        except urllib.error.HTTPError as err:
            detail = err.read().decode("utf-8", "replace")[:500]
            wait = _rate_limit_wait(err.code, err.headers, detail)
            print(f"{method} {url}: HTTP {err.code}: {detail}", file=sys.stderr)
            if wait is None or attempt == API_ATTEMPTS:
                raise
            print(f"rate limited; waiting {wait}s (try {attempt}/{API_ATTEMPTS})", file=sys.stderr)
            job_deadline.sleep(wait, "GitHub call (rate limit)")
    raise AssertionError("unreachable")


def _log_text(url: str, token: str) -> str | None:
    """A job log as text (urllib follows the redirect to the log blob), or None when it cannot be read."""
    request = urllib.request.Request(url, headers={"Authorization": f"Bearer {token}",
                                                   "X-GitHub-Api-Version": "2022-11-28"})
    try:
        _, body, _ = gh_http.request(request, 60, raise_errors=True)
        return body.decode("utf-8", "replace")
    except (urllib.error.URLError, OSError) as err:
        print(f"GET {url}: {err}", file=sys.stderr)
        return None


def _rate_limit_wait(code: int, headers, detail: str) -> int | None:
    """Seconds to wait when the response is a rate limit that clears within MAX_RATE_WAIT, else None."""
    if code not in (403, 429):
        return None
    retry_after = headers.get("Retry-After")
    reset = headers.get("X-RateLimit-Reset")
    if retry_after and retry_after.isdigit():
        wait = int(retry_after)
    elif headers.get("X-RateLimit-Remaining") == "0" and reset and reset.isdigit():
        wait = max(1, int(reset) - int(time.time()) + 1)
    elif "rate limit" in detail.lower():
        wait = 30
    else:
        return None
    return wait if wait <= MAX_RATE_WAIT else None


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--repo", required=True)
    parser.add_argument("--run-id", required=True, type=int)
    parser.add_argument("--dry-run", action="store_true", help="decide and print, never rerun")
    args = parser.parse_args(argv)
    token = os.environ.get("GH_TOKEN", "")
    if not token:
        print("GH_TOKEN is required", file=sys.stderr)
        return 2
    base = f"https://api.github.com/repos/{args.repo}"
    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as executor:
        run_fut = executor.submit(_api, "GET", f"{base}/actions/runs/{args.run_id}", token)
        jobs_fut = executor.submit(_api, "GET", f"{base}/actions/runs/{args.run_id}/jobs?filter=latest&per_page=100", token)
        run = run_fut.result()
        jobs = jobs_fut.result()["jobs"]
    failed_jobs = [job for job in jobs if job.get("conclusion") == "failure"]
    if len(failed_jobs) == 1:
        annotations = {
            failed_jobs[0]["id"]: _api("GET", f"{base}/check-runs/{failed_jobs[0]['id']}/annotations?per_page=100", token)
        }
    elif failed_jobs:
        with concurrent.futures.ThreadPoolExecutor(max_workers=min(8, len(failed_jobs))) as executor:
            futs = [
                (job["id"], executor.submit(_api, "GET", f"{base}/check-runs/{job['id']}/annotations?per_page=100", token))
                for job in failed_jobs
            ]
            annotations = {job_id: fut.result() for job_id, fut in futs}
    else:
        annotations = {}
    decision = decide(run, jobs, annotations)
    if decision.action == "rerun-failed-jobs":
        # Logs are read only when a rerun is about to happen: one GET per failed build leg.
        compile_red = compile_error_failure(jobs, lambda job: _log_text(f"{base}/actions/jobs/{job['id']}/logs", token))
        decision = decide(run, jobs, annotations, compile_red=compile_red)
    print(f"run {args.run_id} attempt {run.get('run_attempt')}: {decision.action} ({decision.reason})")
    if decision.action == "refuse":
        print(f"::error title=cmux-tui publish not retried::run {args.run_id}: {decision.reason}")
        return 1
    if decision.action == "rerun-failed-jobs" and not args.dry_run:
        _api("POST", f"{base}/actions/runs/{args.run_id}/rerun-failed-jobs", token)
        print(f"Reran the failed jobs of run {args.run_id}.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
