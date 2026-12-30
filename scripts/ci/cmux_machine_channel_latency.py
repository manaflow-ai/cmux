#!/usr/bin/env python3
"""Merge-to-channel minutes for feat-cmux-next merges: one harness for before and after (PR_HEAD_FAST_LANE).

For each of the newest feat-cmux-next commits it reports the minutes from the merge (the squash commit's
committer time, GitHub's merged_at) to the end of the first successful job that pointed the Cloud machine
channel at that commit or a newer one (a coalesced push carries the older merges): cmux-machine-channel.yml's
point-x86_64 / point-linux, or cmux-tui-artifacts.yml's point jobs. It names whether that run built (cargo)
or took the PR head's build.

    python3 scripts/ci/cmux_machine_channel_latency.py --recent 30 --skip 5

Read-only, stdlib only. GH_TOKEN, or `gh api` when it is unset (a lane VM's broker).
"""

from __future__ import annotations

import argparse
import concurrent.futures
import json
import math
import os
import statistics
import subprocess
import sys
import time
import urllib.request
from datetime import datetime
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
from ci_process_tree import run_bounded  # noqa: E402
import gh_http  # noqa: E402

REPO = "manaflow-ai/cmux"
BRANCH = "feat-cmux-next"
WORKFLOWS = ("cmux-machine-channel.yml", "cmux-tui-artifacts.yml")
POINT = "point the Cloud machine channel"


def api(path: str) -> object:
    token = os.environ.get("GH_TOKEN", "")
    if not token:
        # A lane VM's broker sheds reads when busy ("retry after Ns"): back off, bounded.
        for wait in (15, 30, 60, 120, 0):
            out = run_bounded(["gh", "api", f"repos/{REPO}/{path}"], capture_output=True, text=True, timeout=180)
            if out.returncode == 0:
                return json.loads(out.stdout)
            if "HTTP 404" in out.stderr:
                return {}  # a workflow file that no longer exists has no runs
            if "in the last 10 minutes" in out.stderr and wait:
                time.sleep(150)  # the broker's per-caller jobs-read window
                continue
            if "retry after" not in out.stderr or not wait:
                raise RuntimeError(out.stderr.strip()[:300])
            time.sleep(wait)
    req = urllib.request.Request(f"https://api.github.com/repos/{REPO}/{path}",
                                 headers={"Authorization": f"Bearer {token}", "Accept": "application/vnd.github+json"})
    _, body, _ = gh_http.request(req, 30, raise_errors=True)
    return json.loads(body)


_ORIG_API = api


def ts(s: str) -> datetime:
    return datetime.fromisoformat(s.replace("Z", "+00:00"))


def is_point(name: str) -> bool:
    return name.split(" / ")[-1].startswith(POINT)  # "... at this commit's x86_64 Linux build" is a point job


def is_build(name: str) -> bool:
    return name.split(" / ")[-1].startswith("build x86_64-unknown-linux-musl")


def workflow_ids() -> dict[int, str]:
    """Numeric ids of WORKFLOWS (by file name a workflow absent from main 404s; by id it lists)."""
    ids: dict[int, str] = {}
    first = api("actions/workflows?per_page=100&page=1") or {}
    wfs = first.get("workflows", [])
    ids.update({w["id"]: w["path"].rsplit("/", 1)[-1] for w in wfs if w["path"].rsplit("/", 1)[-1] in WORKFLOWS})
    if len(wfs) < 100 or len(ids) == len(WORKFLOWS):
        return ids
    total = first.get("total_count")
    if isinstance(total, int) and total > 100:
        last_page = min(10, math.ceil(total / 100))
        pages = list(range(2, last_page + 1))
        if len(pages) > 1:
            with concurrent.futures.ThreadPoolExecutor(max_workers=min(4, len(pages))) as pool:
                rest = list(pool.map(lambda p: (api(f"actions/workflows?per_page=100&page={p}") or {}).get("workflows", []), pages))
        else:
            rest = [(api(f"actions/workflows?per_page=100&page={pages[0]}") or {}).get("workflows", [])] if pages else []
        for batch in rest:
            ids.update({w["id"]: w["path"].rsplit("/", 1)[-1] for w in batch if w["path"].rsplit("/", 1)[-1] in WORKFLOWS})
            if len(batch) < 100 or len(ids) == len(WORKFLOWS):
                break
        return ids
    for page in range(2, 11):
        wfs = (api(f"actions/workflows?per_page=100&page={page}") or {}).get("workflows", [])
        ids.update({w["id"]: w["path"].rsplit("/", 1)[-1] for w in wfs if w["path"].rsplit("/", 1)[-1] in WORKFLOWS})
        if len(wfs) < 100 or len(ids) == len(WORKFLOWS):
            return ids
    return ids


def pointed_runs(since: datetime) -> dict[str, tuple]:
    """head sha -> (point job completed, workflow, run id, built here) for feat-cmux-next pushes since `since`."""
    wfs = list(workflow_ids().items())

    def _collect_workflow(item: tuple[int, str]) -> list[tuple[str, dict]]:
        wf_id, wf = item
        hits: list[tuple[str, dict]] = []
        for page in range(1, 41):  # about 130 push runs an hour: a day's window needs more than 10 pages
            runs = api(f"actions/workflows/{wf_id}/runs?branch={BRANCH}&event=push&per_page=100&page={page}").get(
                "workflow_runs", [])
            for run in runs:
                if ts(run["created_at"]) < since:
                    continue
                # A coalesced run skips build and point and ends within minutes: read jobs only of runs that worked.
                if (ts(run["updated_at"]) - ts(run.get("run_started_at") or run["created_at"])).total_seconds() < 360:
                    continue
                hits.append((wf, run))
            if not runs or ts(runs[-1]["created_at"]) < since:
                break
        return hits

    if len(wfs) > 1:
        with concurrent.futures.ThreadPoolExecutor(max_workers=len(wfs)) as pool:
            candidate_groups = list(pool.map(_collect_workflow, wfs))
    else:
        candidate_groups = [_collect_workflow(item) for item in wfs]
    candidates = [pair for group in candidate_groups for pair in group]

    def _read_jobs(pair: tuple[str, dict]) -> tuple[str, dict, list[dict]]:
        wf, run = pair
        jobs = api(f"actions/runs/{run['id']}/jobs?per_page=100").get("jobs", [])
        return wf, run, jobs

    max_job_workers = 8 if (os.environ.get("GH_TOKEN") or api is not _ORIG_API) else 2
    if len(candidates) > 1:
        with concurrent.futures.ThreadPoolExecutor(max_workers=min(max_job_workers, len(candidates))) as pool:
            job_rows = list(pool.map(_read_jobs, candidates))
    else:
        job_rows = [_read_jobs(pair) for pair in candidates]

    out: dict[str, tuple] = {}
    for wf, run, jobs in job_rows:
        ok = [j for j in jobs if j.get("conclusion") == "success"]
        built = any(is_build(j["name"]) for j in ok)
        for j in ok:
            if is_point(j["name"]) and j.get("completed_at"):
                done = ts(j["completed_at"])
                have = out.get(run["head_sha"])
                if have is None or done < have[0]:
                    out[run["head_sha"]] = (done, wf, run["id"], built)
    return out


def measure(commits: list[dict], pointed: dict[str, tuple]) -> list[dict]:
    """Each merge's minutes until the channel named it or a newer commit (the coalesced push that carried it)."""
    rows = []
    for i, c in enumerate(commits):
        merged = ts(c["commit"]["committer"]["date"])
        row = {"sha": c["sha"][:12], "merged": merged.isoformat(), "subject": c["commit"]["message"].splitlines()[0][:70]}
        best = None
        for later in commits[: i + 1]:  # newest first: index <= i is this commit or a descendant on the branch
            hit = pointed.get(later["sha"])
            if hit and (best is None or hit[0] < best[0]):
                best = (*hit, later["sha"])
        if best:
            row.update(pointed=best[0].isoformat(), minutes=round((best[0] - merged).total_seconds() / 60, 1),
                       workflow=best[1], run=best[2], via=best[4][:12],
                       path=("cargo here" if best[3] else "PR head build") + ("" if best[4] == c["sha"] else " (coalesced)"))
        rows.append(row)
    return rows


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--recent", type=int, default=30, help="the newest N feat-cmux-next commits")
    ap.add_argument("--skip", type=int, default=0, help="leave out the newest K (their channel may not have moved yet)")
    ap.add_argument("--json", action="store_true")
    args = ap.parse_args(argv)
    # Page the commits: feat-cmux-next takes about 130 merges an hour (2026-11-26), so one page of 100 reaches back
    # less than an hour, shorter than a channel cycle, and nearly every row read "not pointed".
    want = args.recent + args.skip
    commits: list[dict] = list(api(f"commits?sha={BRANCH}&per_page=100&page=1"))
    last_page = (want + 99) // 100
    if len(commits) >= 100 and len(commits) < want and last_page > 1:
        rest_pages = list(range(2, last_page + 1))
        if len(rest_pages) > 1:
            with concurrent.futures.ThreadPoolExecutor(max_workers=min(4, len(rest_pages))) as pool:
                rest = list(pool.map(lambda p: api(f"commits?sha={BRANCH}&per_page=100&page={p}"), rest_pages))
        else:
            rest = [api(f"commits?sha={BRANCH}&per_page=100&page={p}") for p in rest_pages]
        for got in rest:
            commits += got
            if len(got) < 100 or len(commits) >= want:
                break
    commits = commits[:want]
    since = min(ts(c["commit"]["committer"]["date"]) for c in commits)
    rows = measure(commits, pointed_runs(since))[args.skip:]
    if args.json:
        print(json.dumps(rows, indent=2))
    else:
        for r in rows:
            print(f"{r['sha']}  {r.get('minutes', '-'):>6}  {r.get('path', 'not pointed'):<26} {r.get('via', '')}  {r['subject']}")
    mins = [r["minutes"] for r in rows if "minutes" in r]
    if mins:
        print(f"p50 {statistics.median(mins):.1f} min, max {max(mins):.1f} over {len(mins)} pointed of {len(rows)}",
              file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
