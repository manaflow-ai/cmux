#!/usr/bin/env python3
"""Hand an unpublished cmux-tui tree key to one run that deferred to this one.

A cmux-tui artifacts run that took a tree key and ended without publishing it
(notify-unpublished-tree) re-runs one run that deferred the key to it: that
run left a cmux-tui-tree-deferred-<key> artifact. The re-run wins the claim and
builds the key.

Two limits keep the hand-off from spending the installation's API and
attestation quota in a loop (2026-10-27: tree runs reached attempts 15 to 17,
each re-running the next after its own hand-off, while the attestation quota
blocked every publish):
- a deferred run is re-run at most twice (attempt 3 is its last), because a
  re-run that defers again leaves a fresh marker; and
- an owner whose every failed job failed only on GitHub's quota (an
  attestation step, or a log that names a rate limit) hands nothing off: a
  re-run spends the same quota and fails the same way. The tree is published
  by the next push of the key, or by cmux-tui-tree-request.yml once the quota
  resets. One failed job that is not quota-only makes the run a real failure,
  and the hand-off goes ahead; and
- an owner whose build leg failed on a Rust compile error hands nothing off
  (compile_error_failure): the deferred run builds the same tree key, the same
  source, and fails on the same rustc error. 2026-11-23 and 11-24, while
  feat-cmux-next did not compile, re-runs rebuilt all three targets and the
  daemon tests for about 75 runner-min each and failed on the same E0599 and
  E0062. The run stays red and names the error; the next push of a new key
  builds it.

The hand-off is never silent (2026-11-13: an owner's hand-off read "API rate
limit exceeded for installation" on its first call, ended as a warning in a
green job, and no run built the tree; the nightly that waited for it gave up):
- when a call is refused for the rate limit and GH_TOKEN_SPARE holds another
  token, the hand-off moves to that token for the rest of its calls; and
- a hand-off that could not run exits 1 with an error annotation, and its
  step fails the job. A hand-off that re-ran a run and then could not delete
  its marker did run: that is a warning, and the step passes.

With --published the key is published (publish-tree, or a run that adopted
it): every run that deferred to it is re-run, not one. Such a run built
nothing and so wrote no cmux-tui/<sha>/manifest.json; its re-run finds the
tree published and writes that manifest from it with no build
(adopt-commit-manifest, scripts/ci/adopt_cmux_tui_commit.py). Only a run of
<sha> can attest its manifest, so the publisher re-runs it instead of writing
it. A re-run that finds the tree published never defers again, so the markers
(each used once) bound the re-runs; PUBLISHED_MAX_ATTEMPT is a backstop.
A run still in progress is left with its marker: its own adopt step, after its
marker, reads the tree this run already published.

Such a manifest re-run re-runs one job, not the run (rerun_manifest): the
deferred run's "write the commit manifest from the published tree" job and the
five jobs that need it. GitHub keeps every other job's attempt-1 outputs (the
tree key, deferred), and the adopt job reads the tree again. A whole-run re-run
also re-ran its preflight, channel pointers, nightly-next and Team-signed
requests and the manifest sweep: 827 manifest re-runs on 2026-11-20 spent
5,286 runner-min, 1,203 of them in the jobs a one-job re-run keeps. A run whose adopt job never ran
(skipped, cancelled) or whose job list cannot be read is re-run whole, as before.

The published path spends one artifact-list call, one page of this workflow's run list, and three calls per candidate
(its job list, rerun, marker deletion): 2+3N when candidates are on that page. A candidate missing from the page gets one
bounded run-by-id read, so the fallback is still fixed per candidate and never walks the repository's run history.

usage: cmux_tui_tree_handoff.py --repo OWNER/NAME --run-id ID --key KEY --fault-result RESULT [--published]
Needs GH_TOKEN with actions: write (job logs are read with actions access).
GH_TOKEN_SPARE, optional: a second token with actions: write and its own rate limit.
A call refused by the API limit that resets within HANDOFF_WAIT_MAX_S, and before the job's deadline
(JOB_END_EPOCH, scripts/ci/job_deadline.py), is waited out once (QUOTA_WAIT_RETRY).
"""
from __future__ import annotations

import argparse
import concurrent.futures
from datetime import datetime, timedelta, timezone
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import threading
import time
from typing import Any, Callable, Iterable, Mapping, Sequence

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import gh_pages  # noqa: E402
try:  # JOB_END_EPOCH: no rate-limit wait sleeps past the job's deadline
    import job_deadline  # noqa: E402
except ImportError:  # a sparse checkout without the sibling (cmux-next-base-tier-kick.yml lists this file): inline
    class job_deadline:  # noqa: N801
        @staticmethod
        def room() -> float | None:
            ends = []
            for name in ("JOB_END_EPOCH", "GH_HTTP_DEADLINE_AT"):
                try:
                    ends.append(float(os.environ.get(name) or 0))
                except ValueError:
                    pass
            ends = [end for end in ends if end > 0]
            return min(ends) - 90 - time.time() if ends else None

# A deferred run's last attempt the hand-off may start: two re-runs at most.
MAX_ATTEMPT = 3
# The same for --published: a deferred run may already be at MAX_ATTEMPT (f8a39fdd's run 43425734678
# deferred at attempt 3 on 2026-11-13), and its manifest re-run builds nothing.
PUBLISHED_MAX_ATTEMPT = MAX_ATTEMPT + 2
# publish to R2's actions/attest-build-provenance steps: "Attest raw binary subjects",
# its "(try 2)" / "(try 3)" / "(last try)" retries, and "Retry the attestation of ...".
ATTEST_STEP = re.compile(r"^(?:Attest raw binary subjects(?: \((?:try \d+|last try)\))?|Retry the attestation\b.*)$")
RATE_LIMIT_TEXT = re.compile(
    r"rate limit exceeded|secondary rate limit|too many requests|\bHTTP 429\b|status(?: code)?:? 429", re.IGNORECASE)
RATE_LIMIT_RESET = re.compile(r"(?:x[- ]?ratelimit[- ]?reset|reset(?:s)?(?: at)?)\s*[:=]?\s*(\d{10})", re.IGNORECASE)
# gh's answer for an artifact that no longer exists.
MARKER_GONE = re.compile(r"\bNot Found\b|\bHTTP 404\b")
# GitHub refuses (HTTP 403, gh: "cannot be rerun; its workflow file may be broken") a run it will not re-run: one
# whose cancel is still ending its jobs (2026-12-13: run 49121067623 at 5f24e6452227, a dispatch cancelled while the
# owner published, made run 49120685843 red), or one that started no jobs. No retry here changes that answer. The
# marker stays, and cmux_tui_manifest_sweep.py re-runs the run on a later push once it has ended, if its manifest
# still answers 404; else its commit resolves through the readers' fallback to the newest published tree.
RERUN_REFUSED = re.compile(r"cannot be rerun", re.IGNORECASE)
# The job a manifest re-run re-runs (adopt-commit-manifest's name), and the conclusions that say it ran in
# that attempt: a skipped or cancelled job never read the tree, so its run is re-run whole.
ADOPT_JOB_NAME = "write the commit manifest from the published tree"
ADOPT_JOB_RAN = frozenset({"success", "failure"})
# Jobs that only follow a failure: they never make an owner's failure their own.
REPORTING_JOBS = frozenset({"report an unpublished cmux-tui tree to cmux-next"})
FAULT_RESULTS = frozenset({"success", "failure", "cancelled", "skipped"})
# QUOTA_WAIT_RETRY (cmux#51086): a hand-off refused by the installation's API limit waits in its job for the reset,
# when the reset is this close, and tries once more. On 2026-11-22 run 45060021944's hand-off was refused with
# "no attempt before 21:27Z", printed an error, and nothing ever retried it. A reset further away keeps today's
# error (the cmux-next side is retried by the tree notify's pending record).
HANDOFF_WAIT_MAX_S = 20 * 60
# Tests that run the script itself set this to 0, so a refusal never sleeps there.
if os.environ.get("CMUX_TUI_HANDOFF_WAIT_MAX_S", "").isdigit():
    HANDOFF_WAIT_MAX_S = int(os.environ["CMUX_TUI_HANDOFF_WAIT_MAX_S"])
# Seconds past the named minute before the retry: the reset lands on that minute.
HANDOFF_WAIT_SLACK_S = 5
# A build leg's job name ("build-linux / build x86_64-unknown-linux-musl", "build / build aarch64-apple-darwin").
BUILD_LEG_MARK = " / build "
# rustc's coded error and cargo's verdict on it: the source does not compile, and a re-run of the same tree fails the
# same way.
RUSTC_ERROR = re.compile(r"\berror\[E(\d{4})\]")
COULD_NOT_COMPILE = re.compile(r"\berror: could not compile `")
# Codes a broken cache or toolchain on the runner can raise (a crate or its metadata missing or unreadable): a re-run
# on a clean runner can pass, so these are no evidence the source is broken.
RUNNER_CODES = frozenset({"0460", "0461", "0462", "0463", "0464", "0514", "0519", "0523", "0786"})
# rustc killed or starved by the runner: also ends in "could not compile", and a re-run can pass.
# A lost runner (job 140873130298, 2026-11-28: "The runner has received a shutdown signal", then "The operation was
# canceled") is not the source's fault either, even when rustc printed an error before the runner went away.
RUNNER_FAULT = re.compile(r"signal: 9\b|SIGKILL|SIGSEGV|out of memory|No space left on device|\bKilled\b|"
                          r"memory allocation of \d+ bytes failed|The runner has received a shutdown signal|"
                          r"The operation was canceled|lost communication with the server", re.IGNORECASE)
GLAEDA_BUDGET = Path(os.environ.get("GLAEDA_GH_DIR") or Path.home() / ".cache" / "glaeda" / "gh") / "budget.json"


class QuotaRefused(RuntimeError):
    """The repo installation's API limit refused a hand-off call."""

    def __init__(self, retry_before: str, run_id: int | None = None):
        self.retry_before = retry_before
        self.run_id = run_id
        super().__init__(retry_before)


def _ceil_minute(value: datetime) -> datetime:
    """Round a UTC time up to the next minute boundary."""
    value = value.astimezone(timezone.utc)
    if value.second or value.microsecond:
        value += timedelta(minutes=1)
    return value.replace(second=0, microsecond=0)


def _reset_time(text: str) -> datetime | None:
    """Read a Unix reset timestamp from a GitHub response or rate_limit answer."""
    match = RATE_LIMIT_RESET.search(text)
    raw = match.group(1) if match else (text.strip() if text.strip().isdigit() else None)
    if raw is None:
        return None
    try:
        return datetime.fromtimestamp(int(raw), timezone.utc)
    except (OverflowError, OSError, ValueError):
        return None


def quota_retry_before(text: str, now: datetime | None = None) -> str:
    """Return a safe UTC HH:MMZ boundary from a response or a one-hour fallback."""
    reset = _reset_time(text)
    if reset is not None:
        return _ceil_minute(reset).strftime("%H:%MZ")
    current = now or datetime.now(timezone.utc)
    boundary = _ceil_minute(current + timedelta(hours=1))
    return boundary.strftime("%H:%MZ")


def _budget_reset(now: datetime) -> datetime | None:
    """Return the earliest future reset of a spent REST counter recorded by glaeda-gh."""
    try:
        document = json.loads(GLAEDA_BUDGET.read_text())
    except (OSError, ValueError):
        return None
    if not isinstance(document, dict):
        return None
    counters = document.get("restCounters") if isinstance(document.get("restCounters"), list) else []
    resets = []
    for counter in [*counters, document.get("rest")]:
        try:
            remaining = float(counter["remaining"])
            limit = float(counter["limit"])
            reset = float(counter["reset"])
        except (TypeError, KeyError, ValueError):
            continue
        if limit > 0 and remaining / limit < 0.01 and reset > now.timestamp():
            resets.append(datetime.fromtimestamp(reset, timezone.utc))
    return min(resets) if resets else None


def _rate_limit_retry_before(refused: str) -> str:
    """Use the refused call's reset, then glaeda's poorest REST counter, then a bounded fallback."""
    # Separate `gh api rate_limit` answers can describe a different REST window from the call that failed.
    reset = _reset_time(refused)
    if reset is not None:
        return _ceil_minute(reset).strftime("%H:%MZ")
    if (reset := _budget_reset(datetime.now(timezone.utc))) is not None:
        return _ceil_minute(reset).strftime("%H:%MZ")
    # Without the refusal header or a current budget reading, do not guess :00: give the installation a full hour
    # from this refusal instead.
    return quota_retry_before("", datetime.now(timezone.utc))


def failed_jobs(jobs: Sequence[Mapping[str, Any]]) -> list[Mapping[str, Any]]:
    return [job for job in jobs if job.get("conclusion") == "failure" and job.get("name") not in REPORTING_JOBS]


def job_quota_only(job: Mapping[str, Any], log_text: str | None) -> bool:
    """A failed job failed only on GitHub's quota: each failed step is an attestation step, or its log names a
    rate limit. An unreadable log (None) is no evidence of a quota failure."""
    steps = [step.get("name") or "" for step in job.get("steps") or [] if step.get("conclusion") == "failure"]
    if steps and all(ATTEST_STEP.match(name) for name in steps):
        return True
    return log_text is not None and bool(RATE_LIMIT_TEXT.search(log_text))


def quota_only_failure(jobs: Sequence[Mapping[str, Any]], log_of: Callable[[Mapping[str, Any]], str | None]) -> bool:
    """True when the run has failed jobs and every one of them failed only on GitHub's quota."""
    failed = failed_jobs(jobs)
    return bool(failed) and all(job_quota_only(job, log_of(job)) for job in failed)


def job_compile_error(job: Mapping[str, Any], log_text: str | None) -> bool:
    """A failed build leg failed on a Rust compile error: rustc named a coded error that is not a runner's cache or
    toolchain fault, cargo said it could not compile, and the runner did not kill or starve rustc. An unreadable log
    (None) is no evidence."""
    if log_text is None or BUILD_LEG_MARK not in (job.get("name") or ""):
        return False
    codes = set(RUSTC_ERROR.findall(log_text))
    return (bool(codes - RUNNER_CODES) and bool(COULD_NOT_COMPILE.search(log_text))
            and not RUNNER_FAULT.search(log_text))


def compile_error_failure(jobs: Sequence[Mapping[str, Any]], log_of: Callable[[Mapping[str, Any]], str | None]) -> bool:
    """True when a failed build leg failed on a Rust compile error. One is enough: the tree is published only with
    every target, and that leg fails again on any re-run of the same source."""
    return any(job_compile_error(job, log_of(job)) for job in failed_jobs(jobs) if BUILD_LEG_MARK in (job.get("name") or ""))


def order_candidates(artifacts: Iterable[Mapping[str, Any]], self_run: int) -> list[tuple[int, int, str, Mapping[str, Any]]]:
    """(artifact id, run id, branch, embedded run record) of unexpired deferred markers left by other runs, feat-cmux-next
    pushes first, newest run first within each branch class."""
    rows = []
    for artifact in artifacts:
        run = artifact.get("workflow_run") or {}
        if artifact.get("expired") or not run.get("id") or int(run["id"]) == self_run:
            continue
        rows.append((int(artifact["id"]), int(run["id"]), str(run.get("head_branch") or ""), run))
    return sorted(rows, key=lambda row: (row[2] != "feat-cmux-next", -row[1]))


def may_rerun(run: Mapping[str, Any], cap: int = MAX_ATTEMPT) -> tuple[bool, str]:
    """Whether a deferred run may be re-run now: completed (GitHub refuses a live one) and under the cap."""
    attempt = int(run.get("run_attempt") or 1)
    if run.get("status") != "completed":
        return False, f"run is {run.get('status')}"
    if attempt >= cap:
        return False, f"attempt {attempt} reached the cap of {cap}"
    return True, f"attempt {attempt}"


# SAME_FAILURE_SKIP: a re-run of a failed run repeats the same commit through the same steps. It can only change when
# the failure was the platform's: a 5xx, a rate limit or a runner that went away. Leo, 2026-12-11: "what's the point of
# retrying the exact same thing if it'd make no differene?" Run 48692109182 (rc/v2.0.0 at e1a1da148af2) was re-run
# again after its tree preflight refused an arm64-only commit manifest that no re-run can change.
FAILED_CONCLUSIONS = frozenset({"failure", "timed_out", "startup_failure"})
FLAKY_TEXT = re.compile(
    r"rate limit exceeded|secondary rate limit|too many requests|\bHTTP 5\d\d\b|\b50[234] (?:Bad Gateway|Service "
    r"Unavailable|Gateway Time-?out)|GitHub server error|server error \(5\d\d\)|lost communication with the server|"
    r"runner has received a shutdown signal|The hosted runner .* lost|runner .* did not connect", re.IGNORECASE)


RATE_LIMIT_TEXT = re.compile(r"rate limit exceeded|secondary rate limit|too many requests", re.IGNORECASE)
OTHER_FLAKY_TEXT = re.compile(
    r"\bHTTP 5\d\d\b|\b50[234] (?:Bad Gateway|Service Unavailable|Gateway Time-?out)|GitHub server error|"
    r"server error \(5\d\d\)|lost communication with the server|runner has received a shutdown signal|"
    r"The hosted runner .* lost|runner .* did not connect", re.IGNORECASE)
RATE_LIMIT_RESET_S = 3600


def _epoch(stamp: Any) -> float | None:
    try:
        return datetime.fromisoformat(str(stamp).replace("Z", "+00:00")).timestamp()
    except ValueError:
        return None


ERROR_LINE = re.compile(r"##\[error\](.*)")
VOLATILE = re.compile(r"\b[0-9a-f]{7,40}\b|\b\d+(?:\.\d+)?\b|\d{4}-\d\d-\d\dT[\d:.]+Z?")


def failure_signature(job: Mapping[str, Any], log_of: Callable[[Mapping[str, Any]], str | None]) -> str:
    """A failed job's name and its error lines with ids, numbers and times blanked: equal signatures in two attempts
    are the same failure."""
    text = log_of(job) or ""
    lines = sorted({VOLATILE.sub("#", m.group(1).strip()) for m in ERROR_LINE.finditer(text)})
    return f"{job.get('name')}|" + "|".join(lines[:20])


def repeated_failure(run: Mapping[str, Any], failed: list[Mapping[str, Any]],
                     prior_jobs: Callable[[int, int], list[Mapping[str, Any]]] | None,
                     log_of: Callable[[Mapping[str, Any]], str | None]) -> str | None:
    """SAME_SIGNATURE_TWICE: when attempt N failed with the same signatures (job names and error lines) as attempt
    N-1, nothing automatic re-runs it again, whatever the class: rate limit, 5xx, write-once conflict or a
    re-runner's own failure (runs 48752020963, 48756431360, 48757528473, 2026-12-11)."""
    attempt = int(run.get("run_attempt") or 1)
    if attempt < 2 or prior_jobs is None or not failed:
        return None
    try:
        before = [job for job in prior_jobs(int(run["id"]), attempt - 1) if job.get("conclusion") in ("failure", "timed_out")]
    except (RuntimeError, OSError, ValueError):
        return None
    if not before:
        return None
    now_sigs = {failure_signature(job, log_of) for job in failed}
    then_sigs = {failure_signature(job, log_of) for job in before}
    if now_sigs != then_sigs:
        return None
    names = ", ".join(sorted({str(job.get("name")) for job in failed}))
    return (f"attempts {attempt - 1} and {attempt} failed in {names} with the same errors: no automatic re-run "
            "(SAME_SIGNATURE_TWICE)")


def same_failure(run: Mapping[str, Any], jobs_of: Callable[[int], list[Mapping[str, Any]]],
                 log_of: Callable[[Mapping[str, Any]], str | None],
                 now: Callable[[], float] = time.time,
                 prior_jobs: Callable[[int, int], list[Mapping[str, Any]]] | None = None) -> str | None:
    """Why a re-run of RUN would fail the same way (None: re-run it). A run that did not fail, or whose failed jobs'
    logs name a 5xx, a rate limit or a lost runner, may be re-run. Any other failure is the commit's own (a preflight
    refusal, a compile error, a test): the same commit fails the same way. A failed job whose log cannot be read
    counts as the commit's own: nothing says a re-run would differ."""
    if run.get("conclusion") not in FAILED_CONCLUSIONS:
        return None
    if run.get("conclusion") == "startup_failure":
        return None  # nothing ran: a runner or a workflow-file read, not the commit's steps
    failed = [job for job in jobs_of(int(run["id"])) if job.get("conclusion") in ("failure", "timed_out")]
    repeat = repeated_failure(run, failed, prior_jobs, log_of)
    if repeat:
        return repeat
    if not failed:
        return None
    rate_limited = []
    for job in failed:
        text = log_of(job)
        if text and FLAKY_TEXT.search(text):
            if not (RATE_LIMIT_TEXT.search(text) and not OTHER_FLAKY_TEXT.search(text)):
                return None
            rate_limited.append(job)
    names = ", ".join(sorted({str(job.get("name")) for job in failed}))
    if rate_limited:
        # RATE_LIMIT_NOT_RESET: nightly-next run 48726927703's adopt job failed persisting its attestation on the
        # installation's spent hour; the re-run 13 min later hit the same limit in the same two jobs. A rate-limit
        # failure is re-run only once its hour can have reset.
        ended = [_epoch(job.get("completed_at")) for job in rate_limited]
        if all(t is not None and now() - t < RATE_LIMIT_RESET_S for t in ended):
            return (f"its attempt {run.get('run_attempt') or 1} failed in {names} on a GitHub rate limit under "
                    f"{RATE_LIMIT_RESET_S // 60} min ago: a re-run now hits the same spent hour (RATE_LIMIT_NOT_RESET)")
        return None
    return (f"its attempt {run.get('run_attempt') or 1} failed in {names} with no 5xx, rate limit or lost runner in "
            "the log: the same commit fails the same way (SAME_FAILURE_SKIP)")


def superseded(run: Mapping[str, Any], newest: Mapping[str, Any] | None) -> bool:
    """A feat-cmux-next run a newer push at another commit superseded: that push builds and publishes its own tree
    (latest wins, as cmux_tui_artifacts_retry.py treats a cancelled run). A run on another branch, or an unreadable
    newest run (None), is not superseded."""
    if (run.get("head_branch") or "") != "feat-cmux-next" or not newest or not newest.get("head_sha"):
        return False
    return newest["head_sha"] != run.get("head_sha") and int(newest.get("id") or 0) > int(run.get("id") or 0)


def newest_feat_push(repo: str) -> Mapping[str, Any] | None:
    """The newest feat-cmux-next push run of this workflow (one bounded read), or None when it cannot be read."""
    result = _gh("api", f"repos/{repo}/actions/workflows/cmux-tui-artifacts.yml/runs?branch=feat-cmux-next"
                        "&event=push&per_page=1")
    try:
        return (json.loads(result.stdout).get("workflow_runs") or [None])[0] if result.returncode == 0 else None
    except ValueError:
        return None


_TOKEN_LOCK = threading.Lock()


def _gh(*args: str, run_id: int | None = None) -> subprocess.CompletedProcess[str]:
    with _TOKEN_LOCK:
        used_token = os.environ.get("GH_TOKEN")
    result = subprocess.run(["gh", *args], capture_output=True, text=True)
    refused = f"{result.stderr}\n{result.stdout}"
    if result.returncode != 0 and RATE_LIMIT_TEXT.search(refused):
        retry = False
        with _TOKEN_LOCK:
            spare = os.environ.get("GH_TOKEN_SPARE")
            current = os.environ.get("GH_TOKEN")
            if current != used_token:
                retry = True
            elif spare and spare != current:
                # One switch for the whole hand-off: the spare token is now GH_TOKEN, so a second refusal is final.
                print("::notice title=tree hand-off token::GH_TOKEN is rate limited; the hand-off continues on GH_TOKEN_SPARE")
                os.environ["GH_TOKEN"] = spare
                del os.environ["GH_TOKEN_SPARE"]
                retry = True
        if retry:
            result = subprocess.run(["gh", *args], capture_output=True, text=True)
            refused = f"{result.stderr}\n{result.stdout}"
    if result.returncode != 0 and RATE_LIMIT_TEXT.search(refused):
        raise QuotaRefused(_rate_limit_retry_before(refused), run_id)
    return result


def _list(path: str, key: str, *, run_id: int | None = None) -> list[dict]:
    """Every item of the `key` list of a paginated endpoint, one bounded `gh api` call per page
    (scripts/ci/gh_pages.py; the gh quota wrapper refuses an unbounded paginating call)."""
    def fetch(url: str) -> Any:
        result = _gh("api", url, run_id=run_id)
        if result.returncode != 0:
            raise RuntimeError(f"gh api {url} failed: {result.stderr.strip()}")
        return {key: json.loads(result.stdout)[key]}
    try:
        return gh_pages.items(fetch, path)
    except gh_pages.PageCapError as error:
        raise RuntimeError(str(error)) from None


def _job_log(repo: str, job_id: Any) -> subprocess.CompletedProcess[str]:
    """A job's log. gh 2.82+ refuses a log's color escapes without --allow-escape-sequences; an older gh (a pool VM's
    apt gh) refuses that flag ("unknown flag", run 48736278181), so the read is repeated without it."""
    result = _gh("api", "--allow-escape-sequences", f"repos/{repo}/actions/jobs/{job_id}/logs")
    if result.returncode != 0 and "unknown flag" in (result.stderr or ""):
        result = _gh("api", f"repos/{repo}/actions/jobs/{job_id}/logs")
    return result


def _job_reader(repo: str) -> tuple[Callable[[int], list[Mapping[str, Any]]], Callable[[Mapping[str, Any]], str | None]]:
    """(jobs of a run, a job's log or None): the reads same_failure makes, one each, only for a failed run."""
    def jobs_of(run_id: int) -> list[Mapping[str, Any]]:
        try:
            return _list(f"repos/{repo}/actions/runs/{run_id}/jobs?filter=latest&per_page=100", "jobs", run_id=run_id)
        except RuntimeError:
            return []

    def log_of(job: Mapping[str, Any]) -> str | None:
        result = _job_log(repo, job["id"])
        return result.stdout if result.returncode == 0 else None
    return jobs_of, log_of


def prior_attempt_jobs(repo: str) -> Callable[[int, int], list[Mapping[str, Any]]]:
    """The jobs of one earlier attempt of a run (same_failure's SAME_SIGNATURE_TWICE read)."""
    def read(run_id: int, attempt: int) -> list[Mapping[str, Any]]:
        return _list(f"repos/{repo}/actions/runs/{run_id}/attempts/{attempt}/jobs?per_page=100", "jobs", run_id=run_id)
    return read


def rerun_manifest(repo: str, run_id: int) -> tuple[subprocess.CompletedProcess[str], str]:
    """Re-run what writes run `run_id`'s commit manifest: its adopt job alone (GitHub re-runs the jobs that need
    it too), else the whole run. (the rerun's result, what was re-run)."""
    try:
        jobs = _list(f"repos/{repo}/actions/runs/{run_id}/jobs?filter=latest&per_page=100", "jobs", run_id=run_id)
    except RuntimeError as error:
        print(f"::notice::could not read the jobs of run {run_id} ({error}); re-running the whole run")
        jobs = []
    adopt = next((job for job in jobs if job.get("name") == ADOPT_JOB_NAME
                  and job.get("conclusion") in ADOPT_JOB_RAN and job.get("id")), None)
    if adopt is not None:
        return _gh("run", "rerun", "--job", str(adopt["id"]), "--repo", repo, run_id=run_id), f"job {adopt['id']} ({ADOPT_JOB_NAME})"
    return _gh("run", "rerun", str(run_id), "--repo", repo, run_id=run_id), "the whole run"


def _delete_marker_msg(repo: str, artifact: int, deferred: int) -> str | None:
    # Right after the re-run the delete can answer 404: the marker is gone already
    # (2026-11-13: run 43364473890 re-ran its deferred run and went red on that 404).
    deleted = _gh("api", "-X", "DELETE", f"repos/{repo}/actions/artifacts/{artifact}", run_id=deferred)
    if deleted.returncode != 0 and MARKER_GONE.search(deleted.stderr):
        return f"Deferred marker {artifact} of run {deferred} was already gone."
    if deleted.returncode != 0:
        return f"::warning::could not delete deferred marker {artifact} of run {deferred}: {deleted.stderr.strip()}"
    return None


def _delete_marker(repo: str, artifact: int, deferred: int) -> None:
    msg = _delete_marker_msg(repo, artifact, deferred)
    if msg:
        print(msg)


def deferred_runs(repo: str, candidates: Sequence[tuple[int, int, str, Mapping[str, Any]]]) -> dict[int, Mapping[str, Any]]:
    """Read candidate run records from one workflow page, then one bounded id read for each page miss."""
    embedded = {deferred: run for _, deferred, _, run in candidates
                if run.get("status") is not None or run.get("run_attempt") is not None}
    missing = [row for row in candidates if row[1] not in embedded]
    if not missing:
        return embedded
    # Artifact workflow_run objects do not include status/run_attempt/created_at. Read one page scoped to this
    # workflow, never the repository-wide run list (which is far past gh_pages.MAX_PAGES on this repository).
    # If this shared metadata read is refused, name the first rerunnable candidate rather than the
    # publishing run. The marker remains actionable: it identifies a deferred workflow to retry.
    candidate_run = candidates[0][1] if candidates else None
    page = _gh("api", f"repos/{repo}/actions/workflows/cmux-tui-artifacts.yml/runs?per_page=100&page=1",
               run_id=candidate_run)
    if page.returncode == 0:
        runs = json.loads(page.stdout).get("workflow_runs", [])
        embedded.update({int(run["id"]): run for run in runs if run.get("id") is not None})
    still_missing = [row[1] for row in missing if row[1] not in embedded]
    if len(still_missing) > 1:
        def _fetch_one(deferred: int) -> tuple[int, Mapping[str, Any] | None]:
            result = _gh("api", f"repos/{repo}/actions/runs/{deferred}", run_id=deferred)
            if result.returncode == 0 and result.stdout.strip():
                return deferred, json.loads(result.stdout)
            return deferred, None

        with concurrent.futures.ThreadPoolExecutor(max_workers=min(8, len(still_missing))) as pool:
            for deferred, record in [fut.result() for fut in [pool.submit(_fetch_one, d) for d in still_missing]]:
                if record is not None:
                    embedded[deferred] = record
    else:
        for deferred in still_missing:
            result = _gh("api", f"repos/{repo}/actions/runs/{deferred}", run_id=deferred)
            if result.returncode == 0 and result.stdout.strip():
                embedded[deferred] = json.loads(result.stdout)
    return embedded


def rerun_published(repo: str, run_id: int, key: str) -> None:
    """Re-run every completed run that deferred to published tree `key`, so each writes its commit manifest."""
    artifacts = _list(f"repos/{repo}/actions/artifacts?name=cmux-tui-tree-deferred-{key}&per_page=100", "artifacts")
    candidates = order_candidates(artifacts, run_id)
    if not candidates:
        print(f"No run of tree {key} deferred to it.")
        return
    records = deferred_runs(repo, candidates)

    def _process_one(artifact: int, deferred: int, branch: str) -> tuple[list[str], str | None]:
        lines: list[str] = []
        run = records.get(deferred)
        if run is None:
            return lines, f"could not read run {deferred} ({branch}) from the batched run list"
        allowed, why = may_rerun(run, PUBLISHED_MAX_ATTEMPT)
        if not allowed:
            lines.append(f"Not re-running run {deferred} ({branch}): {why}.")
            return lines, None
        same = same_failure(run, *_job_reader(repo), prior_jobs=prior_attempt_jobs(repo))
        if same:
            lines.append(f"::notice title=re-run skipped::not re-running run {deferred} ({branch}): {same}.")
            return lines, None
        rerun, what = rerun_manifest(repo, deferred)
        if rerun.returncode != 0 and RERUN_REFUSED.search(rerun.stderr):
            lines.append(f"::notice title=re-run refused::GitHub will not re-run run {deferred} ({branch}) now: "
                         f"{rerun.stderr.strip()}. Its marker stays; the manifest sweep re-runs it once it has ended.")
            return lines, None
        if rerun.returncode != 0:
            return lines, f"could not re-run run {deferred} ({branch}): {rerun.stderr.strip()}"
        lines.append(f"Re-ran run {deferred} ({branch}, {why}; {what}): tree {key} is published, and that run writes its commit manifest from it.")
        del_msg = _delete_marker_msg(repo, artifact, deferred)
        if del_msg:
            lines.append(del_msg)
        return lines, None

    if len(candidates) > 1:
        with concurrent.futures.ThreadPoolExecutor(max_workers=min(6, len(candidates))) as pool:
            futs = [pool.submit(_process_one, artifact, deferred, branch) for artifact, deferred, branch, _ in candidates]
            outcomes = [fut.result() for fut in futs]
    else:
        outcomes = [_process_one(artifact, deferred, branch) for artifact, deferred, branch, _ in candidates]

    failed = []
    for lines, err in outcomes:
        for line in lines:
            print(line)
        if err is not None:
            failed.append(err)
    if failed:
        raise RuntimeError("; ".join(failed))


def _output(name: str, value: str) -> None:
    path = os.environ.get("GITHUB_OUTPUT")
    if path:
        with open(path, "a", encoding="utf-8") as handle:
            handle.write(f"{name}={value}\n")


def handoff(repo: str, run_id: int, key: str) -> None:
    jobs = _list(f"repos/{repo}/actions/runs/{run_id}/jobs?filter=latest&per_page=100", "jobs")

    logs: dict[Any, str | None] = {}

    def log_of(job: Mapping[str, Any]) -> str | None:
        if job["id"] in logs:
            return logs[job["id"]]
        # gh refuses a log's color escapes without --allow-escape-sequences (as nightly_next_retry_exhausted.py).
        result = _job_log(repo, job["id"])
        if result.returncode != 0:
            print(f"::warning::could not read the log of job {job['id']} ({job.get('name')}): {result.stderr.strip()}")
        logs[job["id"]] = result.stdout if result.returncode == 0 else None
        return logs[job["id"]]

    if quota_only_failure(jobs, log_of):
        print(f"::warning title=tree hand-off skipped::run {run_id} failed only on GitHub's rate limit or "
              f"attestation; a re-run would spend the same quota. Tree {key} is left for the next push of the key.")
        return
    if compile_error_failure(jobs, log_of):
        # RED_TREE_MARK: the workflow saves cmux-tui-red-tree-<key>, and tree-preflight of a later feat-cmux-next push
        # of the same key skips its builds instead of failing the same way (base-coalesce re-opens the window on a red).
        _output("red_tree", "true")
        print(f"::warning title=tree hand-off skipped::run {run_id} failed on a Rust compile error in a build leg; a "
              f"run that deferred tree {key} builds the same source and fails the same way. The next push of a new "
              "key builds it; a person can still re-run a run by hand (gh run rerun RUN).")
        return
    artifacts = _list(f"repos/{repo}/actions/artifacts?name=cmux-tui-tree-deferred-{key}&per_page=100", "artifacts")
    candidates = order_candidates(artifacts, run_id)
    if not candidates:
        print(f"No run of tree {key} deferred to this one.")
        return
    newest = newest_feat_push(repo) if any(row[2] == "feat-cmux-next" for row in candidates) else None
    for artifact, deferred, branch, _ in candidates:
        result = _gh("api", f"repos/{repo}/actions/runs/{deferred}")
        if result.returncode != 0 or not result.stdout.strip():
            print(f"::warning::could not read run {deferred} ({branch}): {result.stderr.strip()}")
            continue
        record = json.loads(result.stdout)
        # A whole-run re-run of an older feat-cmux-next commit rebuilds every target for a tree nothing installs once
        # a newer push exists: 2026-11-28, the hand-off's re-runs (CI pool and cmux-bot tokens) cost about 2,400
        # runner-min a day, most of them on such heads.
        if superseded(record, newest):
            print(f"Not re-running run {deferred} ({branch}): superseded by run {newest.get('id')} at "
                  f"{str(newest['head_sha'])[:12]}, a newer feat-cmux-next push that builds its own tree.")
            continue
        allowed, why = may_rerun(record)
        if not allowed:
            print(f"Not re-running run {deferred} ({branch}): {why}.")
            continue
        same = same_failure(record, *_job_reader(repo), prior_jobs=prior_attempt_jobs(repo))
        if same:
            print(f"::notice title=re-run skipped::not re-running run {deferred} ({branch}): {same}.")
            continue
        rerun = _gh("run", "rerun", str(deferred), "--repo", repo)
        if rerun.returncode != 0:
            print(f"::warning::could not re-run run {deferred} ({branch}): {rerun.stderr.strip()}")
            continue
        print(f"Re-ran run {deferred} ({branch}, {why}), which deferred to this one, to build tree {key}.")
        # The marker is used once. If it cannot be deleted, a later owner may re-run this run again, but only
        # up to MAX_ATTEMPT: the cap is read from the run itself, not from the marker. The key was handed on,
        # so the step passes.
        _delete_marker(repo, artifact, deferred)
        return
    print(f"::warning::no run that deferred tree {key} to this one could be re-run")


def validate_fault_result(value: str | None) -> str:
    """Accept only GitHub's known upstream job results before making API calls."""
    if value not in FAULT_RESULTS:
        raise ValueError("invalid publish-tree result")
    return value


def quota_wait_seconds(retry_before: str, now: datetime) -> float | None:
    """Seconds from NOW until RETRY_BEFORE (an HH:MMZ boundary, the next such minute) plus the slack, or None when
    that is unreadable or past HANDOFF_WAIT_MAX_S."""
    match = re.fullmatch(r"(\d{2}):(\d{2})Z", retry_before.strip())
    if not match:
        return None
    now = now.astimezone(timezone.utc)
    target = now.replace(hour=int(match.group(1)), minute=int(match.group(2)), second=0, microsecond=0)
    if target < now - timedelta(minutes=1):
        target += timedelta(days=1)
    wait = max(0.0, (target - now).total_seconds()) + HANDOFF_WAIT_SLACK_S
    return wait if wait <= HANDOFF_WAIT_MAX_S else None


def fits_before_the_job_ends(wait: float, sleep: Callable[[float], None]) -> bool:
    """Whether a WAIT-second sleep ends job_deadline.LEAVE_S before this job's deadline (JOB_END_EPOCH; in the
    artifacts jobs GH_HTTP_DEADLINE_AT, from their GH_HTTP_DEADLINE_S), or no deadline is known. Only a real sleep can
    run into the runner's kill, so a stubbed SLEEP (a test's) always fits, as in job_deadline.sleep."""
    if sleep is not time.sleep:
        return True
    room = job_deadline.room()
    return room is None or wait <= room


def with_quota_wait(call: Callable[[], None], what: str, sleep: Callable[[float], None],
                    now: Callable[[], datetime]) -> None:
    """Run CALL; on a QuotaRefused whose reset is within HANDOFF_WAIT_MAX_S and before the job's deadline
    (fits_before_the_job_ends), wait it out and run CALL once more. A refusal past either bound, or a second refusal,
    is raised."""
    try:
        call()
        return
    except QuotaRefused as error:
        wait = quota_wait_seconds(error.retry_before, now())
        if wait is None:
            raise
        if not fits_before_the_job_ends(wait, sleep):
            # The runner would cancel the job mid-sleep, with no verdict. The refusal stands instead, and main names
            # it in its one error line (base_red_excuse's tree_handoff_quota_only reads exactly one), so this is no
            # annotation.
            print(f"{what}: the API limit resets before {error.retry_before}, {int(wait)}s away, past this job's "
                  f"deadline (JOB_END_EPOCH); not waiting")
            raise
        print(f"::notice title={what} waits for the API limit::the repo installation's API limit refused a call; "
              f"it resets before {error.retry_before}, so this job waits {int(wait)}s and tries once more")
        sleep(wait)
    call()


def main(argv: list[str], sleep: Callable[[float], None] | None = None,
         now: Callable[[], datetime] | None = None) -> int:
    sleep = sleep or time.sleep
    now = now or (lambda: datetime.now(timezone.utc))
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--repo", required=True)
    parser.add_argument("--run-id", required=True, type=int)
    parser.add_argument("--key", required=True)
    parser.add_argument("--fault-result", required=False,
                        help="the exact needs.publish-tree.result value")
    parser.add_argument("--published", action="store_true",
                        help="the key is published: re-run every run that deferred to it, for its commit manifest")
    args = parser.parse_args(argv)
    try:
        fault_result = validate_fault_result(args.fault_result) if args.fault_result is not None else None
        if not args.published:
            fault_result = validate_fault_result(fault_result)
    except ValueError as error:
        print(f"::error title=tree hand-off refused::{error}; no API calls made", file=sys.stderr)
        return 2
    if not args.published and fault_result == "success":
        print("publish-tree succeeded; no tree hand-off is needed")
        return 0
    if not os.environ.get("GH_TOKEN"):
        print("::warning::tree hand-off needs GH_TOKEN; nothing was handed off", file=sys.stderr)
        return 2
    if args.published:
        try:
            with_quota_wait(lambda: rerun_published(args.repo, args.run_id, args.key), "the published re-run",
                            sleep, now)
        except QuotaRefused as error:
            rerunnable = error.run_id or args.run_id
            print(f"::error title=deferred runs not re-run::[quota-only] deferred runs not re-run for the "
                  f"published tree; run {rerunnable}; no attempt before {error.retry_before}; the repo "
                  "installation's API limit refused its API call. Deferred markers remain for the next run.")
            return 1
        except Exception as error:  # the step fails its job: a deferred commit is left without its manifest
            print(f"::error title=deferred runs not re-run::tree {args.key} is published, but {error}. Those "
                  "commits have no cmux-tui manifest until their runs are re-run (gh run rerun RUN).")
            return 1
        return 0
    try:
        with_quota_wait(lambda: handoff(args.repo, args.run_id, args.key), "the hand-off", sleep, now)
    except QuotaRefused as error:
        print(f"::error title=tree not handed off::tree {args.key} was not handed off: the repo installation's "
              f"API limit refused its API call; no attempt before {error.retry_before}. Dispatch "
              "cmux-tui-tree-request.yml after that window.")
        return 1
    except Exception as error:  # the step fails its job: say why nothing was handed off, and the way out
        print(f"::error title=tree not handed off::tree {args.key} was not handed off: {error}. "
              "No run may build it now: dispatch cmux-tui-tree-request.yml with a commit of the tree.")
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
