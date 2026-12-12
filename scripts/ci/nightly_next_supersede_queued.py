#!/usr/bin/env python3
"""The newest nightly-next build cancels older nightly-next runs that are proven useless, before they take a signer
or the kept build tree.

Leo, 2026-12-09: "we can always do it if it's proven useless builds". 2026-12-09 06:30Z: the signer pick refused
with "7 open nightly-next loop runs (more than 6)" while run 48235160218's nightly-next-one sat queued 42 min: one
older run (48231023265) had waited 100 min in admission for a commit two newer runs contain, and three published
runs (48190382536, 48204019097, 48205583279) stayed open for hours on a nightly-next-prebuild that never started.

A candidate C (nightly.yml on nightly-next, created before this run R, attempt 1, a push run or a "Retry
nightly-next" loop retry; finish, republish, resume and restore runs are never touched) is cancelled when either:
  - superseded: every job C has started is a pre-signer control job (PRE: decide, resolve, admission, the signer
    pick, checks), so C holds no signer and no build tree and has signed nothing, and GitHub's compare says R's
    commit equals or is ahead of C's (behind_by 0); or
  - stale prebuild: C's nightly-next-one already succeeded (its build is out) and its only unfinished jobs are
    nightly-next-prebuild jobs that never started.
A started nightly-next-one, prebuild, build, hedge, signing or publishing job always keeps the run. Jobs are read
twice (before the decision and again just before the cancel); any read failure keeps the run. Every cancel and
every kept candidate is logged with its reason.
NIGHTLY_NEXT_SUPERSEDE_QUEUED=off does nothing; =dry logs the decisions and cancels nothing.
"""
from __future__ import annotations

import json
import os
import re
import subprocess
import sys
import time

OPEN = ("queued", "pending", "waiting", "requested", "in_progress")
# Jobs that hold no signer and no build tree. A started job outside this list keeps the run.
PRE = (
    "runner-preflight", "decide", "resolve-nightly-cmux-tui-client", "nightly webview checks before the signer",
    "nightly App Store shelf", "macos-matrix-due", "macos-matrix-nightly dmg wait", "admit-nightly-next-source",
    "pick-nightly-next-signer", "supersede-queued-nightly-next", "early-nightly-webviews", "check-nightly-webviews",
    "check-nightly-app-store-shelf", "report-nightly-shelf-red",
)
RETRY_TITLE = re.compile(r"^Retry nightly-next \(\d of \d\)$")


# The read that failed on 2026-12-10 (run 48481536684, "cannot read this run (CalledProcessError)") threw away gh's
# stderr, so the warning never said whether it was the API budget (GH_BUDGET_WAIT_MAX_SECONDS=0 refuses at once when the
# runner's token budget is spent), a 5xx or auth. A failed call now keeps gh's own words in the error and is tried
# again after a short bounded wait: a budget or 5xx blip must not leave 20+ queued nightly-next runs uncancelled.
# Detector: test_nightly_next_supersede_queued.GhRetry.
TRIES = 3
BACKOFF_S = (3, 10)


class GhError(RuntimeError):
    pass


def gh(args, *, token=None, run=subprocess.run, sleep=time.sleep):
    env = {**os.environ, "GH_BUDGET_WAIT_MAX_SECONDS": "0"}
    if token:
        env["GH_TOKEN"] = token
    for attempt in range(TRIES):
        try:
            result = run(["gh", "api", *args], check=True, capture_output=True, text=True, timeout=30, env=env)
            return json.loads(result.stdout) if result.stdout.strip() else None
        except subprocess.CalledProcessError as error:
            said = " ".join(str(error.stderr or error.stdout or "").split())[:200]
            failure = GhError(f"gh api exited {error.returncode}: {said}")
        except subprocess.TimeoutExpired:
            failure = GhError("gh api timed out after 30 s")
        if attempt + 1 < TRIES:
            sleep(BACKOFF_S[min(attempt, len(BACKOFF_S) - 1)])
    raise failure


# Nightly-next run 48981756705 (2026-12-12): every read here 403'd because the job's github.token draws on the
# repository's one 5000/h installation budget, which the other workflows had spent (0 left 13:50-14:04Z). The reads
# (runs, jobs, compare) now go on SUPERSEDE_READ_TOKEN, a CI pool token the workflow picks with headroom, and fall back to
# the job token when it is unset or refused. The cancel stays on the job token, the one with actions: write.
# Detector: test_nightly_next_supersede_queued.ReadToken.
class Api:
    def __init__(self, repo, call=gh, read_token=None):
        self.repo, self._call, self.read_token = repo, call, read_token

    def call(self, args):
        if self.read_token:
            try:
                return self._call(args, token=self.read_token)
            except GhError:
                pass
        return self._call(args)

    def open_runs(self):
        runs = {}
        for status in OPEN:
            data = self.call([f"repos/{self.repo}/actions/workflows/nightly.yml/runs?branch=nightly-next"
                              f"&status={status}&per_page=100"])
            for run in (data or {}).get("workflow_runs", []):
                runs[run["id"]] = run
        return list(runs.values())

    def run(self, run_id):
        return self.call([f"repos/{self.repo}/actions/runs/{run_id}"])

    def jobs(self, run_id):
        data = self.call([f"repos/{self.repo}/actions/runs/{run_id}/jobs?per_page=100&filter=latest"]) or {}
        jobs = data.get("jobs")
        if not isinstance(jobs, list) or data.get("total_count", len(jobs)) > len(jobs):
            raise RuntimeError("incomplete job list")
        return jobs

    def contains(self, older, newer):
        data = self.call([f"repos/{self.repo}/compare/{older}...{newer}?per_page=1"])
        return isinstance(data, dict) and data.get("status") in ("ahead", "identical") and data.get("behind_by") == 0

    def cancel(self, run_id):
        self._call(["-X", "POST", f"repos/{self.repo}/actions/runs/{run_id}/cancel"])


def started(job):
    return job.get("status") == "in_progress" or (
        job.get("status") == "completed" and job.get("conclusion") != "skipped")


def name(job):
    return str(job.get("name") or "")


def why_kept(jobs, contained):
    """"" when the run is proven useless, else why it is kept."""
    one = [j for j in jobs if name(j).startswith("nightly-next-one")]
    if one and all(j.get("status") == "completed" and j.get("conclusion") == "success" for j in one):
        rest = [j for j in jobs if j.get("status") != "completed"]
        if rest and all(name(j).startswith("nightly-next-prebuild") and j.get("status") != "in_progress" for j in rest):
            return ""  # a stale prebuild of a build that is already out
        return "its nightly-next-one succeeded and other work is still open"
    past = [name(j) for j in jobs if started(j) and not name(j).startswith(PRE)]
    if past:
        return f"job {past[0]} already started"
    if not contained():
        return "this run's commit does not contain it"
    return ""


def eligible(run, me):
    if run.get("id") == me["id"]:
        return "this run"
    if run.get("head_branch") != "nightly-next" or not str(run.get("path", "")).endswith("nightly.yml"):
        return "not nightly.yml on nightly-next"
    if run.get("run_attempt", 1) != 1:
        return f"attempt {run.get('run_attempt')} was asked for by hand"
    if run.get("event") != "push" and not RETRY_TITLE.match(run.get("display_title") or ""):
        return f"a {run.get('event')} run that is not a loop retry ({run.get('display_title')!r})"
    if not (run.get("created_at") or "") < (me.get("created_at") or ""):
        return "created after this run"
    if run.get("status") not in OPEN:
        return f"status {run.get('status')}"
    return ""


def supersede(api, me, *, mode="on", log=print):
    cancelled = []
    for run in sorted(api.open_runs(), key=lambda r: r.get("created_at") or ""):
        rid, sha = run.get("id"), run.get("head_sha") or ""
        why = eligible(run, me)
        if why == "this run":
            continue
        try:
            if not why:
                why = why_kept(api.jobs(rid), lambda: api.contains(sha, me["head_sha"]))
            if not why:
                again = api.run(rid)
                if (again or {}).get("status") not in OPEN:
                    why = f"it finished while this run read it ({(again or {}).get('status')})"
                else:
                    why = why_kept(api.jobs(rid), lambda: True)
                    why = why and f"it moved on while this run read it: {why}"
        except Exception as error:  # noqa: BLE001 - no proof keeps the run
            why = f"no proof ({type(error).__name__})"
        if why:
            log(f"kept run {rid} at {sha[:12]}: {why}")
            continue
        proof = (f"run {rid} at {sha[:12]}: proven useless (no signer, build-tree or signing job started and run "
                 f"{me['id']} at {me['head_sha'][:12]} contains it, or its build is out and only a never-started "
                 f"prebuild is open)")
        if mode == "dry":
            log(f"dry: would cancel {proof}")
            continue
        try:
            api.cancel(rid)
        except Exception as error:  # noqa: BLE001
            log(f"kept run {rid}: the cancel failed ({type(error).__name__})")
            continue
        log(f"cancelled {proof}")
        cancelled.append(rid)
    return cancelled


def main() -> int:
    mode = os.environ.get("NIGHTLY_NEXT_SUPERSEDE_QUEUED", "on") or "on"
    if mode == "off":
        print("NIGHTLY_NEXT_SUPERSEDE_QUEUED=off: nothing cancelled")
        return 0
    repo, run_id = os.environ.get("GITHUB_REPOSITORY", ""), os.environ.get("GITHUB_RUN_ID", "")
    if not (re.fullmatch(r"[\w.-]+/[\w.-]+", repo) and run_id.isdigit()):
        print("::warning::supersede: no repository or run id; nothing cancelled")
        return 0
    api = Api(repo, read_token=os.environ.get("SUPERSEDE_READ_TOKEN") or None)
    try:
        me = api.run(int(run_id))
    except Exception as error:  # noqa: BLE001
        print(f"::warning::supersede: cannot read this run ({type(error).__name__}: {error}); nothing cancelled")
        return 0
    if not re.fullmatch(r"[0-9a-f]{40}", (me or {}).get("head_sha") or ""):
        print("::warning::supersede: this run has no head commit; nothing cancelled")
        return 0
    done = supersede(api, me, mode=mode)
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary and done:
        with open(summary, "a", encoding="utf-8") as out:
            out.write(f"### Superseded nightly-next runs\n- cancelled: {', '.join(map(str, done))}\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
