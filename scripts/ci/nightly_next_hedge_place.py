#!/usr/bin/env python3
"""Place the hedge compile (nightly.yml nightly-next-hedge) on a signer Mac the build (nightly-next-one) did not take.

Why: since cmux#70704 nightly-next-one takes any glaeda-trusted-next-signing runner (Leo, 2026-11-30: "just stop
only havbing one bottleneck"), while the hedge kept the pin pick-nightly-next-signer chose as "the
OTHER signer Mac": other than a pick nightly-next-one no longer follows. Both jobs were created in the same second,
so the hedge, a signal that never gates publishing, sometimes took the Mac the build needed:

- run 47196140840: nightly-next-one landed on a signer Mac, where its own hedge held the whole Mac; it waited 496 s in
  glaeda's start hook ("held by fast-0: ultra1-glaeda nightly-next-hedge (run 47196140840)").
- run 47222493715: the hedge took that Mac at +210 s; nightly-next-one queued until +687 s for a fleet mini.

The hedge waits for a diagnosed failure or a stalled phase on nightly-next-one. A successful Release compile or
prebuilt install is already a useful verdict, so a healthy primary leaves the second Mac free. If the primary has
a runner and needs a hedge, the hedge goes where the primary is not:

1. the build's Mac is not the hedge's pick: the hedge keeps its pin (HEDGE_PIN), as before;
2. the build took the hedge's Mac: the hedge takes the Mac the signer pick chose for the build (PICK_PIN), which
   was free when the pick ran and which the build did not take;
3. else (no other picked Mac, no runner by WAIT_SECONDS, the build was skipped, or observation could not diagnose
   a stall or failure): no hedge this run. The hedge never takes a signer the build waits for.

Reads: this run attempt's jobs, every 30 seconds for assignment, then every two minutes for progress. The 45-minute
watch keeps the worst-case number of reads within the prior 10-minute, 15-second assignment wait. It reads its own run
on the CI pool's tokens first and the job's GITHUB_TOKEN (actions: read) last because nightly-next-one is still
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
import urllib.error
import urllib.request
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Callable, Mapping

sys.path.insert(0, str(Path(__file__).resolve().parent))
import gh_http  # noqa: E402
import nightly_next_signer_pick as pick  # noqa: E402
from github_refusal import describe  # noqa: E402
from signing_runner import SIGNER_LABEL, SIGNER_LABELS, member  # noqa: E402

ONE_JOB = pick.ONE_JOB
WAIT_SECONDS = 600
ASSIGN_POLL_SECONDS = 30
PROGRESS_POLL_SECONDS = 120
OBSERVE_SECONDS = 45 * 60
SETUP_STALL_SECONDS = 5 * 60
BUILD_STALL_SECONDS = 30 * 60
MAX_FAILED_READS = 3
RELEASE_STEP = "Build nightly app (Release)"
PREBUILT_STEP = "Install the prebuilt app"


def runner_pin(pin: str) -> bool:
    """A pin of one signer runner: the literal signer label, then that runner's own glaeda label."""
    try:
        labels = json.loads(pin)
    except (TypeError, ValueError):
        return False
    return (isinstance(labels, list) and len(labels) == 2 and labels[0] in SIGNER_LABELS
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


def primary_job(jobs: Any) -> Mapping[str, Any]:
    """The primary job from this attempt, or an empty row while it is being created."""
    return next((job for job in (jobs or {}).get("jobs") or []
                 if isinstance(job, Mapping) and job.get("name") == ONE_JOB), {})


def primary_progress(job: Mapping[str, Any], now: datetime) -> tuple[str, str]:
    """Return the placement decision and the primary phase that justifies it."""
    conclusion = job.get("conclusion")
    if job.get("status") == "completed" and conclusion in ("cancelled", "skipped"):
        return "skip", f"nightly-next-one ended ({conclusion})"
    steps = {step.get("name"): step for step in job.get("steps") or [] if isinstance(step, Mapping)}
    for phase in (RELEASE_STEP, PREBUILT_STEP):
        if steps.get(phase, {}).get("conclusion") == "success":
            return "skip", f"nightly-next-one passed {phase}"
    if steps.get(RELEASE_STEP, {}).get("conclusion") in ("failure", "timed_out"):
        return "hedge", f"nightly-next-one failed {RELEASE_STEP}"
    if job.get("status") == "completed":
        if conclusion in ("failure", "timed_out"):
            return "hedge", f"nightly-next-one ended {conclusion} before Release passed"
        return "skip", f"nightly-next-one ended ({conclusion or 'unknown'})"
    for step in reversed(tuple(steps.values())):
        if step.get("status") != "in_progress":
            continue
        phase = step["name"]
        limit = SETUP_STALL_SECONDS if phase == "Set up runner" else BUILD_STALL_SECONDS
        try:
            started = datetime.fromisoformat(str(step.get("started_at") or "").replace("Z", "+00:00"))
            age = (now - started).total_seconds()
        except (ValueError, TypeError):
            break
        if age >= limit:
            return "hedge", f"nightly-next-one still in {phase} after {int(age)} s"
        break
    return "wait", ""


def reader(tokens: list[str]) -> Callable[[str], Any]:
    """GET one api.github.com path, bounded by pick.READ_TIMEOUT, on the first token GitHub answers.

    tokens: the CI pool's tokens (each its own installation hour) then the job's GITHUB_TOKEN last, so this poll stays
    off the repository's shared job-token hour (Leo, 2026-12-12: "we shouldnt be hitting these with apps and better
    routing"). A token refused with 401, 403 or 429 (expired, its hour spent) is passed over for the rest of the run."""
    live = [token for token in tokens if token]

    def get(path: str) -> Any:
        while True:
            token = live[0] if live else ""
            request = urllib.request.Request(f"https://api.github.com/{path}", headers={
                "Accept": "application/vnd.github+json", "Authorization": f"Bearer {token}",
                "X-GitHub-Api-Version": "2022-11-28", "User-Agent": "cmux-nightly-next-hedge-place"})
            try:
                # One read a poll: wait_for_one asks again (MAX_FAILED_READS), so gh_http does not (tries=1).
                _, body, _ = gh_http.request(request, pick.READ_TIMEOUT, follow_redirects=False, raise_errors=True,
                                             tries=1, budget_s=0)
            except urllib.error.HTTPError as error:
                if error.code in (401, 403, 429) and len(live) > 1:
                    live.pop(0)
                    continue
                raise
            return json.loads(body)
    return get


def read_tokens(env: Mapping[str, str]) -> list[str]:
    """POOL_TOKENS (space-separated, secrets.CI_POOL_TOKEN_*) first, then GITHUB_TOKEN."""
    return [*(env.get("POOL_TOKENS") or "").split(), env.get("GITHUB_TOKEN", "")]


def wait_for_one(get: Callable[[str], Any], repo: str, run_id: str, attempt: str,
                 sleep: Callable[[float], None] = time.sleep,
                 clock: Callable[[], float] = time.monotonic,
                 now: Callable[[], datetime] = lambda: datetime.now(timezone.utc)) -> tuple[str, str]:
    """(host, why): the primary host when it warrants a hedge, or ("", why) when none is needed."""
    start = clock()
    saw_runner = False
    failed = 0
    while True:
        try:
            job = primary_job(get(f"repos/{repo}/actions/runs/{run_id}/attempts/{attempt}/jobs?per_page=100"))
        except Exception as error:  # noqa: BLE001 - any failed read is a no-hedge, never a red job
            failed += 1
            print(f"nightly-next hedge: read {failed} of this run's jobs failed: {describe(error)}")
            if failed >= MAX_FAILED_READS:
                return "", f"this run's jobs could not be read ({describe(error)})"
        else:
            failed = 0
            host = member(str(job.get("runner_name") or ""))
            saw_runner = saw_runner or bool(host)
            decision, reason = primary_progress(job, now())
            if decision == "skip":
                return "", reason
            if decision == "hedge" and host:
                return host, reason
            if job.get("status") == "completed" and not host:
                return "", "nightly-next-one ended without a runner"
        remaining = start + (OBSERVE_SECONDS if saw_runner else WAIT_SECONDS) - clock()
        if remaining <= 0:
            if not saw_runner:
                return "", f"nightly-next-one still has no runner after {WAIT_SECONDS} s (every signer is busy)"
            return "", f"nightly-next-one showed no diagnostic stall or failure within {OBSERVE_SECONDS} s"
        sleep(min(remaining, PROGRESS_POLL_SECONDS if saw_runner else ASSIGN_POLL_SECONDS))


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
        found, why = wait_for_one(get or reader(read_tokens(env)), env["GITHUB_REPOSITORY"],
                                  env["GITHUB_RUN_ID"], env.get("GITHUB_RUN_ATTEMPT") or "1", sleep)
        if found:
            host, pin, placement = place(found, picked.get("host", ""), picked.get("pin", ""),
                                         picked.get("hedge_host", ""), picked.get("hedge_pin", ""))
            why = f"{placement}. {why}"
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
