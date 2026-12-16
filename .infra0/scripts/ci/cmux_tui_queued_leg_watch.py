#!/usr/bin/env python3
"""Fail a cmux-tui artifacts run fast when a build leg sits queued with no runner.

GitHub never re-routes a queued job and has no queue timeout, and a queued leg holds `build` and every job
that needs it: darwin-fallback-plan runs only after `build` fails or is cancelled. On 2026-12-10 the NIGHTLY's
aarch64-apple-darwin leg sat queued 65 min on a label whose runners refused its size, and the NIGHTLY waited
with it. This watch runs beside `build` on attempt 1. When a leg has waited STALL_SECONDS (15 min) with no
runner and no other leg is still running (nothing in flight is lost), its watch step fails, which is the
marker, and the next step cancels the run. cmux-tui-artifacts-retry.yml reads that marker and reruns the
failed and cancelled jobs as attempt 2, where the legs take inputs.linux_retry_runner (the workflow's way out
of a stuck queue) and every finished job keeps its result. Once every leg has a runner the watch ends green.

Pure policy is verdict(); main() polls this attempt's jobs through `gh api`.
"""
from __future__ import annotations

from datetime import datetime
import json
import os
import subprocess
import sys
import time
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
from ci_process_tree import run_bounded  # noqa: E402
import gh_pages  # noqa: E402

STALL_SECONDS = 15 * 60
POLL_SECONDS = 60
# The reusable build's legs (build) and the Linux legs' own call (build-linux).
LEG_PREFIXES = ("build / build ", "build-linux / build ")
QUEUED = frozenset({"queued", "waiting", "pending", "requested"})


def stamp(value: str | None) -> float | None:
    try:
        return datetime.fromisoformat(str(value).replace("Z", "+00:00")).timestamp()
    except ValueError:
        return None


def never_started(job: dict) -> bool:
    return job.get("status") in QUEUED and not job.get("runner_name") and not job.get("runner_id")


def verdict(jobs: list[dict], now: float, stall_seconds: float = STALL_SECONDS) -> tuple[str, list[dict]]:
    """("started" | "stalled" | "wait", the legs it names). started: every leg has a runner, the watch ends.
    stalled: a leg waited stall_seconds with no runner and no leg is running. wait: anything else."""
    # A skipped leg never builds and never takes a runner: it is no evidence the real legs started. cmux run
    # 49409946718 (2026-12-14 22:34:36Z) listed only its two skipped Windows legs when the watch first read it, so
    # the watch ended "every build leg has a runner" a minute before the three real legs were created; they then sat
    # queued on Blacksmith's 16 vCPU size 45+ min and the feat-cmux-next channel fell 66 min behind main.
    legs = [j for j in jobs if str(j.get("name") or "").startswith(LEG_PREFIXES) and j.get("conclusion") != "skipped"]
    if not legs:
        return "wait", []
    queued = [j for j in legs if never_started(j)]
    if not queued:
        return "started", []
    stalled = [j for j in queued if (stamp(j.get("created_at")) or now) <= now - stall_seconds]
    if not stalled:
        return "wait", queued
    if any(j.get("status") == "in_progress" for j in legs):
        return "wait", stalled
    return "stalled", stalled


def gh_get(url: str):
    """One bounded `gh api` GET, parsed; CalledProcessError when gh fails."""
    done = run_bounded(["gh", "api", url], capture_output=True, text=True, timeout=60, stdin=subprocess.DEVNULL)
    if done.returncode != 0:
        raise subprocess.CalledProcessError(done.returncode, ["gh", "api", url], done.stdout, done.stderr)
    return json.loads(done.stdout)


def read_jobs(repo: str, run_id: str, attempt: str) -> list[dict] | None:
    """The attempt's jobs, one bounded `gh api` call per page (scripts/ci/gh_pages.py; the gh quota wrapper
    refuses gh's own paginate flag). None when a page can't be read or the list is past the page cap."""
    try:
        return gh_pages.items(gh_get, f"repos/{repo}/actions/runs/{run_id}/attempts/{attempt}/jobs")
    except (OSError, subprocess.SubprocessError, ValueError, TypeError):
        return None


def describe(job: dict, now: float) -> str:
    waited = (now - (stamp(job.get("created_at")) or now)) / 60
    return f"{job.get('name')} on {','.join(job.get('labels') or []) or '?'} ({waited:.0f} min queued)"


def main() -> int:
    repo, run_id, attempt = os.environ["REPOSITORY"], os.environ["RUN_ID"], os.environ.get("RUN_ATTEMPT", "1")
    stall = float(os.environ.get("STALL_SECONDS") or STALL_SECONDS)
    deadline = time.time() + float(os.environ.get("WATCH_DEADLINE_SECONDS") or 40 * 60)
    out = os.environ.get("GITHUB_OUTPUT")
    while time.time() < deadline:
        jobs = read_jobs(repo, run_id, attempt)
        now = time.time()
        if jobs is None:
            print("::warning title=queued-leg watch::this attempt's jobs could not be read; reading again")
        else:
            state, named = verdict(jobs, now, stall)
            if state == "started":
                print("every build leg has a runner; the watch ends")
                return 0
            if state == "stalled":
                legs = "; ".join(describe(j, now) for j in named)
                print(f"::error title=build leg stuck in the queue::{legs}. Cancelling this run; the artifacts "
                      "retry reruns its failed and cancelled jobs on the retry runner (attempt 2).")
                if out:
                    with open(out, "a", encoding="utf-8") as fh:
                        fh.write("stalled=true\n")
                return 1
            if named:
                print("waiting: " + "; ".join(describe(j, now) for j in named))
        time.sleep(POLL_SECONDS)
    print("::notice title=queued-leg watch::the watch reached its deadline with a leg still waiting; it ends")
    return 0


if __name__ == "__main__":
    sys.exit(main())
