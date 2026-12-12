#!/usr/bin/env python3
"""This job's deadline, one notion for every rate-limit wait: JOB_END_EPOCH.

A wait that sleeps toward a GitHub rate-limit reset without knowing when the runner kills the job turns a
refusal into a cancelled job with no verdict: the job is cut off at its timeout-minutes mid-sleep, and its
check reads "cancelled", not "rate-limited until HH:MMZ" (11-29: gallery's comment post slept into its
10-minute kill; cmux-rd release and risk evidence did the same). Every such wait asks this module first.

The epoch second the job ends is the earliest of:
- JOB_END_EPOCH, written to $GITHUB_ENV once per job, from the job's timeout-minutes, by
  `gh_budget_wait.sh --install --job-minutes N` or `job_deadline.sh --set N`;
- GH_HTTP_DEADLINE_AT, gh_http.py's epoch from a job's GH_HTTP_DEADLINE_S;
- the deadline file `--install --job-minutes` leaves in this job's ledger_dir() (gh_budget_wait.sh's).
None of them set is no known deadline: the wait keeps its own bound.

fits(WANT, ...) is the check: True when a WANT-second wait ends LEAVE_S before the deadline (or no deadline
is known); else it prints a named ::error giving the reset time and returns False, and the caller gives up
at once, so the red names when to retry. It never shortens a wait to fit: a partial wait still ends
rate-limited, and spends the job's time for nothing.

tests/test_ratelimit_waits_honor_deadline.py is the detector: a script or workflow step that sleeps toward a
rate-limit reset without consulting this deadline fails it. job_deadline.sh is the same for bash.
"""

from __future__ import annotations

import os
import sys
import time
from pathlib import Path
from typing import Callable

ENV = "JOB_END_EPOCH"
LEAVE_S = 90.0  # kept before the deadline for the call itself and the steps after it


def _epoch(value) -> float | None:
    try:
        return float(str(value or "").strip())
    except ValueError:
        return None


def ledger_dir(env=None) -> Path:
    """gh_budget_wait.sh's ledger directory (its deadline, its seconds waited), this job's alone.

    a self-hosted runner can keep $RUNNER_TEMP across jobs: on 2026-12-03 an earlier job's 08:31Z deadline left in
    $RUNNER_TEMP/gh-budget-wait cut RFD 0135 gates (move) at 09:30Z, five hours before its own 14:29Z (run
    47076421035, "not started, the job ends at 08:31Z"). So the directory is keyed by the runner's per-job
    RUNNER_TRACKING_ID, else run, attempt and job; outside a runner neither is set and it is the bare directory.
    Every shell and Python copy builds the same path (tests/test_job_deadline_ledger_scoped.py)."""
    env = os.environ if env is None else env
    base = Path(env.get("RUNNER_TEMP") or env.get("TMPDIR") or "/tmp") / "gh-budget-wait"
    run = env.get("GITHUB_RUN_ID") or ""
    job = env.get("RUNNER_TRACKING_ID") or (
        f"{run}-{env.get('GITHUB_RUN_ATTEMPT') or 1}-{env.get('GITHUB_JOB') or ''}" if run else "")
    return base / f"job-{job}" if job else base


def end_epoch(env=None) -> float | None:
    """The epoch second this job ends (module doc), or None when unknown."""
    env = os.environ if env is None else env
    found = [_epoch(env.get(ENV)), _epoch(env.get("GH_HTTP_DEADLINE_AT"))]
    # This job's own ledger (ledger_dir). A deadline already past still does not count: a job past its deadline is no
    # longer running, so it is an earlier job's (a runner temp folder from before the per-job directory).
    ledger = ledger_dir(env) / "deadline"
    try:
        kept = _epoch(ledger.read_text())
    except OSError:
        kept = None
    if kept and kept > time.time():
        found.append(kept)
    found = [at for at in found if at and at > 0]
    return min(found) if found else None


def room(leave: float = LEAVE_S, now: Callable[[], float] = time.time, env=None) -> float | None:
    """Seconds a wait may take before the deadline less LEAVE, or None when no deadline is known."""
    end = end_epoch(env)
    return None if end is None else end - leave - now()


def hhmm(epoch: float) -> str:
    return time.strftime("%H:%MZ", time.gmtime(epoch))


def fits(want: float, what: str = "a GitHub API call", *, reset_at: float | None = None,
         leave: float = LEAVE_S, now: Callable[[], float] = time.time, env=None,
         log: Callable[[str], None] | None = None) -> bool:
    """Whether a WANT-second wait fits before the job's deadline (module doc). When it does not, logs
    "::error title=GitHub rate limit::WHAT: rate-limited until HH:MMZ; ..." and returns False."""
    left = room(leave, now, env)
    if left is None or want <= left:
        return True
    t = now()
    until = hhmm(reset_at if reset_at is not None else t + want)
    end = end_epoch(env) or t
    (log or (lambda line: print(line, file=sys.stderr, flush=True)))(
        f"::error title=GitHub rate limit::{what}: rate-limited until {until}; not waiting {want:.0f}s, since "
        f"the job ends at {hhmm(end)} ({ENV}, {max(0.0, left):.0f}s of room with {leave:.0f}s kept). "
        f"Rerun after {until}.")
    return False


_REAL_SLEEP = time.sleep


def sleep(want: float, what: str = "a GitHub API call", *, reset_at: float | None = None,
          sleep: Callable[[float], None] | None = None, **kw) -> None:
    """SLEEP(WANT) when the wait fits before the job's deadline; else the named ::error (fits) and SystemExit(1),
    so the step fails now, naming the reset, instead of the runner cancelling it mid-sleep. SystemExit passes
    a caller's `except Exception`. A stubbed SLEEP (a test's) is called without the check: only a real sleep
    can run into the runner's kill."""
    # time.sleep read now, not at import: a test that patches time.sleep gets its stub here too.
    sleep = time.sleep if sleep is None else sleep
    if sleep is _REAL_SLEEP and not fits(want, what, reset_at=reset_at, **kw):
        raise SystemExit(1)
    sleep(want)


if __name__ == "__main__":
    # job_deadline.py WANT [WHAT [RESET_EPOCH]]: exit 0 when the wait fits, 1 (after the ::error) when not.
    args = sys.argv[1:]
    want = float(args[0]) if args else 0.0
    reset = _epoch(args[2]) if len(args) > 2 else None
    sys.exit(0 if fits(want, args[1] if len(args) > 1 else "a GitHub API call", reset_at=reset) else 1)
