#!/usr/bin/env python3
"""Place the hedge compile (nightly.yml nightly-next-hedge) on a signer Mac the build (nightly-next-one) did not take.

Why: since cmux#70704 nightly-next-one takes any glaeda-trusted-next-signing runner (Leo, 2026-11-30: "just stop
fuking only f***ing havbing one bottleneck"), while the hedge kept the pin pick-nightly-next-signer chose as "the
OTHER signer Mac": other than a pick nightly-next-one no longer follows. Both jobs were created in the same second,
so the hedge, a signal that never gates publishing, sometimes took the Mac the build needed:

- run 47196140840: nightly-next-one landed on ultra1, where its own hedge held the whole Mac; it waited 496 s in
  glaeda's start hook ("held by fast-0: ultra1-glaeda nightly-next-hedge (run 47196140840)").
- run 47222493715: the hedge took ultra1 at +210 s; nightly-next-one queued until +687 s for cmux30.

So the hedge now waits until nightly-next-one has a runner, and goes where it is not:

1. the build's Mac is not the hedge's pick: the hedge keeps its pin (HEDGE_PIN), as before;
2. the build took the hedge's Mac: the hedge takes the Mac the signer pick chose for the build (PICK_PIN), which
   was free when the pick ran and which the build did not take;
3. else (no other picked Mac, the build still queued after WAIT_SECONDS because every signer is busy, the build
   ended or was skipped, or a read failed): no hedge this run. The hedge never takes a signer the build waits for.

Reads: this run attempt's jobs, one listing every POLL_SECONDS (about 2 reads: the build gets its runner seconds after
the pick ends), as the job's GITHUB_TOKEN (actions: read). It reads its own run because nightly-next-one is still
running, so no needs output can carry its runner (tests/test_ci_no_github_token_own_run_reads.py lists it). A refusal
is logged with GitHub's reason (github_refusal.describe). The script never fails its job.

usage: nightly_next_hedge_place.py   (env: GITHUB_REPOSITORY, GITHUB_RUN_ID, GITHUB_RUN_ATTEMPT, GITHUB_TOKEN,
       PICK: pick-nightly-next-signer's outputs as JSON (host, pin, hedge_host, hedge_pin))
Writes host=..., pin=... and reason=... to $GITHUB_OUTPUT (host and pin empty: no hedge).
"""
from __future__ import annotations

import json
import os
import sys
import time
import urllib.request
from pathlib import Path
from typing import Any, Callable, Mapping

sys.path.insert(0, str(Path(__file__).resolve().parent))
import deadline_http  # noqa: E402
import nightly_next_signer_pick as pick  # noqa: E402
from github_refusal import describe  # noqa: E402
from signing_runner import SIGNER_LABEL, member  # noqa: E402

ONE_JOB = pick.ONE_JOB
WAIT_SECONDS = 600
POLL_SECONDS = 15
MAX_FAILED_READS = 3


def runner_pin(pin: str) -> bool:
    """A pin of one signer runner: the literal signer label, then that runner's own glaeda label."""
    try:
        labels = json.loads(pin)
    except (TypeError, ValueError):
        return False
    return (isinstance(labels, list) and len(labels) == 2 and labels[0] == SIGNER_LABEL
            and isinstance(labels[1], str) and bool(pick.RUNNER_PIN.fullmatch(labels[1])))


def place(one_host: str, pick_host: str, pick_pin: str, hedge_host: str, hedge_pin: str) -> tuple[str, str, str]:
    """(host, pin, why) for the hedge once nightly-next-one runs on one_host; ("", "", why) for no hedge."""
    if not one_host:
        return "", "", "no hedge: nightly-next-one has no runner"
    if hedge_host and runner_pin(hedge_pin) and hedge_host != one_host:
        return hedge_host, hedge_pin, f"nightly-next-one runs on {one_host}; the hedge keeps {hedge_host}"
    if pick_host and runner_pin(pick_pin) and pick_host != one_host:
        return pick_host, pick_pin, (f"nightly-next-one took {one_host}, the hedge's pick; the hedge takes {pick_host}, "
                                     "the Mac picked for the build")
    return "", "", f"no hedge: nightly-next-one runs on {one_host} and no other picked signer Mac is free"


def one_host(jobs: Any) -> tuple[str, bool]:
    """(host, final): the host of this attempt's nightly-next-one once it has a runner; final when it never will."""
    for job in (jobs or {}).get("jobs") or []:
        if not isinstance(job, Mapping) or job.get("name") != ONE_JOB:
            continue
        runner = str(job.get("runner_name") or "")
        if runner and member(runner):
            return member(runner), True
        if job.get("status") == "completed":
            return "", True
    return "", False


def reader(token: str) -> Callable[[str], Any]:
    """GET one api.github.com path as the job's token, bounded by pick.READ_TIMEOUT."""
    def get(path: str) -> Any:
        request = urllib.request.Request(f"https://api.github.com/{path}", headers={
            "Accept": "application/vnd.github+json", "Authorization": f"Bearer {token}",
            "X-GitHub-Api-Version": "2022-11-28", "User-Agent": "cmux-nightly-next-hedge-place"})
        _, body, _ = deadline_http.request(request, pick.READ_TIMEOUT, follow_redirects=False, raise_errors=True)
        return json.loads(body)
    return get


def wait_for_one(get: Callable[[str], Any], repo: str, run_id: str, attempt: str,
                 sleep: Callable[[float], None] = time.sleep,
                 clock: Callable[[], float] = time.monotonic) -> tuple[str, str]:
    """(host, why): nightly-next-one's host, or ("", why) when it has none within WAIT_SECONDS or the reads fail."""
    deadline = clock() + WAIT_SECONDS
    failed = 0
    while True:
        try:
            host, final = one_host(get(f"repos/{repo}/actions/runs/{run_id}/attempts/{attempt}/jobs?per_page=100"))
        except Exception as error:  # noqa: BLE001 - any failed read is a no-hedge, never a red job
            failed += 1
            print(f"nightly-next hedge: read {failed} of this run's jobs failed: {describe(error)}")
            if failed >= MAX_FAILED_READS:
                return "", f"this run's jobs could not be read ({describe(error)})"
            host, final = "", False
        if final:
            return host, (f"nightly-next-one runs on {host}" if host else "nightly-next-one ended without a runner")
        if clock() >= deadline:
            return "", f"nightly-next-one still has no runner after {WAIT_SECONDS} s (every signer is busy)"
        sleep(POLL_SECONDS)


def pick_outputs(env: Mapping[str, str]) -> dict[str, str]:
    """pick-nightly-next-signer's outputs from PICK (JSON); {} when it is missing or not an object."""
    try:
        outputs = json.loads(env.get("PICK") or "{}")
    except ValueError:
        return {}
    return {str(k): str(v or "") for k, v in outputs.items()} if isinstance(outputs, dict) else {}


def main(env: Mapping[str, str] = os.environ, get: Callable[[str], Any] | None = None,
         sleep: Callable[[float], None] = time.sleep) -> int:
    host = pin = ""
    try:
        picked = pick_outputs(env)
        found, why = wait_for_one(get or reader(env.get("GITHUB_TOKEN", "")), env["GITHUB_REPOSITORY"],
                                  env["GITHUB_RUN_ID"], env.get("GITHUB_RUN_ATTEMPT") or "1", sleep)
        if found:
            host, pin, why = place(found, picked.get("host", ""), picked.get("pin", ""),
                                   picked.get("hedge_host", ""), picked.get("hedge_pin", ""))
        elif not why.startswith("no hedge"):
            why = f"no hedge: {why}"
    except Exception as error:  # noqa: BLE001 - the hedge is a signal; its placement never fails the run
        host, pin, why = "", "", f"no hedge: placement failed ({type(error).__name__}: {error})"
    print(f"nightly-next hedge: host={host or 'none'} pin={pin or 'none'} ({why})")
    if env.get("GITHUB_OUTPUT"):
        with open(env["GITHUB_OUTPUT"], "a", encoding="utf-8") as handle:
            handle.write(f"host={host}\npin={pin}\nreason={why}\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
