#!/usr/bin/env python3
"""Cancel queued Actions runs nobody will read: runs of a commit its branch has moved past.

Leo, 2026-11-19: "why are there even 20,000? What are the 20,000 [jobs] doing?" At 20:12Z 28,318 cmux jobs
were queued, 12,848 of them for commits a newer push on the same branch had already replaced. The janitors
that should shed them run on Blacksmith labels and queue behind what they would cancel, and
cmux main's queue_janitor.py reads 300 runs per status per sweep, so it never sees a backlog of thousands.

One sweep (.github/workflows/ci-shed-superseded-runs.yml, every 10 minutes on an owned runner):
  1. one `git ls-remote --heads` for every branch tip,
  2. every queued run, listing created= windows bisected until each holds at most 1,000 results
     (GitHub's cap on a filtered run listing),
  3. verdict() per run, then cancels (at most SHED_MAX_CANCELS, default 1500), SHED_CANCEL_SPACING_SECONDS
     apart (default 0.2) against secondary rate limits.

A run is cancelled only when every rule holds (verdict()):
  status queued, or in_progress with nothing running (unstarted(): every job of the latest attempt finished or
  queued with no runner and no step, read again right before every cancel, a queued run's too; at most SHED_MAX_JOB_READS, default 300,
  such runs read per sweep), so a cancel only ever stops jobs that never started; run_attempt 1, head in this repository, workflow
  name and path not nightly/dev/promote/release/testflight/app store/deploy/publish/sign, and then:
  - a lane branch (not master/release*/nightly*/gh-pages), event push, pull_request or workflow_run:
      superseded:  the branch tip is another commit,
      branch-gone: the branch no longer exists;
      retired-route: a pull_request run at the tip of a workflow in RETIRED_PR_ROUTES, created before its PR Mac
        jobs moved to another workflow (the queue it waits in serves no current run);
  - main or feat-cmux-next, event push only, not a workflow that publishes per commit (BASE_KEEP_PATHS),
    coalesces its own pushes in one concurrency group (BASE_SELF_COALESCING_PATHS) or
    answers every push since its last success (BASE_RANGE_PATHS):
      superseded-base: a newer push run of the same workflow (path) on the same branch is listed (queued or in
      progress), and no job of the run has finished or been claimed (base_started(): a started base run always
      finishes, or a workflow slower than the push rate never gets a verdict). The branch tip alone is not enough: a path-filtered workflow (cmux-mobile-ffi.yml) rarely has a
      run at the tip, so an unrelated merge shed its queued run before it took its concurrency slot, every time
      (runs 46232701513, 46233535519, 46234469660 on 2026-11-29: the FFI release never ran). The newest run of each
      workflow is never touched, so the newest head that workflow was asked about is always tested. What a skipped commit loses: its own run of that workflow. Workflows that diff a push against
      github.event.before (rust-workspaces, gallery-health) then never scope that commit's change on base; it was
      tested on its pull request's merge ref before landing, and a red it causes surfaces on a later head that
      touches the same files or on the nightly. A red is found by bisecting from the next tested head (as
      web_coalesce.py does) and fixed forward. Readers of base verdicts already skip a cancelled push run that ran
      no job (base_red_excuse.web_base_runs, next_batch's coalesced()).
A run at its branch's tip is kept whatever its pull request's state: a host sweep on 2026-11-19 found no queued
pull_request run at a tip without an open pull request, so that check would only cost reads.
Every cancel is one row in the step summary.

usage: shed_superseded_runs.py [--dry-run] [--max N] [--hours H] [--spacing S]
"""
from __future__ import annotations

import argparse
import base64
import concurrent.futures
import datetime as dt
import json
import os
import re
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Any, Callable

sys.path.insert(0, str(Path(__file__).resolve().parent))
import deadline_http  # noqa: E402
from ci_process_tree import run_bounded  # noqa: E402

_HTTP_POOL = deadline_http.ConnectionPool(max_per_host=8)

API = "https://api.github.com"
LIST_CAP = 1000  # GitHub answers a filtered run listing with at most this many results.
MIN_WINDOW = dt.timedelta(seconds=2)
MAX_DEPTH = 16

PROTECTED_BRANCH = re.compile(r"^(main|master|feat-cmux-next|release.*|nightly.*|rc/.*|rc-dry/.*|gh-pages)$")
PROTECTED_WORKFLOW = re.compile(
    r"web[-_ ]?validation|nightly|\bdev\b|dev[- ]build|promot|release|testflight|app ?store|deploy|publish|sign", re.I)
# Base branches whose queued push runs a newer push sheds too (Leo, 2026-11-19: "if we can cut ci by 50% and we
# need an extra fix forward on 5%, that's ok"). At 11:52Z on 2026-11-20, 2,921 queued Linux jobs sat on
# feat-cmux-next push runs a newer push had replaced. Only push runs: a base issue_comment, workflow_run, schedule
# or workflow_dispatch run answers one event, not one commit, so a newer push does not replace it.
BASE_BRANCHES = frozenset({"main", "feat-cmux-next"})
# Base push workflows that publish per commit and so keep every push's run, besides PROTECTED_WORKFLOW's names:
# cmux-tui artifacts uploads each feat-cmux-next commit's daemon and acpmux as immutable objects (hot-apply and the
# nightly train read them by commit).
BASE_KEEP_PATHS = frozenset({".github/workflows/cmux-tui-artifacts.yml"})
# Base push workflows that already coalesce their own pushes: backend.yml's feat-cmux-next push runs share one
# concurrency group (one running, the newest pending, an older pending one replaced by GitHub with no job made), so
# the sweep saves no runner minutes there and only starves it. Its first jobs wait for a cmux-linux runner; when that
# wait (about 9 min on 2026-12-06) is longer than the gap between pushes, every run was shed with nothing started
# (base_started() cannot help a run no runner has reached): no backend push run finished from 2026-12-05T16:49Z
# to 03:00Z the next day (runs 47588352679 to 47598225414, each cancelled by a sweep), production two days behind, and each shed run's cancelled
# deploy-staging job read as a red staging deploy in the production promote's soak window.
# cmux#80030 gave five range-checking base workflows the same one-running, newest-pending push group (each run checks
# every commit since its last verdict); a sweep cancelling the run that holds the group would starve them alike.
BASE_SELF_COALESCING_PATHS = frozenset({
    ".github/workflows/backend.yml",
    ".github/workflows/cmux-next-head-compile.yml",
    ".github/workflows/cmux-next-tip-compile.yml",
    ".github/workflows/cmux-next-base-linux.yml",
    ".github/workflows/cmux-next-live-code-seed.yml",
    ".github/workflows/cmux-next-fast-tier-seed.yml",
})
# Base push workflows whose run answers every push since their last success, not one commit, so a newer push does
# not replace it: cmux-next base autofix repairs all of that range and regenerates the settings and action exports at
# the newest tip, and every other run of it defers its Mac exports to one carrier run. On 2026-11-24 the carrier's
# "action exports (Mac)" job sat queued without a runner on a commit that was no longer the tip, each sweep
# cancelled it as superseded-base (run 45371841534 by sweep 45378739122), and no run completed after 20:04Z on
# 2026-11-23, so base's generated exports stayed stale for every push that added settings keys. The iPhone source
# scanners also read the complete current source tree, so their last successful path-triggered run covers later
# unrelated pushes; shedding that queued run (runs 47887325140 and 47887342388 on 2026-12-07) leaves the next source
# change without a scanner verdict.
BASE_RANGE_PATHS = frozenset({
    ".github/workflows/cmux-next-base-autofix.yml",
    ".github/workflows/ios-source-scanners-linux.yml",
})
# Lane events a newer push to the same branch replaces. workflow_run runs carry the triggering run's branch and
# head, so a follow-up of a replaced head (attribution, PR media) reads a commit nobody looks at any more.
LANE_EVENTS = ("push", "pull_request", "workflow_run")
# Pull request runs of a workflow whose PR Mac jobs moved elsewhere, created before the move: the run, even at its
# branch tip, asks for a Mac route no current run asks for. cmux#53487 (merged 2026-11-25T00:59:59Z) moved the PR
# fast tier and Swift gates to pr-pipeline.yml's mac job; at 01:20Z 191 jobs still waited on
# glaeda-side-std-xcode-26.6 for those old runs (median 39 min, oldest 143 min), 184 of 187 queued cmux-next runs
# predating the move, ahead of every newer job on that label. Shedding one stops only jobs that never started; the
# PR's next head (a push or land's base update) runs the new route. Leo, 2026-11-25: "do not catch-22 yourselves".
RETIRED_PR_ROUTES = {".github/workflows/cmux-next.yml": "2026-11-25T00:59:59Z"}
SHED_VERDICTS = ("superseded", "superseded-base", "superseded-base-stuck", "branch-gone", "retired-route")


class WindowTooDense(RuntimeError):
    """A GitHub created-at window cannot be listed without hitting its result cap."""


def unstarted(jobs: list[dict[str, Any]]) -> bool:
    """True when nothing of a run is running or claimed: every job of its latest attempt finished or is queued with
    no runner and no step. Cancelling such a run stops only jobs that never started; finished jobs keep results."""
    waiting = 0
    for job in jobs:
        status = job.get("status")
        if status == "completed":
            continue
        if status != "queued" or job.get("runner_id") or job.get("runner_name") or job.get("steps"):
            return False
        waiting += 1
    return waiting > 0


def base_started(jobs: list[dict[str, Any]] | None) -> bool:
    """True when a job of the run finished or was claimed: a base push run that got this far is never shed.

    Shedding such a run starves its workflow whenever pushes land faster than one run takes: each run gets
    partway, a newer push arrives, and the sweep cancels it while its next jobs wait for a runner. backend.yml's
    feat-cmux-next push runs were all cancelled from 06:28Z to 12:34Z on 2026-12-05 (run 47512106971 shed
    as superseded-base by sweep 47513346798 after its development deploy had finished), so base had no backend
    verdict for 13 hours. A started run finishes; the newest push still waits only for it."""
    return any(job.get("status") != "queued" or job.get("runner_id") or job.get("runner_name") or job.get("steps")
               for job in jobs or [])


# A started base push run that then waits on a runner holds its concurrency group. Base refs never cancel a started
# run (cmux#75047, lint_base_cancel.py), so the newest push waits behind it, and GitHub drops a job queued for a
# runner only after 24 h. Past this many minutes, with every unfinished job still queued unclaimed (each created at
# least that long ago) and a newer push run of the same workflow listed, the run is shed (superseded-base-stuck):
# only its never-started jobs stop, its finished jobs keep their results, and the newest push takes the group.
# SHED_BASE_STUCK_MINUTES=0 turns it off.
BASE_STUCK_MINUTES = float(os.environ.get("SHED_BASE_STUCK_MINUTES") or 120)


def _time(value: Any) -> dt.datetime | None:
    try:
        return dt.datetime.fromisoformat(str(value).replace("Z", "+00:00"))
    except ValueError:
        return None


def base_stuck(jobs: list[dict[str, Any]] | None, now: dt.datetime | None) -> bool:
    """True when nothing of the run runs and every job still waiting was created BASE_STUCK_MINUTES or more ago."""
    if not jobs or now is None or BASE_STUCK_MINUTES <= 0 or not unstarted(jobs):
        return False
    waiting = [_time(job.get("created_at")) for job in jobs if job.get("status") != "completed"]
    if not waiting or any(t is None for t in waiting):
        return False
    return (now - max(waiting)).total_seconds() >= BASE_STUCK_MINUTES * 60


def run_order(run: dict[str, Any]) -> tuple[str, int]:
    return (run.get("created_at") or "", int(run.get("id") or 0))


def newest_base_runs(runs: list[dict[str, Any]]) -> dict[tuple[str, str], tuple[str, int]]:
    """(branch, workflow path) -> run_order() of the newest listed base push run: what superseded-base compares to."""
    newest: dict[tuple[str, str], tuple[str, int]] = {}
    for run in runs:
        branch = run.get("head_branch") or ""
        if branch not in BASE_BRANCHES or run.get("event") != "push":
            continue
        key = (branch, run.get("path") or "")
        if key not in newest or run_order(run) > newest[key]:
            newest[key] = run_order(run)
    return newest


def verdict(run: dict[str, Any], repo: str, tips: dict[str, str],
            jobs: dict[int, list[dict[str, Any]]] | None = None,
            newest: dict[tuple[str, str], tuple[str, int]] | None = None,
            now: dt.datetime | None = None) -> str:
    """Why RUN is kept ("keep:...") or cancelled (one of SHED_VERDICTS). Pure: no I/O.

    tips maps branch name -> tip sha from `git ls-remote --heads`. jobs maps run id -> its latest attempt's jobs,
    read only for in_progress runs that would otherwise be shed: such a run is shed only when unstarted(). newest is
    newest_base_runs() of every listed run: a base run is shed only behind a newer run of its own workflow."""
    status = run.get("status")
    if status == "in_progress":
        listed = (jobs or {}).get(run.get("id"))
        if listed is None:
            return "keep:status-in_progress"
        if not unstarted(listed):
            return "keep:running"
    elif status != "queued":
        return f"keep:status-{status}"
    if (run.get("run_attempt") or 1) > 1:
        return "keep:attempt"
    event = run.get("event")
    branch = run.get("head_branch") or ""
    base = branch in BASE_BRANCHES
    if event not in (("push",) if base else LANE_EVENTS):
        return f"keep:event-{event}"
    if (run.get("head_repository") or {}).get("full_name") != repo:
        return "keep:fork"
    if not branch or (PROTECTED_BRANCH.match(branch) and not base):
        return "keep:protected-branch"
    if PROTECTED_WORKFLOW.search(run.get("name") or "") or PROTECTED_WORKFLOW.search(run.get("path") or ""):
        return "keep:protected-workflow"
    if base and run.get("path") in BASE_KEEP_PATHS:
        return "keep:publishes-per-commit"
    if base and run.get("path") in BASE_SELF_COALESCING_PATHS:
        return "keep:coalesces-its-own-pushes"
    if base and run.get("path") in BASE_RANGE_PATHS:
        return "keep:answers-every-push-since"
    tip = tips.get(branch)
    if tip is None:
        return "keep:base-unread" if base else "branch-gone"
    if tip != run.get("head_sha"):
        if not base:
            return "superseded"
        newer = (newest or {}).get((branch, run.get("path") or ""), ("", 0)) > run_order(run)
        listed = (jobs or {}).get(run.get("id"))
        if base_started(listed):
            return "superseded-base-stuck" if newer and base_stuck(listed, now) else "keep:base-started"
        if newer:
            return "superseded-base"
        return "keep:newest-of-workflow"
    retired = RETIRED_PR_ROUTES.get(run.get("path") or "")
    if not base and event == "pull_request" and retired and (run.get("created_at") or "9") < retired:
        return "retired-route"
    return f"keep:current-{event}"


def needs_jobs(runs: list[dict[str, Any]], repo: str, tips: dict[str, str], cap: int) -> list[dict[str, Any]]:
    """The in_progress runs, oldest first and at most cap, that verdict() would shed if they were still queued:
    the only runs whose jobs this sweep reads."""
    out = []
    newest = newest_base_runs(runs)
    for run in sorted({r["id"]: r for r in runs}.values(), key=lambda r: (r.get("created_at") or "", r["id"])):
        if (run.get("status") == "in_progress"
                and verdict({**run, "status": "queued"}, repo, tips, newest=newest) in SHED_VERDICTS):
            out.append(run)
    return out[:max(0, cap)]


def plan(runs: list[dict[str, Any]], repo: str, tips: dict[str, str], max_cancels: int,
         jobs: dict[int, list[dict[str, Any]]] | None = None, now: dt.datetime | None = None
         ) -> tuple[list[tuple[dict[str, Any], str]], dict[str, int]]:
    """Cancels for this sweep, oldest first and at most max_cancels, plus a count per verdict."""
    unique = {run["id"]: run for run in runs}
    counts: dict[str, int] = {}
    picks: list[tuple[dict[str, Any], str]] = []
    newest = newest_base_runs(list(unique.values()))
    for run in sorted(unique.values(), key=lambda r: (r.get("created_at") or "", r["id"])):
        why = verdict(run, repo, tips, jobs, newest, now)
        counts[why] = counts.get(why, 0) + 1
        if why in SHED_VERDICTS:
            picks.append((run, why))
    return picks[:max(0, max_cancels)], counts


def windows(since: dt.datetime, until: dt.datetime,
            total: Callable[[dt.datetime, dt.datetime], int]) -> list[tuple[dt.datetime, dt.datetime]]:
    """Split since..until (inclusive, whole seconds) until each window's total(...) is at most LIST_CAP."""
    out: list[tuple[dt.datetime, dt.datetime]] = []
    stack = [(since, until, 0)]
    while stack:
        lo, hi, depth = stack.pop()
        count = total(lo, hi)
        if count <= LIST_CAP:
            out.append((lo, hi))
            continue
        if hi - lo < MIN_WINDOW or depth >= MAX_DEPTH:
            raise WindowTooDense(
                f"created-at window {lo:%Y-%m-%dT%H:%M:%SZ}..{hi:%Y-%m-%dT%H:%M:%SZ} "
                f"still has {count} queued runs after {depth} bisections"
            )
        mid = lo + (hi - lo) / 2
        mid = mid.replace(microsecond=0)
        stack.append((mid + dt.timedelta(seconds=1), hi, depth + 1))
        stack.append((lo, mid, depth + 1))
    return out


def parse_ls_remote(text: str) -> dict[str, str]:
    tips: dict[str, str] = {}
    for line in text.splitlines():
        sha, _, ref = line.partition("\t")
        if ref.startswith("refs/heads/"):
            tips[ref.removeprefix("refs/heads/")] = sha.strip()
    return tips


class GitHub:
    def __init__(self, repo: str, token: str) -> None:
        self.repo = repo
        self.token = token
        self.calls = 0
        self._lock = threading.Lock()
        self.headers = {
            "Accept": "application/vnd.github+json",
            "Authorization": f"Bearer {token}",
            "X-GitHub-Api-Version": "2022-11-28",
            "User-Agent": "cmux-ci-shed-superseded-runs",
        }
        self._totals: dict[str, dict[str, Any]] = {}

    def request(self, method: str, path: str) -> Any:
        for attempt in range(4):
            with self._lock:
                self.calls += 1
            req = urllib.request.Request(API + path, headers=self.headers, method=method)
            try:
                status, raw, headers = _HTTP_POOL.request(req, 30)
            except (urllib.error.URLError, TimeoutError) as error:
                if attempt < 3:
                    time.sleep(5)
                    continue
                reason = getattr(error, "reason", error)
                raise RuntimeError(f"{method} {path.split('?')[0]} failed ({reason})") from error
            if status < 400:
                return json.loads(raw) if raw else {}
            body = raw.decode(errors="replace")[:300]
            secondary = status in (403, 429) and "secondary" in body.lower()
            if secondary or status in (502, 503, 504):
                time.sleep(min(60, int(headers.get("Retry-After") or 0) or 10 * (attempt + 1)))
                continue
            raise RuntimeError(f"{method} {path.split('?')[0]} failed ({status}): {body}")
        raise RuntimeError(f"{method} {path.split('?')[0]} kept failing")

    def _page(self, lo: dt.datetime, hi: dt.datetime, page: int, status: str = "queued") -> dict[str, Any]:
        rng = f"{lo:%Y-%m-%dT%H:%M:%SZ}..{hi:%Y-%m-%dT%H:%M:%SZ}"
        query = urllib.parse.urlencode({"status": status, "per_page": 100, "page": page, "created": rng})
        return self.request("GET", f"/repos/{self.repo}/actions/runs?{query}")

    def queued_total(self, lo: dt.datetime, hi: dt.datetime, status: str = "queued") -> int:
        payload = self._page(lo, hi, 1, status)
        with self._lock:
            self._totals[f"{status}|{lo}|{hi}"] = payload  # page 1 is reused by queued_runs: bisection costs no read
        return int(payload.get("total_count") or 0)

    def queued_runs(self, since: dt.datetime, until: dt.datetime,
                    status: str = "queued") -> tuple[list[dict[str, Any]], int]:
        runs: list[dict[str, Any]] = []
        failed = 0
        try:
            pieces = windows(since, until, lambda a, b: self.queued_total(a, b, status))
        except WindowTooDense as error:
            # Never cancel from a partial view: a dense second would otherwise be capped at 1,000
            # results and make the rest of that queue invisible to the policy.
            print(f"::warning::{error}; skipping this sweep", file=sys.stderr)
            return [], 1
        rest_tasks: list[tuple[dt.datetime, dt.datetime, int]] = []
        for lo, hi in pieces:
            with self._lock:
                first = self._totals.pop(f"{status}|{lo}|{hi}", None)
            if first is None:
                first = self._page(lo, hi, 1, status)
            batch = first.get("workflow_runs") or []
            runs += batch
            pages = min(LIST_CAP // 100, (int(first.get("total_count") or 0) + 99) // 100)
            if len(batch) >= 100 and pages > 1:
                for page in range(2, pages + 1):
                    rest_tasks.append((lo, hi, page))

        def _fetch_rest(task: tuple[dt.datetime, dt.datetime, int]) -> tuple[list[dict[str, Any]], int]:
            lo, hi, page = task
            try:
                return (self._page(lo, hi, page, status).get("workflow_runs") or []), 0
            except RuntimeError as error:
                print(f"::warning::{error}", file=sys.stderr)
                return [], 1

        if len(rest_tasks) > 1:
            with concurrent.futures.ThreadPoolExecutor(max_workers=min(6, len(rest_tasks))) as pool:
                for batch, err in pool.map(_fetch_rest, rest_tasks):
                    runs += batch
                    failed += err
        elif rest_tasks:
            batch, err = _fetch_rest(rest_tasks[0])
            runs += batch
            failed += err
        return runs, failed

    def cancel(self, run_id: int) -> None:
        self.request("POST", f"/repos/{self.repo}/actions/runs/{run_id}/cancel")

    def run_jobs(self, run_id: int) -> list[dict[str, Any]] | None:
        """The latest attempt's jobs, or None when unread or past one page (then the run is kept)."""
        try:
            payload = self.request("GET", f"/repos/{self.repo}/actions/runs/{run_id}/jobs?filter=latest&per_page=100")
        except RuntimeError as error:
            print(f"::warning::{error}", file=sys.stderr)
            return None
        jobs = payload.get("jobs") or []
        return jobs if int(payload.get("total_count") or 0) == len(jobs) else None

    def branch_tips(self) -> dict[str, str]:
        auth = base64.b64encode(f"x-access-token:{self.token}".encode()).decode()
        env = {**os.environ, "GIT_CONFIG_COUNT": "1", "GIT_CONFIG_KEY_0": "http.extraheader",
               "GIT_CONFIG_VALUE_0": f"AUTHORIZATION: basic {auth}", "GIT_TERMINAL_PROMPT": "0"}
        last = ""
        for _ in range(3):
            proc = run_bounded(["git", "ls-remote", "--heads", f"https://github.com/{self.repo}.git"],
                                  capture_output=True, text=True, env=env, timeout=120)
            tips = parse_ls_remote(proc.stdout) if proc.returncode == 0 else {}
            if tips:
                return tips
            last = proc.stderr.strip()[:200]
            time.sleep(10)
        raise SystemExit(f"git ls-remote failed: {last}")


def summary_line(text: str) -> None:
    print(text)
    path = os.environ.get("GITHUB_STEP_SUMMARY")
    if path:
        with Path(path).open("a", encoding="utf-8") as handle:
            handle.write(text + "\n")


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--dry-run", action="store_true", default=os.environ.get("DRY_RUN") == "true")
    ap.add_argument("--max", type=int, default=int(os.environ.get("SHED_MAX_CANCELS") or 1500))
    ap.add_argument("--hours", type=float, default=float(os.environ.get("SHED_LOOKBACK_HOURS") or 72))
    ap.add_argument("--spacing", type=float, default=float(os.environ.get("SHED_CANCEL_SPACING_SECONDS") or 0.2))
    ap.add_argument("--max-job-reads", type=int, default=int(os.environ.get("SHED_MAX_JOB_READS") or 300))
    args = ap.parse_args(argv)
    repo = os.environ["GH_REPO"]
    gh = GitHub(repo, os.environ["GH_TOKEN"])

    # `now` is taken before the tips are read and bounds the listing, so every listed run was created before
    # the ls-remote: a branch missing from it was deleted, and a tip that differs is a newer push.
    now = dt.datetime.now(dt.timezone.utc).replace(microsecond=0)
    tips = gh.branch_tips()
    since = now - dt.timedelta(hours=args.hours)
    # A started run whose remaining jobs all wait for a runner (a light gate job finished, nothing running) holds
    # most of a superseded commit's queued jobs: read queued and in_progress listings concurrently.
    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
        queued_fut = pool.submit(gh.queued_runs, since, now)
        active_fut = pool.submit(gh.queued_runs, since, now, "in_progress")
        runs, failed_pages = queued_fut.result()
        active, failed_active = active_fut.result()
    jobs: dict[int, list[dict[str, Any]]] = {}
    # needs_jobs reads the queued runs too: a queued newer run of a workflow is what supersedes a base run.
    to_inspect = needs_jobs(runs + active, repo, tips, args.max_job_reads)
    if len(to_inspect) == 1:
        listed = gh.run_jobs(to_inspect[0]["id"])
        if listed is not None:
            jobs[to_inspect[0]["id"]] = listed
    elif to_inspect:
        with concurrent.futures.ThreadPoolExecutor(max_workers=min(8, len(to_inspect))) as pool:
            futs = [(run["id"], pool.submit(gh.run_jobs, run["id"])) for run in to_inspect]
            for run_id, fut in futs:
                listed = fut.result()
                if listed is not None:
                    jobs[run_id] = listed
    runs += active
    failed_pages += failed_active
    picks, counts = plan(runs, repo, tips, args.max, jobs, now)
    eligible = sum(n for why, n in counts.items() if why in SHED_VERDICTS)
    if failed_pages:
        # A failed page leaves the listing incomplete.  Keep the evidence in the summary, but do not
        # act on a partial queue snapshot where a newer run could have been omitted.
        picks = []
        eligible = 0
        summary_line("::warning::queued run listing was incomplete; no runs will be cancelled")

    summary_line(f"## Shed queued runs on superseded heads{' (dry run)' if args.dry_run else ''}\n")
    summary_line(f"{len({r['id'] for r in runs})} queued or in-progress runs read ({failed_pages} listing pages "
                 f"failed, {len(jobs)} job lists read), {len(tips)} branches; {eligible} to shed, cap {args.max}.\n")
    summary_line("| verdict | runs |\n|---|---|")
    for why, n in sorted(counts.items(), key=lambda kv: -kv[1]):
        summary_line(f"| {why} | {n} |")
    summary_line("\n| run | workflow | event | branch | sha | created | why | result |\n|---|---|---|---|---|---|---|---|")
    done = errors = 0
    for run, why in picks:
        result = "dry run"
        if not args.dry_run:
            # Read again right before the cancel: a runner may have taken a job since the first read. A run listed
            # `queued` is read too: its listed status is no proof nothing of it runs. cmux run 45904512885
            # (cloud-move-kill.yml, PR #51760) listed queued at 22:58Z on 2026-11-26 while its cut and pause-src
            # drills ran mid-move on runners, and this sweep cancelled it as superseded (as hq stale-runs did run
            # 45896711769 at 22:28Z): the drills uploaded nothing.
            fresh = gh.run_jobs(run["id"])
            if (fresh is None or not unstarted(fresh) or (why == "superseded-base" and base_started(fresh))
                    or (why == "superseded-base-stuck" and not base_stuck(fresh, dt.datetime.now(dt.timezone.utc)))):
                summary_line(f"| {run['id']} | | | | | | {why} | kept: a job started since the first read |")
                continue
        if not args.dry_run:
            try:
                gh.cancel(run["id"])
                done += 1
                result = "cancelled"
            except RuntimeError as error:
                errors += 1
                result = f"error: {str(error)[:80]}"
                if "rate limit" in str(error).lower() and "secondary" not in str(error).lower():
                    summary_line(f"| {run['id']} | | | | | | {why} | {result} (stopping) |")
                    break
            time.sleep(args.spacing)
        summary_line(f"| [{run['id']}]({run.get('html_url', '')}) | {(run.get('name') or '').replace('|', '/')} "
                     f"| {run.get('event')} | {run.get('head_branch')} | {(run.get('head_sha') or '')[:10]} "
                     f"| {run.get('created_at')} | {why} | {result} |")
    summary_line(f"\ncancelled {done}, errors {errors}, candidates {eligible}, API calls {gh.calls}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
