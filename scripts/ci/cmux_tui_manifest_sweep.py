#!/usr/bin/env python3
"""Re-run the runs of feat-cmux-next commits whose tree is published but whose manifest is missing.

A run that defers its tree key to an owner builds nothing and writes its commit
manifest once the tree is published. The owner re-runs it after it publishes
(cmux_tui_tree_handoff.py --published), but GitHub refuses to re-run a run
still in progress. A deferring run that read the tree before the owner
published, and was still running when the owner looked, therefore ended with no
cmux-tui/<sha>/manifest.json while every check was green (review of
cmux#42580, F1).

This sweep is the post-publish 404 detector for that gap. mark-tree-commits
runs it on every feat-cmux-next push, after it writes the tree-commit markers.
It looks at the last WINDOW first-parent commits of this run's commit and of
the branch tip. A commit whose tree-commit marker exists (its tree is
published) and whose manifest answers 404 has its newest feat-cmux-next push
run re-run, if that run has completed. The re-run finds the tree published and
writes the manifest from it (adopt-commit-manifest). A run still in progress is
left for the next push's sweep, so nothing here waits (cx-urd.26: no runner
minutes spent waiting on owners). A run the coalesce job skipped (base-coalesce.yml: its
tree-preflight job was skipped) built no tree by design and would only be skipped again, or
build one it need not, so it is never re-run; its commit resolves through the readers'
fallback to the newest published tree. A run that started no jobs (GitHub could not parse its
workflow file, as from cmux#75631 until #75721 on 2026-12-06) cannot be re-run at all: GitHub
answers "cannot be rerun; its workflow file may be broken", and a dispatch at that commit reads
the same broken file. It is never re-run either; its commit resolves through the same fallback.
Only commits whose workflow has the
adopt-commit-manifest job are re-run: an older commit's re-run runs that
commit's workflow, which would rebuild on macOS or write nothing. The re-run is
that job's alone when it ran (cmux_tui_tree_handoff.rerun_manifest), not the
whole run's: a whole-run re-run of a feat-cmux-next push also re-ran this sweep,
its channel pointers and its nightly-next request.

usage: cmux_tui_manifest_sweep.py --repo OWNER/NAME [--window N] [--tip-branch B]
Needs GH_TOKEN with actions: write; GH_TOKEN_SPARE as cmux_tui_tree_handoff.py.
"""
from __future__ import annotations

import argparse
import concurrent.futures
import http.client
import json
import os
import subprocess
import sys
import time
from typing import Callable, Iterable, Mapping, Any
from urllib.error import URLError
from urllib.request import Request

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import cmux_tui_tree_handoff as handoff  # noqa: E402
import deadline_http  # noqa: E402

BASE = "https://files.cmux.com/cmux-tui"
WORKFLOW = ".github/workflows/cmux-tui-artifacts.yml"
# A commit whose workflow has this job writes its manifest on a re-run.
ADOPT_JOB = "\n  adopt-commit-manifest:\n"
_HTTP_POOL = deadline_http.ConnectionPool(max_per_host=12)


def cdn_status(url: str) -> int:
    """The HTTP status of a complete read, 0 when none came."""
    try:
        req = Request(f"{url}?sweep={int(time.time())}")
        fn = deadline_http.request
        if getattr(fn, "__module__", "") == deadline_http.__name__ and getattr(fn, "__name__", "") == "request":
            status, _, _ = _HTTP_POOL.request(req, 30)
        else:
            status, _, _ = fn(req, 30)
        return status
    except (URLError, http.client.HTTPException, OSError):
        return 0


def sweep(
    revs: Iterable[str],
    *,
    adopts: Callable[[str], bool],
    status: Callable[[str], int],
    find_run: Callable[[str], Mapping[str, Any] | None],
    rerun: Callable[[int], bool],
    coalesced: Callable[[int], bool] = lambda run_id: False,
    started_no_jobs: Callable[[int], bool] = lambda run_id: False,
    same_failure: Callable[[Mapping[str, Any]], str | None] = lambda run: None,
) -> tuple[list[str], list[str]]:
    """(the commits whose run was re-run, the problems that fail the step)."""
    rev_list = list(revs)
    if len(rev_list) > 1:
        with concurrent.futures.ThreadPoolExecutor(max_workers=min(12, len(rev_list))) as pool:
            tree_statuses = list(pool.map(lambda r: status(f"{BASE}/tree-commits/{r}.json"), rev_list))
    else:
        tree_statuses = [status(f"{BASE}/tree-commits/{r}.json") for r in rev_list]

    marked = [rev for rev, code in zip(rev_list, tree_statuses) if code == 200]
    if len(marked) > 1:
        with concurrent.futures.ThreadPoolExecutor(max_workers=min(12, len(marked))) as pool:
            manifest_statuses = list(pool.map(lambda r: status(f"{BASE}/{r}/manifest.json"), marked))
    else:
        manifest_statuses = [status(f"{BASE}/{r}/manifest.json") for r in marked]

    rerun_commits: list[str] = []
    problems: list[str] = []
    for rev, manifest in zip(marked, manifest_statuses):
        if manifest != 404:
            if manifest != 200:
                print(f"::warning::could not read the manifest of {rev[:12]} (HTTP {manifest or 'none'}); not judged this run")
            continue
        if not adopts(rev):
            print(f"{rev[:12]}: tree published, manifest missing; its workflow predates adopt-commit-manifest, not re-run")
            continue
        run = find_run(rev)
        if run is None:
            print(f"::warning title=commit manifest missing::{rev[:12]}: tree published, manifest missing, and no feat-cmux-next push run found")
            continue
        allowed, why = handoff.may_rerun(run, handoff.PUBLISHED_MAX_ATTEMPT)
        if not allowed:
            # In progress: its own adopt step or the next push's sweep covers it. Capped: say so, loudly.
            level = "notice" if run.get("status") != "completed" else "warning"
            print(f"::{level} title=commit manifest missing::{rev[:12]}: tree published, manifest missing; run {run['id']} not re-run: {why}")
            continue
        if started_no_jobs(int(run["id"])):
            print(f"{rev[:12]}: tree published, manifest missing; run {run['id']} started no jobs (its workflow file "
                  "could not be parsed), which GitHub cannot re-run; not re-run")
            continue
        if coalesced(int(run["id"])):
            print(f"{rev[:12]}: tree published, manifest missing; run {run['id']} was coalesced (tree-preflight skipped), not re-run")
            continue
        same = same_failure(run)
        if same:
            print(f"::notice title=re-run skipped::{rev[:12]}: tree published, manifest missing; run {run['id']} "
                  f"not re-run: {same}")
            continue
        if rerun(int(run["id"])):
            print(f"{rev[:12]}: tree published, manifest missing; re-ran run {run['id']} ({why}), which writes it")
            rerun_commits.append(rev)
        else:
            # A refused re-run (already running, or GitHub will not retry it) is not this job's failure: failing here
            # made this sweep's own run red, and that run was then re-run in turn (runs 48756431360, 48757528473).
            print(f"::warning title=commit manifest missing::could not re-run run {run['id']} of {rev[:12]}; the next "
                  "push's sweep reads it again")
    return rerun_commits, problems


def is_coalesced(jobs: Iterable[Mapping[str, Any]]) -> bool:
    """A coalesced run: its coalesce job (a reusable workflow's job, named 'coalesce / coalesce') ran and its
    tree-preflight job was skipped."""
    by_name = {str(job.get("name")): job.get("conclusion") for job in jobs}
    preflight = by_name.get("cmux-tui tree preflight")
    coalesce = [c for n, c in by_name.items() if n == "coalesce" or n.startswith("coalesce /")]
    return preflight == "skipped" and "success" in coalesce


def git_revs(window: int, tip_branch: str) -> list[str]:
    def rev_list(ref: str) -> list[str]:
        return subprocess.run(["git", "rev-list", "--first-parent", "-n", str(window), ref],
                              capture_output=True, text=True, check=True).stdout.split()

    revs = rev_list("HEAD")
    shallow = subprocess.run(["git", "rev-parse", "--is-shallow-repository"], capture_output=True, text=True).stdout.strip()
    depth = [f"--depth={window + 1}"] if shallow == "true" else []
    fetched = subprocess.run(["git", "fetch", "-q", "--no-tags", *depth, "origin", f"refs/heads/{tip_branch}"],
                             capture_output=True, text=True)
    if fetched.returncode == 0:
        revs += [rev for rev in rev_list("FETCH_HEAD") if rev not in revs]
    else:
        print(f"::warning::could not fetch {tip_branch}; sweeping this run's window only")
    return revs


def adopts(rev: str) -> bool:
    shown = subprocess.run(["git", "show", f"{rev}:{WORKFLOW}"], capture_output=True, text=True)
    return shown.returncode == 0 and ADOPT_JOB in shown.stdout


def push_run_lookup(repo: str, branch: str) -> Callable[[str], Mapping[str, Any] | None]:
    endpoint = f"repos/{repo}/actions/workflows/cmux-tui-artifacts.yml/runs?event=push&branch={branch}"
    recent_by_head: dict[str, Mapping[str, Any]] | None = None

    def find_run(rev: str) -> Mapping[str, Any] | None:
        nonlocal recent_by_head
        if recent_by_head is None:
            # The sweep's two windows overlap the same recent push runs. Load
            # their metadata once, only once a missing manifest needs a lookup.
            page = handoff._gh("api", f"{endpoint}&per_page=100")
            recent_by_head = {}
            if page.returncode == 0:
                for run in json.loads(page.stdout).get("workflow_runs") or []:
                    head = run["head_sha"]
                    previous = recent_by_head.get(head)
                    if previous is None or int(run["id"]) > int(previous["id"]):
                        recent_by_head[head] = run

        if rev in recent_by_head:
            return recent_by_head[rev]

        # A commit can be outside the Actions page or absent after a failed
        # page read. Retain the exact lookup so the sweep can still repair it.
        result = handoff._gh("api", f"{endpoint}&head_sha={rev}&per_page=5")
        if result.returncode != 0:
            raise RuntimeError(f"could not list the runs of {rev[:12]}: {result.stderr.strip()}")
        runs = json.loads(result.stdout).get("workflow_runs") or []
        return max(runs, key=lambda run: int(run["id"])) if runs else None

    return find_run


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--repo", required=True)
    parser.add_argument("--window", type=int, default=40)
    parser.add_argument("--tip-branch", default="feat-cmux-next")
    args = parser.parse_args(argv)
    if not os.environ.get("GH_TOKEN"):
        print("::error::the manifest sweep needs GH_TOKEN")
        return 2

    def rerun(run_id: int) -> bool:
        result, what = handoff.rerun_manifest(args.repo, run_id)
        print(f"run {run_id}: re-ran {what}")
        if result.returncode != 0:
            print(f"::warning::could not re-run run {run_id}: {result.stderr.strip()}")
        return result.returncode == 0

    jobs_by_run: dict[int, list[Mapping[str, Any]]] = {}

    def jobs(run_id: int) -> list[Mapping[str, Any]]:
        """The run's latest jobs, read once per run."""
        if run_id not in jobs_by_run:
            result = handoff._gh("api", f"repos/{args.repo}/actions/runs/{run_id}/jobs?filter=latest&per_page=100")
            if result.returncode != 0:
                raise RuntimeError(f"could not list the jobs of run {run_id}: {result.stderr.strip()}")
            jobs_by_run[run_id] = json.loads(result.stdout).get("jobs") or []
        return jobs_by_run[run_id]

    def coalesced(run_id: int) -> bool:
        """The run's tree-preflight job was skipped while its coalesce job succeeded (a later push of a window)."""
        return is_coalesced(jobs(run_id))

    def started_no_jobs(run_id: int) -> bool:
        """GitHub could not parse the run's workflow file, so it started no job and cannot be re-run."""
        return not jobs(run_id)

    try:
        rerun_commits, problems = sweep(git_revs(args.window, args.tip_branch), adopts=adopts,
                                        status=cdn_status, find_run=push_run_lookup(args.repo, args.tip_branch),
                                        rerun=rerun, coalesced=coalesced,
                                        started_no_jobs=started_no_jobs,
                                        same_failure=lambda run: handoff.same_failure(
                                            run, *handoff._job_reader(args.repo),
                                            prior_jobs=handoff.prior_attempt_jobs(args.repo)))
    except (RuntimeError, subprocess.CalledProcessError) as error:
        print(f"::error title=manifest sweep failed::{error}")
        return 1
    print(f"manifest sweep: {len(rerun_commits)} runs re-run")
    if problems:
        print(f"::error title=commit manifests missing::{'; '.join(problems)}")
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
