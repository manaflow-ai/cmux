#!/usr/bin/env python3
"""Dispatch `cmux ios verify (auto)` again for heads whose simulator steps were parked in the fleet queue and have run.

cmux-next-ios-verify-auto.yml's verify job held a Mac gateway runner while its simulator steps waited in the fleet
queue, whose p90 wait was 272-295 min on 2026-11-28 against the job's 150 min bound: in one hour 4 of 17 verify jobs
were cancelled at 150 min and 2 more ran 114 and 122 min, about 740 of the workflow's 888 runner minutes, and none of
them posted a record (job 141098698495: "step c1ec4df778628e734c89d987 still queued after 141 min"). Now
ios_verify.py --queue-timeout stops waiting (exit 75, the steps keep their place) and the job saves an empty cache
keyed PARKED_PREFIX + "PR-HEAD-ID.ID" (one cheap list here, no artifact or comment). This, on a schedule:

1. lists the parked keys (one API read);
2. drops a key older than MAX_AGE_S, or whose pull request is closed or moved past that head;
3. reads each step with `cmux-ci status ID`; a step still LIVE keeps the key for the next pass. The scheduled job
   runs on cmux-linux, which has no route to the tailnet-only controller (tests/test_ci_gateway_jobs_on_linux.py
   bars a new gateway Mac job), so there every step reads "unread" and the head is dispatched: that run parks
   again after REQUEUE_QUEUE_TIMEOUT if its steps are still queued;
4. otherwise dispatches the verify run for that head (it attaches to the same steps by their keys, which the
   controller answers with the step it has, done or archived, and posts the record), and drops the key.

A dispatched run that finds a step queued again (a step another head superseded) parks it again.

Each re-park is a new cache entry with a new created_at, so before 2026-11-29 a head whose steps stayed queued was
never MAX_AGE_S old: the same open heads (#47897, #48371, #51212, #54057, #55847, #57488) were dispatched every
15-20 min all day, each run ~2-3 min of a Mac gateway runner to park again, and duplicate dispatches cancelled each
other (06:21-07:38Z 11-29: 200 dispatched runs for 175 heads). The key now carries the first park time and the park
count (-tEPOCH-nN; the dispatch passes them back as parked_since and park_n, and the re-park writes n+1), so MAX_AGE_S
counts from the first park, and a head re-parked n times waits backoff_s(n) (20, 40, 80, 160, then 180 min) after its
last park before the next dispatch: ~7 dispatches in 12 h in place of ~40. Leo, 2026-11-27: "de facto, im asking for
99% fewer minutes of ci time, period."
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import re
import subprocess
import sys

PARKED_PREFIX = "ios-verify-parked-"
# `none`: a request job parked a head no fleet step holds yet (it got no dispatch through a spent rate limit).
# -tEPOCH-nN: the first park time and the park count a re-park carries (absent on a first park and on older keys).
KEY = re.compile(r"^ios-verify-parked-(\d+)-([0-9a-f]{40})-([0-9a-f.]+|none)(?:-t(\d+)-n(\d+))?$")
# The controller's states for a step that has not ended yet (build-fleet/ci-client.py); any other answer, an unread
# step included, ends the wait: the dispatched run reattaches by key, or runs the step again.
LIVE = {"queued", "claimed", "leased", "preparing", "running", "artifact_pending"}
MAX_AGE_S = 12 * 3600
MAX_DISPATCH = 10
WORKFLOW = "cmux-next-ios-verify-auto.yml"
REQUEUE_QUEUE_TIMEOUT = "120"
BACKOFF_FIRST_S = 20 * 60
BACKOFF_MAX_S = 180 * 60


def backoff_s(n: int) -> int:
    """Seconds after its n-th park before a head is dispatched again: 20 min doubling, capped at 180 min."""
    return min(BACKOFF_FIRST_S * 2 ** max(n - 1, 0), BACKOFF_MAX_S)


def run(*cmd: str, timeout: int = 120) -> subprocess.CompletedProcess:
    return subprocess.run(list(cmd), capture_output=True, text=True, timeout=timeout)


def parse(key: str) -> tuple[int, str, list[str]] | None:
    m = KEY.match(key)
    if not m:
        return None
    ids = [] if m.group(3) == "none" else [i for i in m.group(3).split(".") if i]
    return int(m.group(1)), m.group(2), ids


def park_marks(key: str) -> tuple[int | None, int]:
    """(first park epoch or None for a key from before the marks, park count) of a parked key."""
    m = KEY.match(key)
    if not m or m.group(4) is None:
        return None, 1
    return int(m.group(4)), max(int(m.group(5)), 1)


def created_epoch(entry: dict) -> int:
    made = entry.get("created_at") or entry.get("last_accessed_at") or ""
    return int(dt.datetime.fromisoformat(made.replace("Z", "+00:00")).timestamp())


def age_s(created_at: str, now: dt.datetime) -> float:
    return (now - dt.datetime.fromisoformat(created_at.replace("Z", "+00:00"))).total_seconds()


def parked(repo: str, gh=run) -> list[dict]:
    p = gh("gh", "api", f"repos/{repo}/actions/caches?key={PARKED_PREFIX}&per_page=100")
    if p.returncode != 0:
        raise SystemExit(f"ios verify requeue: caches not listed: {p.stderr.strip()[-300:]}")
    return json.loads(p.stdout or "{}").get("actions_caches") or []


def step_state(step_id: str, ci=run) -> str:
    try:
        p = ci("cmux-ci", "status", step_id)
        return (json.loads(p.stdout) if p.returncode == 0 else {}).get("state") or "unread"
    except (ValueError, subprocess.TimeoutExpired, OSError):
        return "unread"


def decide(entry: dict, repo: str, now: dt.datetime, gh=run, ci=run) -> tuple[str, str]:
    """('drop' | 'wait' | 'dispatch', why) for one parked cache entry."""
    got = parse(entry.get("key") or "")
    if got is None:
        return "drop", "not a parked key"
    pr, sha, ids = got
    since, n = park_marks(entry["key"])
    last = age_s(entry.get("created_at") or entry.get("last_accessed_at") or "", now)
    first = now.timestamp() - since if since is not None else last
    if first > MAX_AGE_S:
        return "drop", f"first parked over {MAX_AGE_S // 3600} h ago"
    if last < backoff_s(n):
        return "wait", f"park {n} was {int(last // 60)} min ago; next dispatch at {backoff_s(n) // 60} min"
    p = gh("gh", "api", f"repos/{repo}/pulls/{pr}", "--jq", '[.state, .head.sha] | @tsv')
    if p.returncode != 0:
        return "wait", f"#{pr} not read"
    state, _, head = p.stdout.strip().partition("\t")
    if state != "open":
        return "drop", f"#{pr} is {state}"
    if head != sha:
        return "drop", f"#{pr} moved to {head[:12]}; that head has its own run"
    live = [(i, s) for i in ids if (s := step_state(i, ci)) in LIVE]
    if live:
        return "wait", ", ".join(f"{i} {s}" for i, s in live)
    return "dispatch", f"#{pr} at {sha[:12]}: steps {', '.join(ids) or 'none'} ended"


def live_heads(repo: str, gh=None) -> set[str] | None:
    """Head SHAs with a verify run queued or in progress (two list reads); None when a read failed (dispatch as before)."""
    gh = gh or run
    shas: set[str] = set()
    for status in ("queued", "in_progress"):
        p = gh("gh", "api", "-X", "GET", f"repos/{repo}/actions/workflows/{WORKFLOW}/runs",
               "-f", "event=workflow_dispatch", "-f", f"status={status}", "-f", "per_page=100",
               "--jq", '.workflow_runs[].display_title')
        if p.returncode != 0:
            return None
        shas.update(m.group(1) for m in re.finditer(r" at ([0-9a-f]{40})$", p.stdout, re.M))
    return shas


def has_record(repo: str, pr: int, sha: str) -> bool:
    """True when the head already has a passing ios-flows record (scripts/ci/proof_record.py gate); any other answer,
    an unread one included, is False and the head is dispatched as before."""
    script = os.path.join(os.path.dirname(os.path.abspath(__file__)), "proof_record.py")
    if not os.path.exists(script):
        return False
    env = {**os.environ, "REPO": repo, "PR": str(pr), "SHA": sha}
    try:
        p = subprocess.run([sys.executable, "-I", script, "gate", "--suite", "ios-flows"], capture_output=True,
                           text=True, timeout=120, env=env)
    except (subprocess.TimeoutExpired, OSError):
        return False
    return p.returncode == 0 and p.stdout.split("\t", 1)[0].strip() == "success"


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--repo", default=os.environ.get("REPO", ""))
    ap.add_argument("--dry-run", action="store_true")
    a = ap.parse_args(argv)
    now = dt.datetime.now(dt.timezone.utc)
    sent = 0
    live = None
    for entry in parked(a.repo):
        verdict, why = decide(entry, a.repo, now)
        key = entry["key"]
        if verdict == "dispatch":
            # The same SHA is never dispatched twice at once or after it is green: a run already queued or running at
            # it attaches to the steps and posts or parks itself, and a passing record needs no run.
            pr, sha, _ = parse(key)
            if live is None:
                live = live_heads(a.repo) or set()
            if sha in live:
                verdict, why = "wait", f"#{pr} at {sha[:12]}: a verify run is already queued or running"
            elif has_record(a.repo, pr, sha):
                verdict, why = "drop", f"#{pr} at {sha[:12]}: already has a passing ios-flows record"
        if verdict == "dispatch" and sent >= MAX_DISPATCH:
            verdict, why = "wait", f"{MAX_DISPATCH} dispatched this pass"
        print(f"{verdict}: {key}: {why}")
        if a.dry_run or verdict == "wait":
            continue
        if verdict == "dispatch":
            pr, sha, _ = parse(key)
            since, n = park_marks(key)
            if since is None:
                since = created_epoch(entry)
            p = run("gh", "workflow", "run", WORKFLOW, "--repo", a.repo, "--ref", "feat-cmux-next",
                    "-f", f"pr={pr}", "-f", f"sha={sha}", "-f", f"queue_timeout={REQUEUE_QUEUE_TIMEOUT}",
                    "-f", f"parked_since={since}", "-f", f"park_n={n}")
            if p.returncode != 0:
                print(f"  dispatch refused: {p.stderr.strip()[-300:]}; kept for the next pass")
                continue
            sent += 1
            live.add(sha)
        d = run("gh", "api", "-X", "DELETE", f"repos/{a.repo}/actions/caches?key={key}")
        if d.returncode != 0:
            print(f"  key not dropped: {d.stderr.strip()[-200:]}")
    print(f"ios verify requeue: {sent} dispatched")
    return 0


if __name__ == "__main__":
    sys.exit(main())
