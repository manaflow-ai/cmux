#!/usr/bin/env python3
"""Rerun the failed jobs of a completed, failed cmux-tui artifacts run.

A transient registry or R2 failure must not strand a tree key, so a failed run
gets up to two more attempts. A run cannot rerun itself while it is in
progress (GitHub answers 403 "This workflow is already running"), so the
cmux-tui-artifacts-retry workflow calls this after the run completes.
"Re-run failed jobs" also reruns the jobs that depend on them, so the publish
jobs are evaluated again. Once the tree is published, a daemon test runner lost
on attempt 1 gets one job-specific retry to complete its dependent tested marker.

Only tree-publishing runs (feat-cmux-next's and nightly-next's pushes, with
the tree preflight job) are retried; main's own cmux-tui artifacts runs share the workflow name
and are left alone.

An immutable R2 conflict (annotation title immutable-r2-conflict, written by
scripts/ci/upload-r2-object.py) is never retried: a rebuild is not
byte-identical, so a retry cannot succeed. The run stays red and this script
names the job.

A failure that repeats is not retried either: when every job that failed on
this attempt also failed at the same step on the attempt before, the failure
is deterministic and a third attempt repeats it (CI 10x, 2026-11-21: retries
of a cmux-tui artifacts job that failed again cost 21 runner-hours a day over
11-13..21, 16 of them on attempts 3 and later). One retry of a new failure
still runs, so a transient registry or R2 error is still covered.

Not retried at all: a feat-cmux-next run a newer push superseded (latest wins,
failed or cancelled), and a run whose build leg failed on a Rust compile error
(a rerun builds the same source and fails on the same rustc error; the channel
heal and tree requests hold the same way). An unreadable newest run or log is
no evidence, and the run is retried as before.

One exception to "superseded" and "published": a feat-cmux-next push whose daemon gate gave no result (cancelled, refused
for low disk, ended before its test step) is repeated once, and red here when the repeat gives none either. A newer push
stands in for it only when that push's own gate has a result or is still running (gate_without_result).

usage: cmux_tui_artifacts_retry.py --repo OWNER/NAME --run-id ID [--dry-run]
Needs GH_TOKEN with actions: write and checks: read.

A refusal for the token's rate limit (403 or 429 with x-ratelimit-remaining 0,
or a Retry-After) is not sent again at once: every workflow in the repo shares
the GITHUB_TOKEN budget, and a call made before the reset is refused again
(11-29: run 46307670379 and the runs around it died on a 403 at the first GET
with 0 of 5000 left, the reset two minutes off). The call waits until the
reset the refusal names, when that fits before the job's deadline
(JOB_END_EPOCH, scripts/ci/job_deadline.py), and is sent once more; when it
does not fit, the step fails at once with a named "rate-limited until HH:MMZ"
error.
"""
from __future__ import annotations

import argparse
from dataclasses import dataclass
import json
import os
import re
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import job_deadline  # noqa: E402
from github_job_log import job_output  # noqa: E402

MAX_ATTEMPTS = 3
CONFLICT_TITLE = "immutable-r2-conflict"
TREE_PREFLIGHT_JOB = "cmux-tui tree preflight"
RETRIED_BRANCHES = ("feat-cmux-next", "nightly-next")
TREE_PUBLISH_JOBS = ("publish tree-addressed cmux-tui", "publish pull request tree-addressed cmux-tui")
# A Rust compile error, the same detector as feat-cmux-next's cmux_tui_tree_handoff.compile_error_failure (the channel
# heal and tree requests hold on it): a build leg's log names a coded rustc error that is not a runner's cache or
# toolchain fault, cargo could not compile, and the runner did not kill or starve rustc.
BUILD_LEG_MARK = " / build "
RUSTC_ERROR = re.compile(r"\berror\[E(\d{4})\]")
COULD_NOT_COMPILE = re.compile(r"\berror: could not compile `")
RUNNER_CODES = frozenset({"0460", "0461", "0462", "0463", "0464", "0514", "0519", "0523", "0786"})
RUNNER_FAULT = re.compile(r"signal: 9\b|SIGKILL|SIGSEGV|out of memory|No space left on device|\bKilled\b|"
                          r"memory allocation of \d+ bytes failed", re.IGNORECASE)


# A local action the job's own checkout left out: the runner refuses `uses: ./PATH` with this annotation before any
# step of the commit runs, and a re-run reads the same workflow file at the same commit, so it fails the same way
# (2026-12-13: nightly-next run 49101962571's tree preflight, "Can't find 'action.yml' ... under
# .github/actions/ci-infra-lay"; this workflow re-ran it and attempt 2 failed identically). The same class as
# cmux_tui_tree_handoff.same_failure's SAME_FAILURE_SKIP, read from the annotations this script already fetches.
MISSING_LOCAL_ACTION = re.compile(r"Can't find 'action\.yml', 'action\.yaml' or 'Dockerfile' under")
# These files are intentionally sparse-checkout metadata for the Mac live payload. A missing one is a checkout bug,
# not a runner failure: the same commit and workflow checkout are used by every automatic re-run.
MISSING_CHECKOUT_PATHS = (
    "cmux-tui/crates/cmux-rd-host",
    "cmux-tui/Cargo.toml",
    "web-update-keys.json",
    "cmux.xcodeproj/project.pbxproj",
)
MISSING_PATH_MARKERS = ("is missing", "no such file or directory", "cannot open")


def missing_local_action(jobs: list[dict], annotations: dict[int, list[dict]]) -> list[str]:
    """Names of the failed jobs whose annotations say a `uses: ./PATH` action is not in their checkout."""
    return [job.get("name") or "" for job in jobs
            if job.get("conclusion") == "failure"
            and any(MISSING_LOCAL_ACTION.search(str(note.get("message") or ""))
                    for note in annotations.get(job.get("id"), []))]


def missing_checkout_path_failure(jobs: list[dict], log_of) -> list[str]:
    """Names of failed jobs whose output says Mac-live source metadata is missing from the sparse checkout."""
    names = []
    for job in jobs:
        if job.get("conclusion") != "failure":
            continue
        text = log_of(job)
        if text is None:
            continue
        for line in job_output(text).splitlines():
            lowered = line.lower()
            if (any(marker in lowered for marker in MISSING_PATH_MARKERS)
                    and any(path.lower() in lowered for path in MISSING_CHECKOUT_PATHS)):
                names.append(job.get("name") or "")
                break
    return names


@dataclass(frozen=True)
class Decision:
    action: str  # "rerun-failed-jobs", "rerun-job", "refuse", "no-result" or "skip"
    reason: str
    job_id: int | None = None


def daemon_runner_lost(job: dict, annotations: list[dict]) -> bool:
    if job.get("name") != "cmux_next_ daemon tests" or job.get("conclusion") != "failure":
        return False
    # Run 46018008596: a shutdown cancelled the running step, but GitHub marked
    # the job failed. A cancelled cleanup after a failed test is a different case.
    states = {step.get("conclusion") for step in job.get("steps") or []}
    if states.intersection(("failure", "timed_out")):
        return False
    if "cancelled" in states:
        return True
    # A disconnected runner may leave only a check annotation and no step result.
    return any(re.match(r"The runner has received a shutdown signal\b|"
                        r"The (?:self-)?hosted runner.* lost communication with the server\b",
                        note.get("message") or "", re.IGNORECASE) for note in annotations)


DAEMON_JOB = "cmux_next_ daemon tests"
DAEMON_STEP = "cargo test cmux_next_"
NEWER_RUNS_READ = 12  # newer pushes whose jobs are read, oldest first; past them the gate is repeated


def gate_state(jobs: list[dict]) -> str:
    """The daemon gate of one run: "result", "running", "none" (it ended without one), "skipped" or "absent"."""
    gate = next((job for job in jobs if job.get("name") == DAEMON_JOB), None)
    if gate is None:
        return "absent"
    if gate.get("status", "completed") != "completed":
        return "running"
    if gate.get("conclusion") == "skipped":
        # The preflight's own answer (tree tested, red known, another run has it), unless the preflight never gave one.
        ok = any(job.get("name") == TREE_PREFLIGHT_JOB and job.get("conclusion") == "success" for job in jobs)
        return "skipped" if ok else "none"
    # A green job that skipped its test step found the tree already tested.
    tested = any(step.get("name") == DAEMON_STEP and step.get("conclusion") in ("success", "failure")
                 for step in gate.get("steps") or [])
    return "result" if tested or gate.get("conclusion") == "success" else "none"


def gate_without_result(run: dict, jobs: list[dict], newer) -> Decision | None:
    """What to do about a feat-cmux-next push whose daemon gate ended without a result; None when it has one.

    NEWER yields (run id, jobs) of the newer pushes. One that is still running stands in for this run: if it ends without
    a result too, this script decides about it then. One whose gate was skipped does not: it tested nothing.
    """
    if (run.get("status") != "completed" or run.get("event") != "push" or run.get("head_branch") != "feat-cmux-next"
            or gate_state(jobs) != "none" or not any(job.get("name") == TREE_PREFLIGHT_JOB for job in jobs)):
        return None
    for run_id, other in newer:
        state = gate_state(other)
        if state in ("result", "running"):
            return Decision("skip", f"its daemon gate gave no result; newer run {run_id} stands in for it (gate: {state})")
    if int(run.get("run_attempt") or 1) > 1:
        return Decision("no-result", "the daemon gate gave no result on two attempts, and no newer push has one: "
                                     "this commit is untested")
    gate = next(job for job in jobs if job.get("name") == DAEMON_JOB)
    reason = "the daemon gate gave no result, and no newer push has one"
    if gate.get("conclusion") == "skipped":
        return Decision("rerun-failed-jobs", reason)
    return Decision("rerun-job", reason, gate["id"])


def never_started(job: dict) -> bool:
    """A job no runner ever took: no runner name or id, no step."""
    return not job.get("runner_name") and not job.get("runner_id") and not job.get("steps")


def queue_orphaned(jobs: list[dict]) -> list[dict]:
    """The cancelled jobs of a cancelled run, when every one of them was cancelled before a runner took it.

    The CI queue janitor cancels a job queued with no runner for 2 h (scripts/ci/queue_janitor.py, find_orphans),
    and a feat-cmux-next push's attempt 1 queues its tree jobs on the owned GCP lane label. 2026-11-19: from
    02:34Z every feat-cmux-next push's tree preflight waited there (run 44445358522, a6082e85, cancelled at
    04:33Z with no runner) and no run was retried, so no commit after fa7b1aaa (2026-11-18 10:38Z) has a
    manifest or the mac-live.json `cmux app try` reads. A job someone cancelled while it ran had a runner:
    that run stays as it is.
    """
    cancelled = [job for job in jobs if job.get("conclusion") == "cancelled"]
    if not cancelled or not all(never_started(job) for job in cancelled):
        return []
    if any(job.get("conclusion") in ("failure", "timed_out") for job in jobs):
        return []
    return cancelled


def failure_fingerprint(jobs: list[dict]) -> frozenset[tuple[str, str]]:
    """{(job name, its first failed step)} of the jobs that failed or timed out."""
    out = set()
    for job in jobs:
        if job.get("conclusion") not in ("failure", "timed_out"):
            continue
        step = next((st.get("name") or "" for st in job.get("steps") or []
                     if st.get("conclusion") in ("failure", "timed_out")), "")
        out.add((job.get("name") or "", step))
    return frozenset(out)


def compile_error_failure(jobs: list[dict], log_of) -> bool:
    """True when a failed build leg failed on a Rust compile error. An unreadable log (None) is no evidence."""
    for job in jobs:
        if job.get("conclusion") != "failure" or BUILD_LEG_MARK not in (job.get("name") or ""):
            continue
        text = log_of(job)
        if text is None:
            continue
        output = job_output(text)
        if (set(RUSTC_ERROR.findall(output)) - RUNNER_CODES and COULD_NOT_COMPILE.search(output)
                and not RUNNER_FAULT.search(output)):
            return True
    return False


def superseded(run: dict, newest: dict | None) -> bool:
    """A newer feat-cmux-next push run at another commit exists: its publication covers this commit."""
    return bool(newest and newest.get("head_sha") and newest.get("head_sha") != run.get("head_sha")
                and int(newest.get("id") or 0) > int(run.get("id") or 0))


def decide(run: dict, jobs: list[dict], annotations: dict[int, list[dict]], newest: dict | None = None,
           previous: list[dict] | None = None, compile_red: bool = False,
           missing_checkout_red: list[str] | None = None) -> Decision:
    """Pure policy: what to do with one workflow run.

    NEWEST is the newest feat-cmux-next push run of the same workflow (None when it could not be read).
    PREVIOUS is the jobs of the run's attempt before this one (None on attempt 1 or when it could not be read).
    """
    branch = run.get("head_branch") or ""
    # A cancelled feat-cmux-next tree run whose cancelled jobs never got a runner lost its queue, not its
    # build: "Re-run failed jobs" reruns them on attempt 2, which takes the Blacksmith route (the workflow's
    # documented way out of a stuck owned queue). Every feat-cmux-next tip needs its tree and mac-live.json.
    if (run.get("status") == "completed" and run.get("conclusion") == "cancelled" and run.get("event") == "push"
            and branch == "feat-cmux-next" and any(job.get("name") == TREE_PREFLIGHT_JOB for job in jobs)):
        # Latest wins (Leo: "if i wait for the nightly then i might as well just update to the thing"):
        # a newer feat-cmux-next push's mac-live.json lists this commit in live_from, and the artifacts
        # workflow's supersede-feat-runs cancels exactly such older never-started runs. Rerunning them
        # would queue the backlog oldest first again, so only a run at the newest pushed commit is retried.
        # An unreadable newest run keeps the old rule (retry): a missed rerun strands the tip.
        if superseded(run, newest):
            return Decision("skip", f"superseded: run {newest.get('id')} at {str(newest['head_sha'])[:12]} "
                                    "is a newer feat-cmux-next push; its publication covers this commit")
        orphaned = queue_orphaned(jobs)
        if not orphaned:
            return Decision("skip", "run is completed/cancelled and a cancelled job had a runner: someone stopped it")
        attempt = int(run.get("run_attempt") or 1)
        if attempt >= MAX_ATTEMPTS:
            return Decision("skip", f"attempt {attempt} reached the cap of {MAX_ATTEMPTS}")
        return Decision("rerun-failed-jobs", "cancelled before a runner took it: "
                        + ", ".join(job["name"] for job in orphaned))
    if run.get("status") != "completed" or run.get("conclusion") != "failure":
        return Decision("skip", f"run is {run.get('status')}/{run.get('conclusion')}, not a completed failure")
    # The pushes nightly-next promotes from, and nightly-next itself: its run signs the Linux release file
    # the linux-nightly channel follows (2026-11-27 run 45981368445 at 7682aa45 failed on an aarch64 runner
    # shutdown, was never retried, and the channel stayed a NIGHTLY behind). A red lane branch or PR is
    # usually a real failure.
    if run.get("event") != "push" or not (branch in RETRIED_BRANCHES or branch.startswith("cmux-tui-pin-")):
        return Decision("skip", f"{run.get('event')} on {branch or '?'}: only "
                        + ", ".join(RETRIED_BRANCHES) + " and cmux-tui-pin-* pushes are retried")
    # Latest wins for a failed feat-cmux-next run too: a newer push builds and publishes its own tree, and rebuilding
    # the old one spends the same three targets for a commit nothing installs. 2026-11-28: the 40 costliest re-run
    # cmux-tui-artifacts runs cost 5,373 runner-min and 2 ended green.
    if branch == "feat-cmux-next" and superseded(run, newest):
        return Decision("skip", f"superseded: run {newest.get('id')} at {str(newest['head_sha'])[:12]} "
                                "is a newer feat-cmux-next push; its publication covers this commit")
    # main's cmux-tui artifacts workflow has the same name but publishes no tree;
    # only feat-cmux-next's tree-publishing runs (they have this job) are retried.
    if not any(job.get("name") == TREE_PREFLIGHT_JOB for job in jobs):
        return Decision("skip", f"no {TREE_PREFLIGHT_JOB!r} job: not a tree-publishing run")
    # The macOS fallback publishes the tree while its Linux-cross legs stay red.
    # That is recovered unless the separate Mac delivery failed: a source tree
    # alone does not provide the signed per-commit file `app try` consumes.
    published = [job["name"] for job in jobs if job.get("name") in TREE_PUBLISH_JOBS and job.get("conclusion") == "success"]
    mac_delivery_failed = any(job.get("name") == "publish the Mac live update"
                              and job.get("conclusion") in ("failure", "cancelled", "timed_out")
                              for job in jobs)
    attempt = int(run.get("run_attempt") or 1)
    lost_daemon = None
    if published and not mac_delivery_failed:
        if attempt == 1:
            lost_daemon = next((job for job in jobs if daemon_runner_lost(job, annotations.get(job["id"], []))), None)
        if lost_daemon is None:
            return Decision("skip", f"{published[0]} succeeded: the tree is published")
    if attempt >= MAX_ATTEMPTS:
        return Decision("skip", f"attempt {attempt} reached the cap of {MAX_ATTEMPTS}")
    # A job that its own timeout cancels ends `cancelled` in a run that ends `failure` (a cancelled run ends
    # `cancelled` and is retried above only when no runner ever took its cancelled jobs), and "Re-run failed jobs" reruns it. 2026-11-13: run 43346255778's macOS
    # leg timed out, no job had failed, and the run was left as it was with its tree unpublished.
    failed = [job for job in jobs if job.get("conclusion") in ("failure", "cancelled", "timed_out")]
    if not failed:
        return Decision("skip", "no job failed (the failure is not a job failure)")
    conflicts = [
        job["name"]
        for job in failed
        if any(note.get("title") == CONFLICT_TITLE for note in annotations.get(job["id"], []))
    ]
    if conflicts:
        return Decision(
            "refuse",
            "immutable R2 conflict in " + ", ".join(conflicts)
            + ": a rebuild is not byte-identical, so a retry cannot fix it",
        )
    missing = missing_local_action(jobs, annotations)
    if missing:
        return Decision("skip", "a local action is missing from the checkout of " + ", ".join(missing)
                        + ": a re-run reads the same workflow file at the same commit and fails the same way "
                          "(SAME_FAILURE_SKIP); the fix is a commit that checks the action out")
    if missing_checkout_red:
        return Decision("skip", "a source path is missing from the sparse checkout of "
                        + ", ".join(missing_checkout_red)
                        + ": a re-run uses the same checkout and fails the same way (SAME_FAILURE_SKIP); "
                          "the fix is a commit that checks the path out")
    if lost_daemon is not None:
        return Decision("rerun-job", "published tree needs its daemon-tested marker after runner loss", lost_daemon["id"])
    now = failure_fingerprint(jobs)
    if previous and now and now <= failure_fingerprint(previous):
        return Decision("skip", f"attempts {attempt - 1} and {attempt} failed the same way ("
                        + ", ".join(f"{name}: {step}" if step else name for name, step in sorted(now))
                        + "): deterministic, a retry repeats it")
    if compile_red:
        return Decision("skip", "a build leg failed on a Rust compile error: a rerun builds the same source and "
                                "fails the same way; the next push builds its own tree")
    return Decision("rerun-failed-jobs", "failed: " + ", ".join(job["name"] for job in failed))


RATE_LIMIT_WAITS = 2  # waits for a named reset per call; the budget refills at the reset, so one usually does
RESET_SLACK_S = 5.0  # sent this long after the named reset, so GitHub's clock has rolled the window


def rate_limit_wait(error: urllib.error.HTTPError, now: float) -> float | None:
    """Seconds until the rate limit that refused ERROR lifts, or None when ERROR is not a rate-limit refusal
    naming when it lifts (a permission 403 is raised, not waited on)."""
    if error.code not in (403, 429):
        return None
    headers = error.headers or {}
    retry_after = str(headers.get("retry-after") or "").strip()
    if retry_after.isdigit():
        return float(retry_after)
    if str(headers.get("x-ratelimit-remaining") or "").strip() != "0":
        return None
    reset = str(headers.get("x-ratelimit-reset") or "").strip()
    if not reset.isdigit():
        return None
    return max(0.0, float(reset) - now) + RESET_SLACK_S


def _api(method: str, url: str, token: str) -> object:
    request = urllib.request.Request(
        url,
        method=method,
        headers={
            "Authorization": f"Bearer {token}",
            "User-Agent": "cmux-ci-tui-artifacts-retry",
            "Accept": "application/vnd.github+json",
            "X-GitHub-Api-Version": "2022-11-28",
        },
    )
    for waits in range(RATE_LIMIT_WAITS + 1):
        try:
            with urllib.request.urlopen(request, timeout=30) as response:
                body = response.read()
            return json.loads(body) if body else None
        except urllib.error.HTTPError as error:
            now = time.time()
            want = rate_limit_wait(error, now)
            if want is None:
                raise
            what = f"{method} {url.removeprefix('https://api.github.com')}"
            if waits == RATE_LIMIT_WAITS:
                print(f"::error title=GitHub rate limit::{what}: still rate-limited after {waits} waits for the "
                      f"reset; rerun after {job_deadline.hhmm(now + want)}.", file=sys.stderr, flush=True)
                raise SystemExit(1)
            print(f"{what}: rate-limited (HTTP {error.code}); waiting {want:.0f}s for the reset at "
                  f"{job_deadline.hhmm(now + want)}, not sending it again before then.", flush=True)
            # Exits the step with a named ::error when the wait does not fit before JOB_END_EPOCH.
            job_deadline.sleep(want, what, reset_at=now + want)
    raise AssertionError("unreachable")


def _log_text(url: str, token: str) -> str | None:
    """A job log as text (urllib follows the redirect to the log blob), or None when it cannot be read."""
    request = urllib.request.Request(url, headers={"Authorization": f"Bearer {token}",
                                                   "User-Agent": "cmux-ci-tui-artifacts-retry",
                                                   "X-GitHub-Api-Version": "2022-11-28"})
    try:
        with urllib.request.urlopen(request, timeout=60) as response:
            return response.read().decode("utf-8", "replace")
    except (OSError, ValueError) as error:
        print(f"::warning::could not read {url} ({error}); not counted as a compile error")
        return None


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--repo", required=True)
    parser.add_argument("--run-id", required=True, type=int)
    parser.add_argument("--dry-run", action="store_true", help="decide and print, never rerun")
    args = parser.parse_args(argv)
    token = os.environ.get("GH_TOKEN", "")
    if not token:
        print("GH_TOKEN is required", file=sys.stderr)
        return 2
    base = f"https://api.github.com/repos/{args.repo}"
    run = _api("GET", f"{base}/actions/runs/{args.run_id}", token)
    jobs = _api("GET", f"{base}/actions/runs/{args.run_id}/jobs?filter=latest&per_page=100", token)["jobs"]
    annotations = {
        job["id"]: _api("GET", f"{base}/check-runs/{job['id']}/annotations?per_page=100", token)
        for job in jobs
        if job.get("conclusion") == "failure"
    }
    newest = None
    if run.get("conclusion") in ("cancelled", "failure") and run.get("head_branch") == "feat-cmux-next":
        try:
            listed = _api("GET", f"{base}/actions/workflows/{run['workflow_id']}/runs?branch=feat-cmux-next"
                                 "&event=push&per_page=1", token)
            newest = ((listed or {}).get("workflow_runs") or [None])[0]
        except (OSError, ValueError, KeyError) as error:
            print(f"::warning::could not read the newest feat-cmux-next push run ({error}); deciding without it")
    previous = None
    attempt = int(run.get("run_attempt") or 1)
    if run.get("conclusion") == "failure" and attempt > 1:
        try:
            listed = _api("GET", f"{base}/actions/runs/{args.run_id}/attempts/{attempt - 1}/jobs?per_page=100", token)
            previous = (listed or {}).get("jobs")
        except (OSError, ValueError, KeyError) as error:
            print(f"::warning::could not read attempt {attempt - 1}'s jobs ({error}); deciding without them")
    decision = decide(run, jobs, annotations, newest, previous)
    if decision.action == "rerun-failed-jobs" and run.get("conclusion") == "failure":
        # Logs are read only when a rerun is about to happen: one GET per failed job, cached for each detector.
        logs: dict[int, str | None] = {}

        def log_of(job: dict) -> str | None:
            job_id = int(job["id"])
            if job_id not in logs:
                logs[job_id] = _log_text(f"{base}/actions/jobs/{job_id}/logs", token)
            return logs[job_id]

        missing_checkout_red = missing_checkout_path_failure(jobs, log_of)
        if missing_checkout_red:
            decision = decide(run, jobs, annotations, newest, previous,
                              missing_checkout_red=missing_checkout_red)
        elif compile_error_failure(jobs, log_of):
            decision = decide(run, jobs, annotations, newest, previous, compile_red=True)
    if decision.action == "skip":
        def newer_gates():
            listed = _api("GET", f"{base}/actions/workflows/{run['workflow_id']}/runs?branch=feat-cmux-next"
                                 "&event=push&per_page=50", token)
            ids = sorted(int(r["id"]) for r in (listed or {}).get("workflow_runs") or [] if int(r["id"]) > int(run["id"]))
            for run_id in ids[:NEWER_RUNS_READ]:
                yield run_id, _api("GET", f"{base}/actions/runs/{run_id}/jobs?filter=latest&per_page=100", token)["jobs"]

        decision = gate_without_result(run, jobs, newer_gates()) or decision
    print(f"run {args.run_id} attempt {run.get('run_attempt')}: {decision.action} ({decision.reason})")
    if decision.action == "refuse":
        print(f"::error title=cmux-tui publish not retried::run {args.run_id}: {decision.reason}")
        return 1
    if decision.action == "no-result":
        print(f"::error title=daemon gate without a result::run {args.run_id} at {str(run.get('head_sha'))[:12]}: {decision.reason}")
        return 1
    if decision.action == "rerun-failed-jobs" and not args.dry_run:
        _api("POST", f"{base}/actions/runs/{args.run_id}/rerun-failed-jobs", token)
        print(f"Reran the failed jobs of run {args.run_id}.")
    elif decision.action == "rerun-job" and not args.dry_run:
        _api("POST", f"{base}/actions/jobs/{decision.job_id}/rerun", token)
        print(f"Reran job {decision.job_id} and its dependents.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
