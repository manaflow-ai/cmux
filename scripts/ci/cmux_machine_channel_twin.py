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

Every `find` lookup that fails prints nothing, and the push builds as before.

TWIN_NO_WAITER: a twin push holds no runner while its ancestor builds. Its plan takes one `wait --wait 0` look per
point (x86_64; x86_64 and aarch64): an ancestor build that is done is taken at once, as before; one still running
is left to the ancestor, whose point jobs name `head SHA --tip REF`: the newest commit at the branch tip's first
parents whose run of equal v2 tree keys reaches back to SHA. The twin is on the branch before its own run starts,
so a point that comes after the twin's look always sees it; a look after that point finds the build done.
The two waiter jobs (twin-x86_64, twin-linux) each held a cmux-linux runner, polling once a minute, for the rest of
the ancestor's build (x86_64 then aarch64, 15-40 min) on every twin push.

WAIT_THROUGH_REFUSALS: a `wait` read that fails (a 403 for the cmux-bot App's spent hourly quota, a 5xx, a
timeout) is one miss, and the wait polls again until its --wait budget, which outlasts the quota's hourly reset.
It used to end the wait at once with nothing, so the point job skipped: run 46156562765's own-run waiter read
"API rate limit exceeded for installation" at 14:49:15Z on 2026-11-28, 6 s into a build that then uploaded,
and its point never ran. No run pointed the channel from 13:11:58Z (d0e92049e) while merges landed every
minute or so.

PENDING_LANE: `find` takes an ancestor whose x86_64 build lane is still queued for its group, not only one whose
`build x86_64-unknown-linux-musl` job is listed. A lane waiting on its concurrency group lists no build job yet, so
the twin built the same bytes again: run 46564835416 (578ae30c, 2026-12-01 02:56Z) logged "2 same-key ancestors,
none with a live or passed x86_64 build" while run 46564034373 (01ea461c, its parent, same v2 tree key) held lane 1
pending from 02:50:32Z to 02:58:46Z; both then built x86_64 (11 and 18 min). All 4 machine-channel builds the
ci-job-verdicts pass called waste:no-signal-for-diff (02:21-03:20Z) were such same-key rebuilds. A pending lane a
newer push supersedes ends with no build: that push builds (or is a later tree), and the point is forward-only.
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
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
from ci_process_tree import run_bounded  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
BASE = "feat-cmux-next"
WORKFLOW = "cmux-machine-channel.yml"
# How far back the same key is followed (first parents), and how many runs' jobs are read for it.
MAX_DEPTH = 30
MAX_JOB_READS = 6
LIVE = {"queued", "in_progress", "waiting", "pending", "requested"}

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
# Every job of a push run's x86_64 build lane: the caller while it waits for its group, then its inner jobs.
LANE_X86 = "build-machine-channel x86_64 lane "


def first_parents(sha: str, depth: int = MAX_DEPTH) -> list[str]:
    out = run_bounded(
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


def newest_same_key(sha: str, tip: str, key: Callable[[str], str],
                    parents: Callable[[str], list[str]] = first_parents) -> str:
    """The newest commit on TIP's first-parent line whose run of equal tree keys reaches back to SHA; SHA itself
    when SHA is not on that line (within MAX_DEPTH), its key is unreadable, or the commit after it moved an input."""
    line = [tip] + parents(tip)
    if sha not in line:
        log(f"{sha[:12]} is not within {MAX_DEPTH} first parents of {tip[:12]}: point it")
        return sha
    i = line.index(sha)
    mine = key(sha)
    if not mine:
        return sha
    j = i
    while j > 0 and key(line[j - 1]) == mine:
        j -= 1
    if j < i:
        log(f"{line[j][:12]} has {sha[:12]}'s tree key, {i - j} commit(s) newer: point it")
    return line[j]


def find(api: Api, sha: str, key: Callable[[str], str], parents: Callable[[str], list[str]] = first_parents
         ) -> int | None:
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
    pattern, reads = build_job(X86), 0
    for rev in twins:
        for run in by_sha.get(rev, []):
            if reads >= MAX_JOB_READS:
                log(f"read {reads} runs' jobs for {len(twins)} same-key ancestors, none builds: build here")
                return None
            reads += 1
            jobs = (api(f"actions/runs/{run['id']}/jobs?per_page=100") or {}).get("jobs", [])
            for job in jobs:
                name = job.get("name", "")
                # PENDING_LANE (module docstring): a lane still waiting for its group lists no build TARGET job yet.
                if pattern.match(name):
                    took = job.get("status") in LIVE or job.get("conclusion") == "success"
                else:
                    took = name.startswith(LANE_X86) and job.get("status") in LIVE
                if took:
                    log(f"run {run['id']} of {rev[:12]} builds this tree key ({name}: {job.get('status')}): take it")
                    return int(run["id"])
    log(f"{len(twins)} same-key ancestors, none with a live or passed x86_64 build: build here")
    return None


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


def _key() -> Callable[[str], str]:
    tk = _load("cmux_tui_tree_key", "cmux_tui_tree_key.py")

    def key(rev: str) -> str:
        try:
            return tk.tree_key(rev, "v2")
        except Exception:  # an unreadable revision ends the walk
            return ""

    return key


def head(sha: str, tip: str) -> str:
    """`head`: the commit a point names (TWIN_NO_WAITER); SHA on any failure. Needs no token."""
    try:
        out = run_bounded(["git", "-C", str(ROOT), "rev-parse", "--verify", f"{tip}^{{commit}}"],
                             check=False, capture_output=True, text=True, timeout=60)
        if out.returncode != 0:
            log(f"no {tip}: point {sha[:12]}")
            return sha
        return newest_same_key(sha, out.stdout.strip(), _key())
    except Exception as exc:
        log(f"head lookup failed: {exc}")
        return sha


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
    h = sub.add_parser("head")
    h.add_argument("sha")
    h.add_argument("--tip", default="FETCH_HEAD")
    if argv[:1] == ["head"]:
        args = h.parse_args(argv[1:])
        print(head(args.sha, args.tip))
        return 0
    for p in (f, w):
        p.add_argument("--repo", default=os.environ.get("GITHUB_REPOSITORY", "manaflow-ai/cmux"))
    args = ap.parse_args(argv)
    token = os.environ.get("GH_TOKEN", "")
    if not token:
        log("no GH_TOKEN")
        return 0
    api = _load("pr_head", "cmux_machine_channel_pr_head.py").github_api(args.repo, token, os.environ.get("GH_FALLBACK_TOKEN", ""))
    try:
        if args.cmd == "find":
            run = find(api, args.sha, _key())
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
