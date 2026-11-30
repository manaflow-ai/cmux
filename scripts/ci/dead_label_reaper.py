#!/usr/bin/env python3
"""Cancel Actions runs queued past a bound on a label no live runner carries.

2026-11-29, Leo: "yeah generally don't keep teh bullshit labels around anymore anywhere esp for jobs like we have our
own borgified stuff so just keep moving onto that we have our own schedulers and shit". A job had sat 236 min (later
324) on blacksmith-2vcpu-ubuntu-2404+cmux-row10-probe.

The live set is .github/live-runner-labels.txt, the same file tests/test_ci_runs_on_live_set.py lints workflows
against, read with the same rule: a label is dead when it is outside that set, starts with blacksmith-, or names a
probe. GitHub's self-hosted default labels (self-hosted, linux, x64, ...) are live too: every runner carries them.

A run is reaped when it has been queued at least MIN_AGE_MINUTES (default 24 h) and either
  - one of its queued jobs names a dead label (no runner can ever take it), or
  - it has no jobs at all (GitHub never materialised them; it will never start).
Everything else is preserved, including runs waiting on a live label however long: those are a capacity question
for the scheduler, not this reaper. Cancel falls back to force-cancel, which a jobless queued run often needs.

Env: GH_REPO (required), CLEANUP=true to act (else a dry run), MIN_AGE_MINUTES, MAX_ACTIONS (<= 200).
Uses the gh CLI, so it runs the same in the workflow (GH_TOKEN) and on a host whose gh goes through a broker.
"""

from __future__ import annotations

import datetime as dt
import json
import os
import subprocess
import sys
from pathlib import Path
from typing import Any, Callable

LIVE_FILE = Path(__file__).resolve().parents[2] / ".github" / "live-runner-labels.txt"
GITHUB_DEFAULT_LABELS = {"self-hosted", "linux", "macos", "windows", "x64", "arm64", "arm"}

Api = Callable[..., Any]


def live_set(path: Path = LIVE_FILE) -> set[str]:
    lines = path.read_text(encoding="utf-8").splitlines()
    return {l.strip() for l in lines if l.strip() and not l.lstrip().startswith("#")}


def is_dead(label: str, live: set[str]) -> bool:
    if label.lower() in GITHUB_DEFAULT_LABELS:
        return False
    return label not in live or label.startswith("blacksmith-") or "probe" in label


def parse_time(value: str) -> dt.datetime:
    return dt.datetime.fromisoformat(value.replace("Z", "+00:00"))


def classify(run: dict[str, Any], jobs: list[dict[str, Any]], live: set[str], *, now: dt.datetime,
             min_age_seconds: int) -> str | None:
    """Return why the run is reaped, or None to preserve it. Unknown facts preserve."""
    if run.get("status") != "queued" or not run.get("created_at"):
        return None
    if (now - parse_time(run["created_at"])).total_seconds() < min_age_seconds:
        return None
    if not jobs:
        return "no jobs"
    dead = sorted({l for j in jobs if j.get("status") == "queued" for l in j.get("labels") or [] if is_dead(l, live)})
    if dead:
        return "dead label " + "+".join(dead)
    return None


def gh_api(path: str, method: str = "GET") -> Any:
    cmd = ["gh", "api", "-X", method, path]  # -X GET keeps the query string a query
    try:
        proc = subprocess.run(cmd, capture_output=True, text=True, timeout=180)
    except subprocess.TimeoutExpired as error:
        raise RuntimeError(f"gh api {method} {path}: no answer in {error.timeout:.0f} s") from error
    if proc.returncode != 0:
        raise RuntimeError(f"gh api {method} {path}: {proc.stderr.strip()[-300:]}")
    return json.loads(proc.stdout) if proc.stdout.strip() else {}


def queued_runs(api: Api, repo: str) -> list[dict[str, Any]]:
    seen: dict[int, dict[str, Any]] = {}
    # Stop on an empty page or once total_count is read, never on a short page: a proxy may serve fewer than 100.
    for page in range(1, 31):
        payload = api(f"repos/{repo}/actions/runs?status=queued&per_page=100&page={page}")
        runs = payload.get("workflow_runs", [])
        for run in runs:
            seen[run["id"]] = run
        if not runs or len(seen) >= int(payload.get("total_count") or 0):
            break
    return sorted(seen.values(), key=lambda r: r.get("created_at", ""))


def run_jobs(api: Api, repo: str, run_id: int) -> list[dict[str, Any]]:
    return api(f"repos/{repo}/actions/runs/{run_id}/jobs?per_page=100").get("jobs", [])


def cancel(api: Api, repo: str, run_id: int) -> str:
    try:
        api(f"repos/{repo}/actions/runs/{run_id}/cancel", method="POST")
        return "cancel"
    except RuntimeError:
        api(f"repos/{repo}/actions/runs/{run_id}/force-cancel", method="POST")
        return "force-cancel"


def reap(api: Api, repo: str, live: set[str], *, cleanup: bool, min_age_seconds: int, max_actions: int,
         now: dt.datetime | None = None, out=print) -> tuple[int, int]:
    now = now or dt.datetime.now(dt.timezone.utc)
    cutoff = now - dt.timedelta(seconds=min_age_seconds)
    try:
        queued = queued_runs(api, repo)
    except RuntimeError as error:
        out(f"dead-label-reaper: could not list queued runs: {error}")
        return 0, 1
    old = [r for r in queued if r.get("created_at") and parse_time(r["created_at"]) <= cutoff]
    out(f"dead-label-reaper: {'CLEANUP' if cleanup else 'DRY-RUN'}; queued past bound={len(old)}; limit={max_actions}")
    acted = failures = 0
    for run in old:
        if acted >= max_actions:
            break
        try:
            reason = classify(run, run_jobs(api, repo, run["id"]), live, now=now, min_age_seconds=min_age_seconds)
        except RuntimeError as error:
            failures += 1
            out(f"failed run {run['id']}: {error}")
            continue
        if not reason:
            continue
        tag = f"run {run['id']} ({run.get('path', '?')} on {run.get('head_branch', '?')}, queued since {run['created_at']}, {reason})"
        if not cleanup:
            out(f"would cancel {tag}")
            acted += 1
            continue
        try:
            how = cancel(api, repo, run["id"])
            acted += 1
            out(f"{how} {tag}")
        except RuntimeError as error:
            failures += 1
            out(f"failed {tag}: {error}")
    out(f"dead-label-reaper: {'cancelled' if cleanup else 'would cancel'}={acted}; failures={failures}")
    return acted, failures


def main() -> int:
    repo = os.environ.get("GH_REPO") or os.environ.get("GITHUB_REPOSITORY")
    if not repo:
        print("dead-label-reaper: GH_REPO is required", file=sys.stderr)
        return 2
    try:
        min_age = int(os.environ.get("MIN_AGE_MINUTES", "1440"))
        max_actions = int(os.environ.get("MAX_ACTIONS", "100"))
    except ValueError:
        print("dead-label-reaper: MIN_AGE_MINUTES and MAX_ACTIONS must be integers", file=sys.stderr)
        return 2
    if min_age < 60 or not 1 <= max_actions <= 200:
        print("dead-label-reaper: MIN_AGE_MINUTES >= 60 and 1 <= MAX_ACTIONS <= 200", file=sys.stderr)
        return 2
    cleanup = os.environ.get("CLEANUP", "false").lower() in {"1", "true", "yes"}
    _, failures = reap(gh_api, repo, live_set(), cleanup=cleanup, min_age_seconds=min_age * 60,
                       max_actions=max_actions)
    return 1 if failures else 0


if __name__ == "__main__":
    raise SystemExit(main())
