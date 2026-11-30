#!/usr/bin/env python3
"""Rescue app-ffi-release.yml's build when no owned runner took it (hq#3690): to a live Blacksmith macOS slot or
another owned pool, never to Blacksmith macOS while vars.CI_BLACKSMITH_MACOS is off or the label is dead.

The build's runs-on is fixed when its job is created, and GitHub never re-routes a queued job: on 2026-11-16 run
43978720557's `build xcframework` sat queued on glaeda-side-std-xcode-26.6 from 23:23Z to 02:38Z behind about 70
pull request jobs and was cancelled having never had a runner, while the FFI pin it publishes kept feat-cmux-next's
startup path waiting. The owned-pool rescue (owned_pool_rescue.py) runs from main's copy and does not watch this
workflow, so the release watches its own build.

This runs as the workflow's `rescue` job, beside the build. Every POLL_S it reads its own run attempt's jobs (one
call, the job's GITHUB_TOKEN). It ends as soon as the build has a runner or has finished. A build GitHub still holds
queued with no runner RESCUE_MINUTES after this watch first saw it queued is rescued: this dispatches the workflow on
the same ref with the rescue inputs below, whose build takes that route ahead of every ordinary one (the build holds
no secret; the Linux publish job does), and then cancels its own run, so the dispatched run's build takes
its place in the concurrency group (it builds the ref's tip, which holds this run's commit). The jobs API can list a
build that waits for an older build in its concurrency group as queued too (2026-11-17: run 43993339863's build read
`queued` while 43978720557's held the group). Such a build may be rescued for that wait as well: its replacement
waits in the group on the rescue route instead. The watch ends after WATCH_MINUTES whatever it saw.

A rescued run rescues again, to an owned pool its chain has not named (2026-11-20: rescued run 44734106982's build sat
110 min with no runner on glaeda-side-std-xcode-26.6, the pool its rescue picked, while a push run's build got another
owned Mac in 15 s, and nothing moved it). Each dispatch carries `rescue_tried`, the keys of every owned pool the chain
has named (rescue_inputs()), never empty. A rescued run (rescue_tried set) rescues only as `owned`, to a pool not in
it, and leaves the build queued when none is left, so a chain dispatches at most once per owned pool: no loop.
"""
from __future__ import annotations
import os as _jd_os, sys as _jd_sys  # noqa: E402
_jd_sys.path.append(_jd_os.path.join(_jd_os.path.dirname(_jd_os.path.abspath(__file__))))
try:  # JOB_END_EPOCH: no rate-limit wait sleeps past the job's deadline
    import job_deadline  # noqa: E402
except ImportError:  # a sparse or one-file checkout without the sibling: the same check, inline
    class job_deadline:  # noqa: N801
        _real = __import__("time").sleep

        @staticmethod
        def sleep(want, what="a GitHub API call", *, reset_at=None, sleep=None, **_kw):
            import time as t
            fn = sleep or t.sleep
            end = int(float(_jd_os.environ.get("JOB_END_EPOCH") or 0))
            if fn is job_deadline._real and end and t.time() + want > end - 90:
                until = t.strftime("%H:%MZ", t.gmtime(reset_at or t.time() + want))
                print(f"::error title=GitHub rate limit::{what}: rate-limited until {until}; not waiting {int(want)}s: "
                      f"the job ends first (JOB_END_EPOCH). Rerun after {until}.", flush=True)
                raise SystemExit(1)
            fn(want)

import json
import os
import sys
import time
import urllib.error
import urllib.request
from typing import Any, Callable, Mapping

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import deadline_http  # noqa: E402

BUILD_JOB = "build xcframework"
RESCUE_MINUTES = 20.0  # coordinator (claude-pool-coord), 2026-11-17: "If still unplaced after 20 min, it goes to Blacksmith"
WATCH_MINUTES = 100.0  # the build's own wait in its concurrency group plus RESCUE_MINUTES, bounded
POLL_S = 120.0  # at most WATCH_MINUTES * 60 / POLL_S (50) reads of one jobs page per run
# A watch that cannot read its jobs cannot rescue either: the dispatch and the cancel spend the same GITHUB_TOKEN
# budget the read was refused on. 2026-11-26 20:00-22:30Z: 17 watches held a Linux runner 236 min, 8 of them 18-42 min
# with every read a 403 (jobs 140147823858: 21 of 21; 140154316847: 13 of 13) and none dispatched. The watch now sleeps
# once to a rate-limit reset within RESCUE_MINUTES (time left to rescue), ends at a later one, and ends after
# BLIND_READS unread pages in a row.
BLIND_READS = 3
RESCUE_SWITCHES = ("pr-rescue", "on")
RESCUE_INPUT = "blacksmith"
OWNED_INPUT = "owned"
# rescue_tried of a first rescue that named no owned pool (Blacksmith only): never empty, so the rescued run's watch runs.
CHAIN_MARK = "blacksmith"
# (rescue_pool input, the variable naming that owned pool), in the order a rescue tries them.
OWNED_POOLS = (("ffi-pool", "CI_FFI_RELEASE_POOL"), ("promote", "CI_NEXT_PROMOTE_POOL"), ("side", "CI_SIDE_LANE_RUNNER"))
WORKFLOW_FILE = "app-ffi-release.yml"
API = "https://api.github.com"

WAIT, DONE, RESCUE = "wait", "done", "rescue"


def build_job(jobs: list[Mapping[str, Any]]) -> Mapping[str, Any] | None:
    """The build job of a run attempt's jobs, or None while GitHub has not created it."""
    return next((job for job in jobs if job.get("name") == BUILD_JOB), None)


def decide(job: Mapping[str, Any] | None, queued_since: float | None, now: float,
           minutes: float = RESCUE_MINUTES) -> tuple[str, float | None]:
    """(WAIT, DONE or RESCUE; the time the watch first saw the build queued with no runner, or None). Pure.

    DONE once the build has a runner or is no longer queued (running, finished, cancelled). RESCUE once it has stayed
    queued with no runner for `minutes` of this watch. A job not created yet, or one waiting for its concurrency group
    (status pending or waiting), resets nothing and rescues nothing."""
    if job is None:
        return WAIT, queued_since
    status = str(job.get("status") or "")
    if job.get("runner_name") or status in ("in_progress", "completed"):
        return DONE, queued_since
    if status != "queued":
        return WAIT, None
    since = now if queued_since is None else queued_since
    return (RESCUE if now - since >= minutes * 60 else WAIT), since


def tried_pools(value: str | None) -> list[str]:
    """The entries of a `rescue_tried` input (comma-separated pool keys, or CHAIN_MARK), in order, without blanks or
    repeats. Pure."""
    seen: list[str] = []
    for entry in (value or "").split(","):
        if (entry := entry.strip()) and entry not in seen:
            seen.append(entry)
    return seen


def rescue_inputs(switch: str, stuck_on: list[str] | tuple[str, ...], env: Mapping[str, str],
                  tried: list[str] | tuple[str, ...] = ()) -> dict[str, str] | None:
    """The rescue dispatch's inputs, or None to leave the build queued. TRIED: the rescue_tried entries of this run
    (empty for a first rescue). Pure.

    The chain records the owned pools it has named, by key, not the labels its builds sat on: a pool's build can ask
    for other labels than its variable names (the side pool's CI_SIDE_LANE_LABELS), so a label never proves which
    pool a build waited on. A rescued run never takes Blacksmith again: a placement that finds the same label live
    again wins over rescue_pool, and the untried owned pool would never be reached."""
    stuck = {str(label) for label in stuck_on or ()}
    named = [key for key, variable in OWNED_POOLS
             if key in tried or (env.get(variable) or "").strip() in stuck]
    pool = next((key for key, variable in OWNED_POOLS
                 if (env.get(variable) or "").strip() and key not in named), "")
    record = [key for key, _ in OWNED_POOLS if key in named or key == pool]
    carried = {"rescue_tried": ",".join(record) or CHAIN_MARK}
    if tried:
        return {"rescue": OWNED_INPUT, "rescue_pool": pool, **carried} if pool else None
    if switch.strip() in RESCUE_SWITCHES:
        return {"rescue": RESCUE_INPUT, "rescue_pool": pool, **carried}
    return {"rescue": OWNED_INPUT, "rescue_pool": pool, **carried} if pool else None


def _api(method: str, path: str, token: str, body: Mapping[str, Any] | None = None) -> Any:
    request = urllib.request.Request(
        f"{API}/{path}", method=method, data=None if body is None else json.dumps(body).encode(),
        headers={"Authorization": f"Bearer {token}", "Accept": "application/vnd.github+json",
                 "X-GitHub-Api-Version": "2022-11-28", "User-Agent": "cmux/app-ffi-rescue"})
    # deadline_http bounds the whole call, not each socket read (tests/test_ci_no_bare_urlopen.py); an HTTP error
    # status still raises urllib's HTTPError, as urlopen did.
    _status, raw, _headers = deadline_http.request(request, 30, raise_errors=True)
    return json.loads(raw) if raw else None


def _refused(error: BaseException) -> str:
    """ERROR with GitHub's reason when it is an HTTP refusal (scripts/ci/github_refusal.py)."""
    try:
        from github_refusal import describe  # noqa: PLC0415 - a log line only; a checkout without it says less
    except ImportError:
        return str(error)
    return describe(error)


def refused_until(error: BaseException, now: float) -> float | None:
    """The reset time of a rate-limit refusal (403 or 429 with x-ratelimit-remaining 0, or a retry-after), else
    None. Pure."""
    if not isinstance(error, urllib.error.HTTPError) or error.code not in (403, 429):
        return None
    headers = error.headers or {}
    try:
        if (headers.get("retry-after") or "").strip():
            return now + float(headers.get("retry-after"))
        if (headers.get("x-ratelimit-remaining") or "").strip() == "0":
            return float(headers.get("x-ratelimit-reset") or now)
    except ValueError:
        return None
    return None


def watch(env: Mapping[str, str], api: Callable[..., Any] = _api, clock: Callable[[], float] = time.time,
          sleep: Callable[[float], None] = time.sleep, out: Callable[[str], None] = print) -> str:
    """The watch loop: returns DONE, RESCUE (after dispatching and cancelling) or WAIT (the watch timed out)."""
    repo, run, attempt = env["GITHUB_REPOSITORY"], env["GITHUB_RUN_ID"], env.get("GITHUB_RUN_ATTEMPT") or "1"
    token, ref = env["GH_TOKEN"], env.get("GITHUB_REF_NAME") or "feat-cmux-next"
    switch = (env.get("CI_BLACKSMITH_MACOS") or "").strip()
    start, queued_since, unread = clock(), None, 0
    while True:
        now = clock()
        try:
            page = api("GET", f"repos/{repo}/actions/runs/{run}/attempts/{attempt}/jobs?per_page=100", token)
            jobs = list((page or {}).get("jobs") or [])
        except (urllib.error.URLError, TimeoutError, ValueError) as error:
            jobs, reset = None, refused_until(error, now)
            if reset is not None and reset > now + POLL_S:
                until = time.strftime('%H:%M:%SZ', time.gmtime(reset))
                if reset - now <= RESCUE_MINUTES * 60 and reset < start + WATCH_MINUTES * 60:
                    # A reset this close still leaves time to rescue: one sleep to it, no reads spent meanwhile.
                    out(f"jobs unread ({type(error).__name__}: {_refused(error)}), rate-limited until {until}: next read then")
                    job_deadline.sleep(reset - now + 1, "GitHub read (rate limit)", sleep=sleep)
                    continue
                out(f"::warning::jobs unread ({type(error).__name__}: {_refused(error)}), rate-limited until {until}: the "
                    f"watch cannot read or dispatch on this token before then, so it ends instead of holding the runner")
                return WAIT
            unread += 1
            if unread >= BLIND_READS:
                out(f"::warning::jobs unread ({type(error).__name__}: {_refused(error)}), {unread} reads in a row unread: the "
                    f"watch cannot read or dispatch on this token, so it ends instead of holding the runner")
                return WAIT
            out(f"jobs unread ({type(error).__name__}: {_refused(error)}); next read in {POLL_S:.0f} s")
        if jobs is not None:
            unread = 0
            verdict, queued_since = decide(build_job(jobs), queued_since, now)
            if verdict == DONE:
                out(f"{BUILD_JOB} has a runner or ended: nothing to rescue")
                return DONE
            if verdict == RESCUE:
                waited = (now - queued_since) / 60
                stuck_on = list((build_job(jobs) or {}).get("labels") or [])
                inputs = rescue_inputs(switch, stuck_on, env, tried_pools(env.get("RESCUE_TRIED")))
                if inputs is not None and env.get("FFI_UNIVERSAL") == "true":
                    # A stable release's universal run stays universal when rescued (app-ffi-release.yml ARM64 ONLY).
                    inputs["universal"] = "true"
                if inputs is None:
                    out(f"::warning::{BUILD_JOB} queued {waited:.0f} min with no runner on {', '.join(stuck_on)}; "
                        f"vars.CI_BLACKSMITH_MACOS is `{switch}` and no untried owned pool is set (named: "
                        f"{env.get('RESCUE_TRIED') or 'none'}), so it is left queued")
                    return WAIT
                where = (f"Blacksmith macOS if the rescued run's placement finds a live slot, else "
                         f"rescue_pool={inputs['rescue_pool'] or 'none'}" if inputs["rescue"] == RESCUE_INPUT
                         else f"the owned pool rescue_pool={inputs['rescue_pool']}")
                out(f"::warning::{BUILD_JOB} queued {waited:.0f} min with no runner on {', '.join(stuck_on)}: "
                    f"dispatching {WORKFLOW_FILE} on {ref} with rescue={inputs['rescue']} ({where}), then cancelling "
                    f"run {run} (hq#3690)")
                api("POST", f"repos/{repo}/actions/workflows/{WORKFLOW_FILE}/dispatches", token,
                    {"ref": ref, "inputs": inputs})
                api("POST", f"repos/{repo}/actions/runs/{run}/cancel", token)
                return RESCUE
        if now - start >= WATCH_MINUTES * 60:
            out(f"watched {WATCH_MINUTES:.0f} min; {BUILD_JOB} never stayed queued {RESCUE_MINUTES:.0f} min on a label")
            return WAIT
        sleep(POLL_S)


def main() -> int:
    watch(os.environ)
    return 0


if __name__ == "__main__":
    sys.exit(main())
