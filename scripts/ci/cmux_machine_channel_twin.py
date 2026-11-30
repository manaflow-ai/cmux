#!/usr/bin/env python3
"""A feat-cmux-next push whose build an earlier push already makes (TWIN_BUILD, cmux-machine-channel.yml).

`find SHA` prints the run id of the newest earlier cmux-machine-channel.yml push run that builds SHA's code, or
nothing: SHA's first-parent ancestors with SHA's v2 tree key (a merge that moved no build input has its
parent's key), newest first, whose push run's x86_64 build is queued, running or passed. Of the 60
feat-cmux-next merges 00:30-01:05Z on 2026-11-28, 42 had their parent's key (18 runs of equal keys, one 13
long), and each of the 42 queued its own 14-minute thin build of bytes another run was already building:
three build lanes for a merge every 35 s. A run that took another run's build (a PR head's, or its own twin)
built nothing and is passed over.

`wait RUN --target T ...` prints RUN once its machine-channel artifacts for every T are there, waiting up to
--wait seconds; nothing when the run's build for a target ended without one (the push is then carried by
the next point, which is forward-only: the same inputs would have failed this push's own build too).

NO_SELF_WAITER: point-x86_64 waits for its own run's build job, not a `wait` on its own run. That waiter
(POINT_AT_UPLOAD) held a runner through the build to skip the build job's 266-356 s delta save: 1,718
runner-min over 206 runs 01-07Z on 2026-11-29 for 32 points.

TWIN_BEFORE_ITS_BUILD: an ancestor's build counts before its build job exists. Its x86_64 lane queued or
running (any "build-machine-channel x86_64 lane N / ..." job live: the build job is listed only after "select
binary targets") is taken, and an ancestor whose plan is still deciding is read again every PLAN_POLL_S for up to
PLAN_WAIT_S. In all 18 duplicate thin builds of 24 h to 08:00Z on 2026-11-30 (ci50k cut c), the push's plan ended
before its same-key ancestor's build job was listed, so `find` saw no build and queued a second 14-minute build of
the same bytes. Latency: the ancestor's build started first, so its artifact lands no later than this push's own
would; the plan waits at most PLAN_WAIT_S, and only while a same-key ancestor's plan is live.

`carry SHA` prints the newest commit of origin/feat-cmux-next's first-parent line whose every commit from SHA
up to it has SHA's v2 tree key, SHA itself when none does or the line is unreadable (ONCE_PER_TREE): the point
jobs name it, so a push that found SHA's run as its twin is pointed by SHA's run and waits for nothing. The
twin-x86_64 and twin-linux waiters this replaces held cmux-linux runners for about 580 min in the 24 h to
08:00Z 2026-11-30, the Linux one 43 min a job against a build of about 29.

Every `find` lookup that fails prints nothing, and the push builds as before.

WAIT_THROUGH_REFUSALS: a `wait` read that fails (a 403 for the cmux-bot App's spent hourly quota, a 5xx, a
timeout) is one miss, and the wait polls again until its --wait budget, which outlasts the quota's hourly reset.
It used to end the wait at once with nothing, so the point job skipped: run 46156562765's own-run waiter read
"API rate limit exceeded for installation" at 14:49:15Z on 2026-11-28, 6 s into a build that then uploaded,
and its point never ran. No run pointed the channel from 13:11:58Z (d0e92049e) while merges landed every
minute or so.
"""

from __future__ import annotations

import argparse
import importlib.util
import json
import os
import re
import subprocess
import sys
import time
import urllib.parse
from pathlib import Path
from typing import Callable

ROOT = Path(__file__).resolve().parents[2]
BASE = "feat-cmux-next"
WORKFLOW = "cmux-machine-channel.yml"
# How far back the same key is followed (first parents), and how many runs' jobs are read for it.
MAX_DEPTH = 30
MAX_JOB_READS = 6
LIVE = {"queued", "in_progress", "waiting", "pending", "requested"}
PLAN_JOB = "does the machine channel need this commit"
# TWIN_BEFORE_ITS_BUILD: a live ancestor plan takes ~40 s; the plan step's own bound is 120 s.
PLAN_WAIT_S = 75.0
PLAN_POLL_S = 10.0

Api = Callable[[str], object]


def log(msg: str) -> None:
    print(f"twin: {msg}", file=sys.stderr)


def _load(name: str, file: str):
    spec = importlib.util.spec_from_file_location(name, ROOT / "scripts/ci" / file)
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


def build_job(target: str) -> re.Pattern[str]:
    # "build-machine-channel x86_64 lane N / build TARGET" (FREE_LANE) or "build-machine-channel / build TARGET".
    return re.compile(rf"^build-machine-channel( [a-z0-9_]+ lane \d+)? / build {re.escape(target)}$")


X86 = "x86_64-unknown-linux-musl"


def first_parents(sha: str, depth: int = MAX_DEPTH) -> list[str]:
    out = subprocess.run(
        ["git", "-C", str(ROOT), "rev-list", "--first-parent", f"--max-count={depth + 1}", sha],
        check=False, capture_output=True, text=True, timeout=60,
    )
    return out.stdout.split()[1:] if out.returncode == 0 else []


def same_key_ancestors(sha: str, key: Callable[[str], str], parents: Callable[[str], list[str]] = first_parents
                       ) -> list[str]:
    """SHA's first-parent ancestors, newest first, up to the first one with another v2 tree key."""
    mine = key(sha)
    if not mine:
        return []
    found = []
    for rev in parents(sha):
        if key(rev) != mine:
            break
        found.append(rev)
    return found


def lane_job(target: str) -> re.Pattern[str]:
    # Any job of TARGET's build lane: "build-machine-channel x86_64 lane N / ..." or "build-machine-channel / ...".
    arch = target.split("-")[0]
    return re.compile(rf"^build-machine-channel( {re.escape(arch)} lane \d+)? / ")


def _verdict(jobs: list[dict], target: str) -> str:
    """"build" when the run builds TARGET (its build job live or passed, or its lane live before the build job is
    listed), "deciding" while its plan is live and nothing of its lane is listed yet, else "none"."""
    build, lane = build_job(target), lane_job(target)
    if any(build.match(j.get("name", "")) and (j.get("status") in LIVE or j.get("conclusion") == "success")
           for j in jobs):
        return "build"
    if any(lane.match(j.get("name", "")) and not build.match(j.get("name", "")) and j.get("status") in LIVE
           for j in jobs) and not any(build.match(j.get("name", "")) for j in jobs):
        return "build"  # TWIN_BEFORE_ITS_BUILD: the lane is queued or between its jobs
    if any(j.get("name") == PLAN_JOB and j.get("status") in LIVE for j in jobs):
        return "deciding"
    return "none"


def find(api: Api, sha: str, key: Callable[[str], str], parents: Callable[[str], list[str]] = first_parents,
         sleep: Callable[[float], None] = time.sleep, now: Callable[[], float] = time.monotonic) -> int | None:
    twins = same_key_ancestors(sha, key, parents)
    if not twins:
        log(f"{sha[:12]}'s parent has another tree key: build here")
        return None
    branch = urllib.parse.quote(BASE, safe="")
    runs = (api(f"actions/workflows/{WORKFLOW}/runs?branch={branch}&event=push&per_page=100") or {}).get(
        "workflow_runs", []
    )
    by_sha: dict[str, list[dict]] = {}
    for run in sorted(runs, key=lambda r: r.get("id", 0), reverse=True):
        by_sha.setdefault(run.get("head_sha") or "", []).append(run)
    reads, deadline = 0, now() + PLAN_WAIT_S
    for rev in twins:
        for run in by_sha.get(rev, []):
            if reads >= MAX_JOB_READS:
                log(f"read {reads} runs' jobs for {len(twins)} same-key ancestors, none builds: build here")
                return None
            reads += 1
            while True:
                jobs = (api(f"actions/runs/{run['id']}/jobs?per_page=100") or {}).get("jobs", [])
                verdict = _verdict(jobs, X86)
                if verdict != "deciding" or now() >= deadline:
                    break
                log(f"run {run['id']} of {rev[:12]} is still planning: reading it again in {PLAN_POLL_S:.0f} s")
                sleep(PLAN_POLL_S)
            if verdict == "build":
                log(f"run {run['id']} of {rev[:12]} builds this tree key: take it")
                return int(run["id"])
    log(f"{len(twins)} same-key ancestors, none with a live or passed x86_64 build: build here")
    return None


def first_parent_line(ref: str = f"origin/{BASE}", depth: int = 2 * MAX_DEPTH) -> list[str]:
    out = subprocess.run(
        ["git", "-C", str(ROOT), "rev-list", "--first-parent", f"--max-count={depth}", ref],
        check=False, capture_output=True, text=True, timeout=60,
    )
    return out.stdout.split() if out.returncode == 0 else []


def carry(sha: str, key: Callable[[str], str], line: list[str]) -> str:
    """The newest commit of LINE (first parents, newest first) reached from SHA through commits of SHA's key."""
    if sha not in line:
        log(f"{sha[:12]} is not on the line read: name it")
        return sha
    mine = key(sha)
    if not mine:
        return sha
    newest = sha
    for rev in reversed(line[: line.index(sha)]):
        if key(rev) != mine:
            break
        newest = rev
    if newest != sha:
        log(f"{newest[:12]} is the newest commit with {sha[:12]}'s tree key: name it")
    return newest


def wait(api: Api, run_id: int, targets: list[str], prefix: str, wait_s: float,
         sleep: Callable[[float], None] = time.sleep, now: Callable[[], float] = time.monotonic) -> int | None:
    want = {f"{prefix}cmux-tui-{t}" for t in targets}
    deadline = now() + wait_s
    while True:
        try:
            done, run = _wait_once(api, run_id, targets, prefix, want)
        except Exception as exc:  # WAIT_THROUGH_REFUSALS (see the module docstring): one read, not the wait
            log(f"read failed, still waiting: {exc}")
            done, run = False, None
        if done:
            return run
        if now() >= deadline:
            log(f"run {run_id} has no {', '.join(sorted(want))} in {wait_s:.0f} s")
            return None
        sleep(60)


def _wait_once(api: Api, run_id: int, targets: list[str], prefix: str, want: set[str]) -> tuple[bool, int | None]:
    """(done, run) after one look: done with run when every artifact is there, done with None when a build ended
    without one, not done while it is still coming."""
    have = {
        a["name"]
        for a in (api(f"actions/runs/{run_id}/artifacts?per_page=100") or {}).get("artifacts", [])
        if not a.get("expired")
    }
    if want <= have:
        log(f"run {run_id} has {', '.join(sorted(want))}")
        return True, run_id
    jobs = (api(f"actions/runs/{run_id}/jobs?per_page=100") or {}).get("jobs", [])
    for t in targets:
        if f"{prefix}cmux-tui-{t}" in have:
            continue
        mine = [j for j in jobs if build_job(t).match(j.get("name", ""))]
        if mine and all(j.get("status") == "completed" for j in mine):
            # Its last artifact upload can trail the job's end by a moment: one more read.
            again = {
                a["name"] for a in (api(f"actions/runs/{run_id}/artifacts?per_page=100") or {}).get("artifacts", [])
                if not a.get("expired")
            }
            if want <= again:
                return True, run_id
            log(f"run {run_id}'s {t} build ended ({mine[0].get('conclusion')}) with no artifact")
            return True, None
        # A lane build superseded while pending ends before its build job is listed (run 46131463895: the
        # x86_64 lane's "select binary targets" cancelled after 6 min pending): nothing will come.
        lane = [j for j in jobs if j.get("name", "").startswith(f"build-machine-channel {t.split('-')[0]} ")]
        if not mine and lane and all(j.get("status") == "completed" for j in lane) and any(
                j.get("conclusion") not in ("success", "skipped") for j in lane):
            log(f"run {run_id}'s {t} build lane ended ({', '.join(sorted({str(j.get('conclusion')) for j in lane}))}) with no build")
            return True, None
    return False, None


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    sub = ap.add_subparsers(dest="cmd", required=True)
    f = sub.add_parser("find")
    f.add_argument("sha")
    w = sub.add_parser("wait")
    w.add_argument("run", type=int)
    w.add_argument("--target", action="append", required=True)
    w.add_argument("--wait", type=float, default=1500)
    w.add_argument("--prefix", default="")
    c = sub.add_parser("carry")
    c.add_argument("sha")
    c.add_argument("--ref", default=f"origin/{BASE}")
    for p in (f, w):
        p.add_argument("--repo", default=os.environ.get("GITHUB_REPOSITORY", "manaflow-ai/cmux"))
    args = ap.parse_args(argv)
    if args.cmd == "carry":
        tk = _load("cmux_tui_tree_key", "cmux_tui_tree_key.py")

        def key_of(rev: str) -> str:
            try:
                return tk.tree_key(rev, "v2")
            except Exception:  # an unreadable revision ends the walk
                return ""

        try:
            print(carry(args.sha, key_of, first_parent_line(args.ref)))
        except Exception as exc:  # any miss names SHA, as before ONCE_PER_TREE
            log(f"carry failed: {exc}")
            print(args.sha)
        return 0
    token = os.environ.get("GH_TOKEN", "")
    if not token:
        log("no GH_TOKEN")
        return 0
    api = _load("pr_head", "cmux_machine_channel_pr_head.py").github_api(args.repo, token)
    try:
        if args.cmd == "find":
            tk = _load("cmux_tui_tree_key", "cmux_tui_tree_key.py")

            def key(rev: str) -> str:
                try:
                    return tk.tree_key(rev, "v2")
                except Exception:  # an unreadable revision ends the walk
                    return ""

            run = find(api, args.sha, key)
        else:
            prefix = args.prefix or json.loads(
                (ROOT / "scripts/cmux-next/cmux-tui-build-profiles.json").read_text()
            )["machine_channel"]["artifact_prefix"]
            run = wait(api, args.run, args.target, prefix, args.wait)
    except Exception as exc:  # a miss falls back: find builds here, wait points nothing
        log(f"lookup failed: {exc}")
        run = None
    if run:
        print(run)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
