#!/usr/bin/env python3
"""Wait, in the INTERNAL builder's signer, for this run's archive (and note) hand-off.

The signer job used to `needs: [archive, notes]`: it was placed on a Blacksmith Mac only after the
archive ended (0.4-2 min of queue, runs 46232340084 and 46233472511, 2026-11-29) and then spent ~35 s
on checkout, Xcode, asc, the key, the certificate and the profiles, all on the critical path. Now the
signer starts with the run, does that setup while the archive builds, and this script returns as soon
as the archive job's hand-off step has uploaded the archive artifact (artifacts are listable the
moment upload-artifact ends, before the job itself completes).

Reads only this run's job list (GET .../actions/runs/RUN/jobs, the latest attempt of each job) with
the job's read-only token. Exits 0 when the archive is handed off; 1 when the archive job ended
without handing it off (failed, cancelled, skipped) or the deadline passed. The note is optional: once
the archive is ready, the note gets a short grace, then the signer goes on without it (the upload
writes the first line only, as when `notes` fails).
"""
from __future__ import annotations

import argparse
import json
import os
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path
from typing import Callable

sys.path.insert(0, str(Path(__file__).resolve().parent))  # run with -I: the script's folder is not on the path
import deadline_http  # noqa: E402
import gh_http  # noqa: E402

ARCHIVE_JOB = "Archive (unsigned, no secrets)"
ARCHIVE_HANDOFF_STEP = "Hand the archive to the signer"
ARCHIVE_BUILD_STEP = "Archive"
NOTES_JOB = "What to Test (no secrets)"
NOTES_HANDOFF_STEP = "Hand the note to the signer"

# Slow while the archive builds (3-6 min: 10-20 reads), fast once its Archive step ended (the
# checks and the hand-off are 25-50 s away: 5-10 reads), so the signer starts within ~5 s of the
# artifact. About 20 reads a run of the repository's shared GITHUB_TOKEN budget.
SLOW_POLL_S = 20.0
FAST_POLL_S = 5.0
NOTES_GRACE_S = 90.0

Fetch = Callable[[], list[dict]]


def fetch_jobs(api: str, repo: str, run_id: str, token: str) -> list[dict]:
    url = f"{api}/repos/{repo}/actions/runs/{run_id}/jobs?filter=latest&per_page=100"
    req = urllib.request.Request(url, headers={
        "Authorization": f"Bearer {token}",
        "Accept": "application/vnd.github+json",
        "X-GitHub-Api-Version": "2022-11-28",
    })
    # gh_http asks again on a passing refusal (rate limit, 5xx) inside a minute; wait() retries past that.
    status, body, _headers = gh_http.request(req, 20, max_bytes=8 << 20, budget_s=60)
    if status != 200:
        raise ValueError(f"jobs list answered HTTP {status}")
    return json.loads(body).get("jobs", [])


def _job(jobs: list[dict], name: str) -> dict | None:
    return next((j for j in jobs if j.get("name") == name), None)


def _step(job: dict, name: str) -> dict | None:
    return next((s for s in job.get("steps") or [] if s.get("name") == name), None)


def handed_off(job: dict | None, step_name: str) -> bool:
    if job is None:
        return False
    step = _step(job, step_name)
    if step is not None and step.get("conclusion") == "success":
        return True
    return job.get("status") == "completed" and job.get("conclusion") == "success"


def archive_state(job: dict | None) -> str:
    """ready, failed:<why>, building (Archive step ended: poll fast) or waiting."""
    if handed_off(job, ARCHIVE_HANDOFF_STEP):
        return "ready"
    if job is None:
        return "waiting"
    if job.get("status") == "completed":
        return f"failed:{job.get('conclusion')}"
    build = _step(job, ARCHIVE_BUILD_STEP)
    if build is not None and build.get("status") == "completed":
        if build.get("conclusion") not in ("success", None):
            # The job's later steps still run (`if: always()` cleanup); it ends failed. Say so now.
            return f"failed:archive step {build.get('conclusion')}"
        return "building"
    return "waiting"


def notes_settled(job: dict | None) -> bool:
    """True once the note is handed off, or the notes job is gone or ended either way."""
    if job is None or job.get("status") == "completed":
        return True
    return handed_off(job, NOTES_HANDOFF_STEP)


def wait(fetch: Fetch, *, deadline_s: float, clock: Callable[[], float] = time.monotonic,
         sleep: Callable[[float], None] = time.sleep, log: Callable[[str], None] = print,
         notes_grace_s: float = NOTES_GRACE_S) -> int:
    start = clock()
    ready_at: float | None = None
    errors = 0
    while True:
        now = clock()
        try:
            jobs = fetch()
            errors = 0
        except (urllib.error.URLError, TimeoutError, OSError, ValueError, deadline_http.BrokenAnswer) as err:
            errors += 1
            log(f"jobs list failed ({errors}): {err}")
            jobs = None
        if jobs is not None:
            if ready_at is None:
                state = archive_state(_job(jobs, ARCHIVE_JOB))
                if state.startswith("failed:"):
                    log(f"::error::the archive job ended without handing off the archive ({state[7:]}); nothing to sign")
                    return 1
                if state == "ready":
                    ready_at = now
                    log(f"archive handed off after {now - start:.0f} s of waiting")
            if ready_at is not None:
                if notes_settled(_job(jobs, NOTES_JOB)):
                    log(f"note settled; signing ({now - start:.0f} s after this step began)")
                    return 0
                if now - ready_at >= notes_grace_s:
                    log(f"::warning::no What to Test note {notes_grace_s:.0f} s after the archive; signing with the first line only")
                    return 0
        if now - start >= deadline_s:
            log(f"::error::no archive hand-off within {deadline_s:.0f} s")
            return 1
        fast = ready_at is not None or (jobs is not None and archive_state(_job(jobs, ARCHIVE_JOB)) == "building")
        sleep(FAST_POLL_S if fast else SLOW_POLL_S)


def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    p.add_argument("--deadline-minutes", type=float, default=85.0)
    args = p.parse_args(argv)
    env = os.environ
    missing = [k for k in ("GITHUB_REPOSITORY", "GITHUB_RUN_ID", "GITHUB_TOKEN") if not env.get(k)]
    if missing:
        print(f"::error::missing {', '.join(missing)}", file=sys.stderr)
        return 1
    api = env.get("GITHUB_API_URL", "https://api.github.com")
    token = os.environ["GITHUB_TOKEN"]
    fetch = lambda: fetch_jobs(api, env["GITHUB_REPOSITORY"], env["GITHUB_RUN_ID"], token)  # noqa: E731
    return wait(fetch, deadline_s=args.deadline_minutes * 60, log=lambda m: print(m, flush=True))


if __name__ == "__main__":
    sys.exit(main())
