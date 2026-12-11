#!/usr/bin/env python3
"""Fill idle nightly-next signer slots with parallel candidates of nightly-next's head.

Why (Leo, 2026-12-07, paraphrased): we can't keep relying on a single nightly run to pass and hoping it does.
On 2026-12-07 the tick said "1 of 3 nightly-next slots busy", but it promoted nothing. No newer feat-cmux-next
commit had a published cmux-tui tree and a golden Release compile yet. So two signer Macs sat idle, and the
feed hung on one build on an overloaded host.

The tick runs this script after its promotion walk, and only when that walk requested nothing. It starts
nightly.yml's last loop retry on nightly-next (`-f nightly_next_loop_retry=2`). That retry builds the head at
once, and its signer pick takes a free signer Mac. The first candidate to pass publishes. A later one that
finds the build already published stops at its recheck.

It starts nothing when any of these holds:
- nightly-next's head is already published;
- --slots or more loop runs are open;
- the head already has --max-per-sha runs, failed ones included, so a head that is broken in code does not
  loop;
- the newest loop run started less than --spacing-minutes ago;
- a run of the head started less than DEDUPE_MINUTES ago (Leo, 2026-12-08: "id rather we just deduplicate by like
  15 minutes"). On 2026-12-08 run 48042129390 of 3fc62c3a was at its notarize step when this script started two
  more of it (48046329979 at 11:05Z, 48047874038 at 11:15Z), and 29ebc387 got two the same way (09:54Z, 10:02Z).
  After 15 minutes a parallel candidate of the same head is allowed again;
- a run of the head has its build signed and is notarizing or publishing (NOTARIZE_STEP started in its open
  nightly-next-one): it has passed compile and signing, so a second build of it cannot publish first and only takes
  a signer a newer commit could use (Leo, 2026-12-08: "OVERLAP NOW"; 48042129390 of 3fc62c3a was at that step when
  the candidates of 11:05Z and 11:15Z started).

It starts at most one run per tick. Any read failure starts nothing.
"""
from __future__ import annotations

import argparse
import datetime as dt
import json
import subprocess
import sys
from typing import Any, Callable, Mapping, Sequence

LOOP_EVENTS = ("push", "workflow_dispatch")
# published-build runs only after the publish job wrote the feed and was not refused or left its slot; the
# "Finish a published nightly-next build" dispatch starts only after a publication. nightly-next-one alone is not
# proof: it also succeeds when it leaves its slot.
PUBLISH_JOBS = ("published-build",)
# No second run of a head within this many minutes of the newest one (Leo, 2026-12-08: "id rather we just
# deduplicate by like 15 minutes").
DEDUPE_MINUTES = 15
FINISH_TITLE = "Finish a published nightly-next build"
ONE_JOB = "nightly-next-one"
NOTARIZE_STEP = "Notarize app ticket through final DMG"


def is_finish(run: Mapping[str, Any]) -> bool:
    return str(run.get("display_title") or "").startswith(FINISH_TITLE)


def gh_api(path: str) -> Any:
    out = subprocess.run(["gh", "api", path], check=True, capture_output=True, text=True, timeout=60).stdout
    return json.loads(out)


def parse_time(value: str) -> dt.datetime:
    return dt.datetime.fromisoformat(value.replace("Z", "+00:00"))


def published(head: str, runs: Sequence[Mapping[str, Any]], jobs_of: Callable[[int], Sequence[Mapping[str, Any]]]) -> bool:
    """Whether head already went out: a finish dispatch of it, or a run of it whose published-build passed.

    The run's own status and conclusion do not matter (2026-12-07: run 47743911544 published 3b0be01 at 04:38Z
    and was still running its tail at 05:02Z, so the fill started a repeat of a published build on a signer)."""
    at_head = [run for run in runs if run.get("head_sha") == head]
    if any(is_finish(run) for run in at_head):
        return True
    for run in at_head:
        if any(job.get("name") in PUBLISH_JOBS and job.get("conclusion") == "success" for job in jobs_of(int(run["id"]))):
            return True
    return False


def notarizing(head: str, runs: Sequence[Mapping[str, Any]],
               jobs_of: Callable[[int], Sequence[Mapping[str, Any]]]) -> int | None:
    """The id of an open run of head whose nightly-next-one is running at or past NOTARIZE_STEP, else None."""
    for run in runs:
        if run.get("head_sha") != head or run.get("status") == "completed" or is_finish(run):
            continue
        for job in jobs_of(int(run["id"])):
            if job.get("name") == ONE_JOB and job.get("status") == "in_progress" and any(
                    step.get("name") == NOTARIZE_STEP and step.get("status") in ("in_progress", "completed")
                    for step in job.get("steps") or []):
                return int(run["id"])
    return None


def decide(head: str, runs: Sequence[Mapping[str, Any]], jobs_of: Callable[[int], Sequence[Mapping[str, Any]]],
           slots: int, max_per_sha: int, spacing_minutes: float, now: dt.datetime) -> tuple[bool, str]:
    if published(head, runs, jobs_of):
        return False, f"nightly-next's head {head[:12]} is already published"
    # A finish dispatch takes no signer: it is not a loop run.
    loop = [run for run in runs if run.get("event") in LOOP_EVENTS and not is_finish(run)]
    open_runs = [run for run in loop if run.get("status") != "completed"]
    if slots < 2:
        return False, f"NIGHTLY_NEXT_SLOTS is {slots}: one slot, nothing runs beside it"
    if len(open_runs) >= slots:
        return False, f"{len(open_runs)} of {slots} slots hold an open loop run"
    at_head = [run for run in loop if run.get("head_sha") == head]
    if len(at_head) >= max_per_sha:
        return False, f"nightly-next's head {head[:12]} already has {len(at_head)} runs (cap {max_per_sha})"
    newest_at_head = max((parse_time(str(run["created_at"])) for run in at_head if run.get("created_at")), default=None)
    if newest_at_head is not None and (now - newest_at_head).total_seconds() < DEDUPE_MINUTES * 60:
        return False, (f"a run of {head[:12]} started {int((now - newest_at_head).total_seconds() / 60)} min ago "
                       f"(dedupe {DEDUPE_MINUTES} min)")
    finishing = notarizing(head, loop, jobs_of)
    if finishing is not None:
        return False, f"run {finishing} of {head[:12]} is notarizing; a second build of it cannot publish first"
    newest = max((parse_time(str(run["created_at"])) for run in loop if run.get("created_at")), default=None)
    if newest is not None and (now - newest).total_seconds() < spacing_minutes * 60:
        return False, f"the newest loop run started {int((now - newest).total_seconds())}s ago (spacing {spacing_minutes:g} min)"
    return True, (f"{len(open_runs)} of {slots} slots busy and no newer commit promotable: "
                  f"a parallel candidate of {head[:12]} ({len(at_head)} run(s) of it so far)")


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--repo", required=True)
    parser.add_argument("--slots", type=int, required=True)
    parser.add_argument("--max-per-sha", type=int, default=4)
    parser.add_argument("--spacing-minutes", type=float, default=5)
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args(argv)
    try:
        head = gh_api(f"repos/{args.repo}/git/ref/heads/nightly-next")["object"]["sha"]
        runs = gh_api(f"repos/{args.repo}/actions/workflows/nightly.yml/runs?branch=nightly-next&per_page=30")["workflow_runs"]
        go, why = decide(head, runs,
                         lambda run_id: gh_api(f"repos/{args.repo}/actions/runs/{run_id}/jobs?filter=latest&per_page=100")["jobs"],
                         args.slots, args.max_per_sha, args.spacing_minutes, dt.datetime.now(dt.timezone.utc))
    except Exception as error:  # noqa: BLE001 - a read failure starts nothing
        print(f"::warning title=nightly-next fill::read failed ({type(error).__name__}: {str(error)[:200]}); nothing started")
        return 0
    if not go:
        print(f"nightly-next fill: nothing started: {why}")
        return 0
    print(f"::notice title=nightly-next fill::{why}")
    if args.dry_run:
        return 0
    subprocess.run(["gh", "workflow", "run", "nightly.yml", "-R", args.repo, "--ref", "nightly-next",
                    "-f", "nightly_next_loop_retry=2"], check=True, timeout=60)
    return 0


if __name__ == "__main__":
    sys.exit(main())
