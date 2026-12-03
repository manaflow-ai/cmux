#!/usr/bin/env python3
"""The one pacing authority for the repository GITHUB_TOKEN hour: spend the hour evenly, not at its open.

    JOB_TOKEN=${{ github.token }} github_token_pace.py wait TAG [--max-wait S]   # sleep until on pace (bounded, and
                                                                                  # never into the job's deadline)
    JOB_TOKEN=${{ github.token }} github_token_pace.py hold TAG                  # held=true to GITHUB_OUTPUT when ahead

Every workflow in the repository draws on one GITHUB_TOKEN hour (5,000 core calls). Floors stop a spender once
the pool is low, but nothing stopped the pool being spent all at once: on 2026-11-29 the hour from 03:55:26Z had
used 2,659 calls in its first 5 minutes and was dry 12.2 minutes in (ci-token-budget-sampler.yml run
46219794657), so every later caller in that hour got "API rate limit exceeded for installation". About 600 runs
are created a minute, so the hour opens to steady demand; a waiter that sleeps to the reset and retries at once
spends at the hour's open with everyone else, so waiters ask this pace first. The binding rule (cmuxterm-hq docs/handbook/
shared-quota-drained.md): "a shared limit has one authority, and every writer that spends it asks that authority
first."

The authority is the pool's own counter, which every spender already shares: GET /rate_limit (free) gives used and
reset, so the hour so far is known to every job without a server. A spender is on pace when

    used <= allowed(t) = limit * (BURST_SHARE + (1 - BURST_SHARE) * share of the hour since it opened)

and ahead of pace otherwise. `wait` sleeps the calls it is ahead by at the line's rate, plus a random 0-JITTER s so
waiters that read the same counter do not wake together, then reads again, at most --max-wait seconds in all
(default 600) and never past the job's deadline less job_deadline.LEAVE_S (JOB_END_EPOCH, scripts/ci/job_deadline.py
room()): a pace wait the runner cuts off mid-sleep cancels the job, while a shorter one only spends a little ahead of
the line; `hold` writes held=true for a recurring job that can skip a tick instead. A pool that cannot be
read is on pace (an unread pool never stops a job), and every outcome exits 0.
A spent hour (used at the limit) whose reset is past --max-wait is not waited on either (spent_past): a refused call
spends nothing, so that sleep saved no quota and only held a runner before the same refusal.

The line opens at BURST_SHARE of the limit and rises evenly to the limit at the reset: 200, then 80 a
minute, on the 5,000 GITHUB_TOKEN pool (an App token's larger pool scales the same way). Each run prints one line for readers to sum:

    job-token-pace: TAG at=EPOCH used=U allowed=A ahead=N waited=S
"""

from __future__ import annotations

import argparse
import os
import random
import sys
import time
from collections.abc import Callable, Mapping
from typing import Any

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from app_spend_mark import read_pool, write_output  # noqa: E402
try:  # JOB_END_EPOCH: no pace wait sleeps past the job's deadline
    import job_deadline  # noqa: E402
except ImportError:  # copied without the sibling (main's gh_budget_wait.sh --install copies this file): the same room
    class job_deadline:  # noqa: N801
        @staticmethod
        def room(env: Mapping[str, str] | None = None) -> float | None:
            env = os.environ if env is None else env
            ends = []
            for name in ("JOB_END_EPOCH", "GH_HTTP_DEADLINE_AT"):
                try:
                    ends.append(float(env.get(name) or 0))
                except ValueError:
                    pass
            ends = [end for end in ends if end > 0]
            return min(ends) - 90 - time.time() if ends else None

BURST_SHARE = 0.04  # of the limit, allowed at the hour's open: 200 of 5,000
JITTER = 30        # seconds of random spread on each wait
HOUR = 3600
DEFAULT_MAX_WAIT = 600
PACE_MARK = "job-token-pace: "


def allowed(pool: Mapping[str, int], now: float) -> int:
    """Calls the hour may have used by `now`: the burst plus an even share of the rest since it opened."""
    opened = pool["reset"] - HOUR
    share = max(0.0, min(HOUR, now - opened)) / HOUR
    return int(pool["limit"] * (BURST_SHARE + (1 - BURST_SHARE) * share))


def rate(pool: Mapping[str, int]) -> float:
    """Calls a minute the pace line rises by: 80 on a 5,000 pool."""
    return pool["limit"] * (1 - BURST_SHARE) / 60


def ahead(pool: Mapping[str, int], now: float) -> int:
    """Calls the hour is ahead of pace by (0 when on pace)."""
    return max(0, pool["used"] - allowed(pool, now))


def seconds_ahead(pool: Mapping[str, int], now: float) -> float:
    """Seconds until the pace line reaches `used`, never past the reset."""
    calls = ahead(pool, now)
    if not calls:
        return 0.0
    return min(calls / rate(pool) * 60, max(0.0, pool["reset"] - now))


def spent_past(pool: Mapping[str, int], now: float, left: float) -> bool:
    """The hour is spent and resets past what this wait may still sleep: waiting saves no quota (a refused call
    spends nothing) and only holds the runner before the same refusal, so the caller goes on at once."""
    return pool["used"] >= pool["limit"] and pool["reset"] - now > left


def token(env: Mapping[str, str]) -> str:
    return (env.get("JOB_TOKEN") or env.get("GH_TOKEN") or env.get("GITHUB_TOKEN") or "").strip()


def wait(tag: str, env: Mapping[str, str], *, max_wait: float = DEFAULT_MAX_WAIT,
         read: Callable[[str], Any] = read_pool, now: Callable[[], float] = time.time,
         sleep: Callable[[float], None] = time.sleep, jitter: Callable[[], float] | None = None,
         out: Callable[[str], None] = print) -> float:
    """Sleep until the hour is on pace, at most `max_wait` s and never into the job's deadline; returns the seconds
    slept. The deadline bounds a real sleep only, as job_deadline.sleep does: a stubbed SLEEP (a test's) cannot run
    into the runner's kill."""
    if sleep is time.sleep and (room := job_deadline.room(env=env)) is not None:
        max_wait = max(0.0, min(max_wait, room))
    spread = jitter or (lambda: random.uniform(0, JITTER))
    key = token(env)
    waited = 0.0
    pool = read(key) if key else None
    while pool is not None:
        at = now()
        due = seconds_ahead(pool, at)
        if due <= 0 or waited >= max_wait or spent_past(pool, at, max_wait - waited):
            break
        step = min(due + spread(), max_wait - waited)
        sleep(step)
        waited += step
        pool = read(key)
    if pool is None:
        out(f"job-token-pace: {tag} {'no token' if not key else 'GET /rate_limit failed'}; on pace waited={int(waited)}")
        return waited
    at = now()
    out(f"{PACE_MARK}{tag} at={int(at)} used={pool['used']} allowed={allowed(pool, at)} "
        f"ahead={ahead(pool, at)} waited={int(waited)}")
    return waited


def hold(tag: str, env: Mapping[str, str], *, read: Callable[[str], Any] = read_pool,
         now: Callable[[], float] = time.time, out: Callable[[str], None] = print) -> bool:
    """held=true to GITHUB_OUTPUT when the hour is ahead of pace; returns whether it held."""
    key = token(env)
    pool = read(key) if key else None
    if pool is None:
        out(f"job-token-pace: {tag} {'no token' if not key else 'GET /rate_limit failed'}; not held")
        write_output(env, pace_held="false")
        return False
    at = now()
    calls = ahead(pool, at)
    out(f"{PACE_MARK}{tag} at={int(at)} used={pool['used']} allowed={allowed(pool, at)} ahead={calls} waited=0")
    write_output(env, pace_held="true" if calls else "false")
    return bool(calls)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    parser.add_argument("mode", choices=("wait", "hold"))
    parser.add_argument("tag")
    parser.add_argument("--max-wait", type=float, default=DEFAULT_MAX_WAIT)
    args = parser.parse_args(argv)
    if args.mode == "wait":
        wait(args.tag, os.environ, max_wait=max(0.0, args.max_wait))
    else:
        hold(args.tag, os.environ)
    return 0


if __name__ == "__main__":
    sys.exit(main())
