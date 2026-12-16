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
    nightly-next-prebuild jobs that never started; or
  - waiting for the build tree: C's only job past PRE is nightly-next-build, which has not yet started its
    BUILD_TREE_STEP (where nightly_build_state.py takes the one-job lease), so C holds no build tree yet, and R
    contains C. An in-progress BUILD_TREE_STEP keeps the run: it may hold the lease already; or
  - stale signer wait: C's nightly-next-build succeeded but its nightly-next-one has not started, and another open
    run newer than C has a successful nightly-next-build, a nightly-next-one that has not failed, and contains C.
    Signing C would spend a signer Mac on a build a newer one already replaces. The replacement's jobs are read
    again for the final decision, so a replacement that failed in between keeps C.
A started nightly-next-one, prebuild, hedge, signing or publishing job always keeps the run, and so does a build job
that holds the build tree. Jobs are read twice (before the decision and again just before the cancel); any read
failure keeps the run. Every cancel and every kept candidate is logged with its reason.

A job is matched by its caller's name: a job a reusable workflow runs is listed as "caller / callee". Dec 13
2026 the first job of every run became nightly-handoff-gate, a reusable workflow listed as "nightly-handoff-gate /
nightly-handoff-gate", and pick-nightly-build-runner, "nightly-next checks before the signer" and fixit-handoff
were never in PRE. From then on every pass kept every run ("job nightly-handoff-gate / nightly-handoff-gate already
started") and cancelled none, so stale runs held the builder lease up to 10 min and queued a signer 10 to 49 min
behind builds newer runs had already made (runs 49151035906, 49145974147, 49197255703, 49201368648).
Detector: test_nightly_next_supersede_queued.RealDec14Jobs.
Dec 16 2026 the same happened again with pack-nightly-dmg-kit, a job that packs the DMG kit on a control Mac and holds
no signer and no build tree: four runs in a row (49699117993, 49700951202, 49702289267, 49703518477) were kept on
"job pack-nightly-dmg-kit already started" and each waited 18 to 27 min for the one builder. Detector:
test_nightly_next_supersede_queued.RealDec14Jobs.test_a_packed_dmg_kit_holds_nothing.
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
    "check-nightly-app-store-shelf", "report-nightly-shelf-red", "nightly-handoff-gate", "pick-nightly-build-runner",
    "nightly-next checks before the signer", "nightly-next-one-presign", "fixit-handoff", "pack-nightly-dmg-kit",
)
BUILD = "nightly-next-build"
# The step of BUILD that takes the one-job lease (nightly_build_state.py take_lease); before its end the job holds no tree.
BUILD_TREE_STEP = "Start Release DerivedData empty"
NOT_STARTED = ("pending", "queued", "waiting", "requested")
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
            # GitHub's own message line ("... (HTTP 403)"), through scripts/ci/github_refusal.py as every run reader
            # names it (tests/test_ci_no_github_token_own_run_reads.py RefusalNamed): the first 200 characters of
            # stderr could end before it.
            from github_refusal import gh_reason  # noqa: PLC0415 - only a failure needs it
            said = gh_reason(str(error.stderr or error.stdout or ""))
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


def caller(job):
    """The job's name in nightly.yml: a reusable workflow's job is listed as "caller / callee"."""
    return name(job).split(" / ", 1)[0]


def is_pre(job):
    return caller(job).startswith(PRE)


def waiting_for_tree(job):
    """True when a started nightly-next-build has not yet started BUILD_TREE_STEP, so it holds no build tree. Once that
    step is in progress it may already hold the lease before GitHub shows the step's status change, and there is no
    lease receipt to read, so an in-progress BUILD_TREE_STEP keeps the run. A step list without that step proves
    nothing."""
    if caller(job) != BUILD or job.get("status") != "in_progress":
        return False
    steps = [s for s in job.get("steps") or [] if isinstance(s, dict)]
    at = next((i for i, s in enumerate(steps) if s.get("name") == BUILD_TREE_STEP), None)
    if at is None:
        return False
    return all(s.get("status") in NOT_STARTED for s in steps[at:])


def built(jobs):
    """True when this run's nightly-next-build succeeded and no nightly-next-one of it failed or was cancelled."""
    build = [j for j in jobs if caller(j) == BUILD]
    if not build or not all(j.get("status") == "completed" and j.get("conclusion") == "success" for j in build):
        return False
    return not any(caller(j).startswith("nightly-next-one") and j.get("status") == "completed"
                   and j.get("conclusion") not in ("success", "skipped") for j in jobs)


def signer_wait(jobs):
    """True when the run's build is out and its nightly-next-one waits, unstarted, and nothing else holds anything."""
    one = [j for j in jobs if caller(j) == "nightly-next-one"]
    if not one or any(started(j) for j in one) or not built(jobs):
        return False
    return all(is_pre(j) or caller(j) == BUILD for j in jobs if started(j))


def why_kept(jobs, contained, newer_built=lambda: False):
    """"" when the run is proven useless, else why it is kept. newer_built: a newer open run's build is out and
    contains this run."""
    one = [j for j in jobs if name(j).startswith("nightly-next-one")]
    if one and all(j.get("status") == "completed" and j.get("conclusion") == "success" for j in one):
        rest = [j for j in jobs if j.get("status") != "completed"]
        if rest and all(name(j).startswith("nightly-next-prebuild") and j.get("status") != "in_progress" for j in rest):
            return ""  # a stale prebuild of a build that is already out
        return "its nightly-next-one succeeded and other work is still open"
    if signer_wait(jobs):
        return "" if newer_built() else "its build is out and no newer build that contains it is"
    past = [name(j) for j in jobs if started(j) and not is_pre(j) and not waiting_for_tree(j)]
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


def newer_built_run(api, run, open_runs, read_jobs):
    """True when an open nightly-next push or loop-retry run newer than run has its build out (built()) and its
    commit contains run's. Runs are read newest first; a read that fails proves nothing for that run."""
    for other in sorted(open_runs, key=lambda r: r.get("created_at") or "", reverse=True):
        if not (other.get("created_at") or "") > (run.get("created_at") or ""):
            continue
        if other.get("head_branch") != "nightly-next" or (
                other.get("event") != "push" and not RETRY_TITLE.match(other.get("display_title") or "")):
            continue
        try:
            if built(read_jobs(other["id"])) and api.contains(run.get("head_sha") or "", other.get("head_sha") or ""):
                return True
        except Exception:  # noqa: BLE001, S112 - no proof from this run
            continue
    return False


def supersede(api, me, *, mode="on", log=print):
    cancelled = []
    open_runs = api.open_runs()
    seen = {}

    def read_jobs(rid):  # one read per run in the newer-build search
        if rid not in seen:
            seen[rid] = api.jobs(rid)
        return seen[rid]

    for run in sorted(open_runs, key=lambda r: r.get("created_at") or ""):
        rid, sha = run.get("id"), run.get("head_sha") or ""
        why = eligible(run, me)
        if why == "this run":
            continue
        newer = {}

        def newer_built(run=run, newer=newer):
            if "v" not in newer:
                newer["v"] = newer_built_run(api, run, [r for r in open_runs if r.get("id") not in cancelled],
                                             read_jobs)
            return newer["v"]

        def newer_built_now(run=run):
            # The final decision reads the replacement's jobs again: one that failed or was cancelled since the
            # first read proves nothing, and the only viable build is never cancelled on stale evidence.
            return newer_built_run(api, run, [r for r in open_runs if r.get("id") not in cancelled], api.jobs)

        try:
            if not why:
                why = why_kept(api.jobs(rid), lambda: api.contains(sha, me["head_sha"]), newer_built)
            if not why:
                again = api.run(rid)
                if (again or {}).get("status") not in OPEN:
                    why = f"it finished while this run read it ({(again or {}).get('status')})"
                else:
                    why = why_kept(api.jobs(rid), lambda: True, newer_built_now)
                    why = why and f"it moved on while this run read it: {why}"
        except Exception as error:  # noqa: BLE001 - no proof keeps the run
            why = f"no proof ({type(error).__name__})"
        if why:
            log(f"kept run {rid} at {sha[:12]}: {why}")
            continue
        proof = (f"run {rid} at {sha[:12]}: proven useless (no signer, build-tree or signing job started and run "
                 f"{me['id']} at {me['head_sha'][:12]} contains it, or its build is out and only a never-started "
                 f"prebuild is open, or its signer job waits behind a newer build that contains it)")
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
