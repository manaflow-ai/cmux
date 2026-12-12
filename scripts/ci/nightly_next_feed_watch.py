#!/usr/bin/env python3
"""Alarm when feat-cmux-next work waits too long to reach the nightly-next feed.

nightly-next ships feat-cmux-next: a green push is promoted to the
`nightly-next` branch, whose nightly.yml run publishes appcast-arm64.xml. Any
stage can stall: a red Release compile or an unpublished cmux-tui tree stops
promotion, a red nightly stops publication. Lawrence and Leo daily-drive the
feed, so this checks it every 10 minutes from main (schedule runs only there).
The limit is 30 minutes (Leo, 2026-10-24: "it is unacceptable to have nightlies
>30min out of date"); on 2026-10-26 a 3-hour limit let promotion sit four hours
behind daemon tests queued on a saturated runner label without an alarm.

Waiting is measured from the oldest feat-cmux-next push after the published
commit's own push (cmux-next guards runs on every such push), so a quiet spell
never alarms however old the feed is, and a push that landed while the
published build ran still counts. Past --max-lag-hours it keeps ONE open
`nightly-next-feed-stale` issue, updated in place, naming the last published
commit and the stage that is stuck; it comments only when that reason changes,
and closes the issue once nothing has waited that long. While stale it also
exits 1, so the scheduled run is red rather than green (a stall from 01:44Z on
2026-10-21 sat behind green runs for four hours). A promotion stall quotes the
latest nightly-next tick's refusal tally (nightly-next-tick.yml).

The coordinator alarm (feed_alarm): once the oldest waiting feat-cmux-next push (or the feed's newest build, if
older) is FEED_ALARM_AFTER (2h) old, the issue gets a `Coordinator alarm:` line and a nightly-next-feed-alarm marker, once per stale episode
(the feed's newest item) and again at most every FEED_ALARM_REPEAT (1h), naming the newest failed nightly-next
run's first failing step and its log's HTTP status line. cmuxterm-hq's base-red-watch nightly alarm reads that
marker and pages the coordinator as a FIRE line. On 2026-11-13 the feed sat at 04:32Z for over 15 hours while
every nightly failed at the notary (HTTP 403): the issue said only "still building" (a retry was always
running) and nothing reached a coordinator.

The NEXT starvation guard heals before the alarm: past 20 minutes without a
publication it starts a build of the current tip when no started build carries
it. It runs inside its own boundary so an alarm failure cannot prevent recovery.
Classic NIGHTLY is retired; the legacy NEXT identity still has its own feed
comparison and repair below.

usage: nightly_next_feed_watch.py --repo OWNER/NAME [--max-lag-hours 0.5] [--dry-run]
Needs GH_TOKEN with actions: read and issues: write.
"""
from __future__ import annotations

import argparse
import dataclasses
from dataclasses import dataclass
import datetime as dt
import email.utils
import http.client
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET

# Every way a read can fail in transit. `urllib` raises OSError for a refused
# connection, a timeout or an HTTP status, but a truncated response arrives as
# http.client.IncompleteRead, which is an HTTPException and not an OSError;
# one of those on 2026-10-26 was two guards away from taking the whole check
# down. Feed read failures warn; GitHub failures mark health unavailable.
TRANSPORT = (OSError, http.client.HTTPException)

sys.path.insert(0, str(Path(__file__).resolve().parent))
import github_api  # noqa: E402

# Exit status is part of the workflow's durable health signal.  A stale feed
# is an expected alarm (1); an API outage means this run could not assess
# release health at all (3), so the scheduled job is visibly degraded.
EXIT_OK = 0
EXIT_STALE = 1
EXIT_UNAVAILABLE = 3

# nightly-next has one feed: the bare path cmux NIGHTLY (com.cmuxterm.app.nightly) polls. Each build
# is signed once, as cmux NIGHTLY (hq#7156); the `/next/` cmux NEXT-identity appcast is retired and
# gets no builds, so it is not watched.
BARE_FEED_URL = "https://files-next.cmux.com/nightly-next/appcast-arm64.xml"
NEXT_FEED_URLS = (BARE_FEED_URL,)
# The `/next/` appcast, read only to find builds the legacy jobs have not copied to the bare feed
# (legacy_lag). While nightly-next still runs the copy it is the newer side; once nightly-next signs
# once, it freezes, no build is missing, and nothing is re-run.
FEED_URL = "https://files-next.cmux.com/nightly-next/next/appcast-arm64.xml"
# The old feed, nightly.yml's NIGHTLY_NEXT_LEGACY_FEED_BASE: cmux NIGHTLY (com.cmuxterm.app.nightly,
# Leo's daily driver) has it as SUFeedURL. Only publish-nightly-identity-legacy writes it, re-signing
# each cmux NEXT Nightly build, so a failed legacy job leaves it behind while FEED_URL looks current
# (7 hours on 2026-10-25, every legacy job 403'd on the Actions token's rate limit).
LEGACY_FEED_URL = BARE_FEED_URL
# Job ids from the nightly-next branch's nightly.yml, the copy those runs execute (main's differs).
LEGACY_JOBS = ("legacy-identity-target", "sign-nightly-identity-legacy", "verify-nightly-identity-legacy", "publish-nightly-identity-legacy")
# Nightly freshness (rulebook): no feed more than 30 minutes behind; a legacy job's re-run takes ~15.
LEGACY_MAX_LAG_MINUTES = 15.0
LEGACY_MAX_ATTEMPTS = 3
# A legacy job that ended any of these did not publish, so the watch re-runs it. Cancelled counts:
# the Blacksmith macOS signing jobs sat queued with no runner and were cancelled on 2026-10-30
# (run 41000008430, two attempts), and cmux NIGHTLY's feed stayed 9 hours behind while the watch
# re-ran nothing.
LEGACY_UNPUBLISHED = ("failure", "timed_out", "cancelled")
LABEL = "nightly-next-feed-stale"
PUSH_WORKFLOW = "cmux-next-guards.yml"  # every feat-cmux-next push, no path filter
RELEASE_COMPILE_JOB = "cmux-next Release compile (Xcode 26)"
TICK_WORKFLOW = "nightly-next-tick.yml"
# Runs whose queued jobs can hold the feed back: the cmux-tui artifacts run's
# daemon tests gate the promotion (no daemon-tests.json, no request), and the
# nightly-next run's sign job gates publication. A job queued this long has no
# runner on its label; the alarm names it with that label.
# The golden compile's verdict (it writes the status the promote needs) and the tick itself (it moves nightly-next)
# gate too: on 2026-12-08 the verdict waited 31 min on cmux-need-secret-nightly and the tick sat queued on the
# starved cmux-need-secret-nightly from 04:02Z, nightly-next stood still for 2 hours, and nothing paged (Leo:
# "apparently the nightlies are stuck again? let's unstick this one and keep unsticking as things go").
GATE_RUNS = (("cmux-tui-artifacts.yml", "feat-cmux-next"), ("nightly.yml", "nightly-next"),
             ("nightly-golden-compile.yml", "feat-cmux-next"), ("nightly-next-tick.yml", "main"))
GATE_QUEUED_MINUTES = 10.0
# A gate job queued this long pages the coordinator (alarm_due()) without waiting FEED_ALARM_AFTER: on 2026-11-18
# the tree publication jobs of cmux-tui artifacts run 44289517882 sat queued on blacksmith-4vcpu-ubuntu-2404 while
# NEXT nightlies 44293483500 and 44283774674 failed at "Bundle the cmux-tui client" after 45 min, and nothing paged.
GATE_PAGE_MINUTES = 20.0
GATE_RUNS_READ = 5  # queued or in-progress runs read per workflow, newest first
TICK_ANNOTATION = "nightly-next tick"  # the tick's refusal tally
PUBLISHED_MARKER = re.compile(r"<!--\s*cmux-published-sha:\s*([0-9a-f]{40})\s*-->", re.IGNORECASE)
# nightly.yml's run-name for an unsigned resume (nightly_next_unsigned_run): it
# signs and publishes an older run's saved app, so it never carries the tip
# (scripts/ci/nightly_next_unsigned_resume.py dispatches and counts these).
RESUME_TITLE = re.compile(r"^Resume nightly-next run ([1-9][0-9]*) attempt ([1-9][0-9]?)$")
# nightly.yml's run-name for the loop's own retry of a failed run, which takes the push group's place.
RETRY_TITLE = re.compile(r"^Retry nightly-next \([1-9][0-9]* of [1-9][0-9]*\)$")
# The feed-writing run dispatches this advisory tail only after publication.
# It builds/signs no app, so it must never make the starvation guard wait while
# a newer landing still needs an installable build.
FINISH_TITLE = "Finish a published nightly-next build"
# The coordinator alarm (feed_alarm). cmuxterm-hq's base-red-watch reads ALARM_MARKER and the ALARM_HEAD line
# from the open nightly-next-feed-stale issue's body and pages the coordinator once per marker: keep the three
# in step with its nightly_alarm_pass.
FEED_ALARM_AFTER = dt.timedelta(hours=2)
FEED_ALARM_REPEAT = dt.timedelta(hours=1)
ALARM_MARKER = re.compile(r"<!--\s*nightly-next-feed-alarm:\s*episode=(\S+)\s+at=(\S+)\s*-->")
ALARM_HEAD = "Coordinator alarm: "
# A log line that names an HTTP status (the notary's "HTTP status code: 403", an account API's "HTTP 403").
HTTP_STATUS_LINE = re.compile(r"HTTP status code:? *[1-5][0-9][0-9]|HTTP [1-5][0-9][0-9]\b")
LOG_STAMP = re.compile(r"^\ufeff?\d{4}-\d\d-\d\dT[0-9:.]+Z ")
LOG_MAX_LINES = 2_000_000  # a nightly job's log is ~175k lines; never read without end


@dataclass(frozen=True)
class Stage:
    """What the watcher found; `reason` is the issue line that names the stuck stage. `detail`
    (the tick's refusal tally) changes every tick, so it goes in the body, never in a comment."""
    stale: bool
    waited_hours: float
    since: dt.datetime | None
    reason: str
    detail: str = ""
    # The longest a gate job has waited for a runner, in minutes (queued_gate_jobs()); 0 when none is queued.
    gate_wait: float = 0.0


def as_utc(when: dt.datetime) -> dt.datetime:
    """Every time in this file is aware UTC.

    An appcast pubDate may carry no zone and `fromisoformat` accepts a naive
    string, and mixing one of those into `now - feed` raises TypeError. A
    zoneless time is read as UTC, which is what both producers write.
    """
    return when.replace(tzinfo=dt.timezone.utc) if when.tzinfo is None else when.astimezone(dt.timezone.utc)


def parse_time(value: str) -> dt.datetime:
    return as_utc(dt.datetime.fromisoformat(value.replace("Z", "+00:00")))


def newest_item(feed_xml: str) -> dt.datetime | None:
    dates = []
    for raw in re.findall(r"<pubDate>([^<]+)</pubDate>", feed_xml):
        try:
            dates.append(as_utc(email.utils.parsedate_to_datetime(raw)))
        except (TypeError, ValueError):
            continue  # one malformed item never hides the rest of the feed
    return max(dates) if dates else None


def failed_steps(jobs: list[dict]) -> str:
    out = []
    for job in jobs:
        if job.get("conclusion") not in ("failure", "timed_out"):
            continue
        steps = [step["name"] for step in job.get("steps") or [] if step.get("conclusion") == "failure"]
        out.append(f"{job['name']} (step: {', '.join(steps)})" if steps else job["name"])
    return "; ".join(out) or "no failed job recorded"


def queued_gates(now: dt.datetime, runs_by_workflow: list[tuple[str, list[dict]]], jobs_of,
                 minutes: float = GATE_QUEUED_MINUTES) -> str:
    """Name every job still waiting for a runner after `minutes`, with its label (queued_gate_jobs())."""
    return "; ".join(text for _, text in queued_gate_jobs(now, runs_by_workflow, jobs_of, minutes))


def queued_gate_jobs(now: dt.datetime, runs_by_workflow: list[tuple[str, list[dict]]], jobs_of,
                     minutes: float = GATE_QUEUED_MINUTES) -> list[tuple[float, str]]:
    """(minutes waited, its line) for every job still waiting for a runner after `minutes`, with its label.

    runs_by_workflow: (workflow, its queued runs newest first). A run whose
    other jobs finished but whose gate job never got a runner reads as one
    queued run; that is the stall a red Release compile or a failed job never
    shows (2026-10-26: "cmux_next_ daemon tests (macOS)" queued on
    glaeda-side-std-xcode-26.6 while the tick refused every newer commit).
    """
    out = []
    for workflow, runs in runs_by_workflow:
        for run in runs[:GATE_RUNS_READ]:
            for job in jobs_of(run):
                if job.get("status") != "queued":
                    continue
                # created_at is when the job was queued; started_at is the runner's start.
                since = job.get("created_at") or job.get("started_at") or run.get("created_at")
                try:
                    waited = (now - parse_time(since)).total_seconds() / 60
                except (TypeError, ValueError):
                    continue
                if waited < minutes:
                    continue
                labels = ", ".join(job.get("labels") or []) or "no label recorded"
                out.append((waited, f"{workflow} job \"{job.get('name', '?')}\" queued {waited:.0f} min on {labels} "
                                    f"({run.get('head_sha', '')[:12]}, {run.get('html_url', run.get('id', '?'))})"))
    return out


def assess(now: dt.datetime, newest: dt.datetime, pushes: list[dict], nightly: list[dict],
           jobs_of, artifacts: list[dict], compiles: list[dict], max_lag_hours: float, tick_refusal=lambda: "") -> Stage:
    """pushes: the waiting feat-cmux-next push runs (only the oldest matters); nightly: nightly-next push runs since
    `newest` (newest first); artifacts / compiles: the latest feat-cmux-next cmux-tui artifacts
    and cmux-next push runs (newest first); jobs_of(run) lists a run's jobs; tick_refusal() is the
    latest nightly-next tick's refusal tally, read only for a promotion stall."""
    if not pushes:
        return Stage(False, 0.0, None, "No feat-cmux-next push since the feed's newest item.")
    since = min(parse_time(run["created_at"]) for run in pushes)
    waited = (now - since).total_seconds() / 3600
    detail = ""
    # The newest nightly-next run that is building or decided: a newer build supersedes an older failure.
    latest = next((run for run in nightly if run.get("status") != "completed" or run.get("conclusion") in ("success", "failure", "timed_out")), None)
    if latest and latest.get("status") != "completed":
        reason = f"nightly-next run {latest['html_url']} on {latest['head_sha'][:12]} is still building."
        # A running build is not progress when every build before it failed: on 2026-11-13 a retry was always
        # running, so for 15 hours this said "still building" and never named the notary 403 that failed them all.
        finished = [run for run in nightly if run.get("status") == "completed" and run.get("conclusion") in ("success", "failure", "timed_out")]
        failed = [run for run in finished if run.get("conclusion") in ("failure", "timed_out")]
        if failed:
            try:
                steps = failed_steps(jobs_of(failed[0]))
            except (*TRANSPORT, KeyError, TypeError) as error:  # a diagnostic read never holds the alarm back
                steps = "its jobs were unreadable"
                print(f"::warning::could not read the jobs of {failed[0].get('html_url')}: {error!r}")
            reason += (f" {len(failed)} of the {len(finished)} nightly-next runs finished since the feed's newest item failed; "
                       f"the newest failure, {failed[0]['html_url']}: {steps}.")
    elif latest and latest.get("conclusion") == "success":
        reason = f"nightly-next run {latest['html_url']} on {latest['head_sha'][:12]} passed but did not publish (debounced or skipped publication)."
    elif latest:
        reason = f"nightly-next run {latest['html_url']} on {latest['head_sha'][:12]} failed: {failed_steps(jobs_of(latest))}."
    else:
        reason = "Nothing was promoted to nightly-next since the feed's newest item."
        refusal = tick_refusal()
        if refusal:
            detail = f"The latest nightly-next tick refused every newer commit: {refusal}"
        artifact = artifacts[0] if artifacts else None
        if artifact and artifact.get("conclusion") == "failure":
            reason += f" The latest feat-cmux-next cmux-tui artifacts run {artifact['html_url']} failed, so its tree is unpublished: {failed_steps(jobs_of(artifact))}."
        # Superseded pushes cancel or skip their compile; read the newest one that finished.
        for compile_run in (run for run in compiles if run.get("status") == "completed"):
            compile_job = next((job for job in jobs_of(compile_run) if job["name"] == RELEASE_COMPILE_JOB), None)
            conclusion = compile_job.get("conclusion") if compile_job else None
            if conclusion in ("failure", "timed_out"):
                reason += f" The latest feat-cmux-next {RELEASE_COMPILE_JOB} is {conclusion}: {compile_run['html_url']}."
            if conclusion in ("success", "failure", "timed_out"):
                break
    return Stage(waited > max_lag_hours, waited, since, reason, detail)


def issue_body(stage: Stage, newest: dt.datetime, now: dt.datetime, published_sha: str, max_lag_hours: float, run_url: str) -> str:
    feed_hours = (now - newest).total_seconds() / 3600
    return "\n\n".join([
        f"feat-cmux-next pushes have waited {stage.waited_hours:.1f} hours (limit {max_lag_hours:g}h) for the nightly-next feed, "
        f"since {stage.since.isoformat(timespec='minutes') if stage.since else '?'}. The feed's newest item is {feed_hours:.1f} hours old "
        f"({newest.isoformat(timespec='minutes')}). Installed nightly-next apps report \"Up to Date\".",
        f"Last published commit: {published_sha or '(unknown)'}.",
        " ".join(filter(None, [stage.reason, stage.detail])),
        f"Checked by {run_url}. This issue is updated in place every 10 minutes, gets a comment when the stuck stage changes, and closes when the feed catches up.",
    ])


def stamp(when: dt.datetime) -> str:
    return when.astimezone(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def status_line(lines) -> str:
    """The last HTTP-status line before the job log's first `##[error]`: the failing step's own words.

    A passing step can print one too (on 2026-11-13 a signing-account check logged "HTTP 403" and went on),
    so the line kept is the newest one when the first error lands, and nothing after it; the notary's "Error: HTTP status code: 403.
    A required agreement is missing or has expired." came right before it."""
    found = ""
    for count, raw in enumerate(lines):
        if count >= LOG_MAX_LINES:
            break
        line = LOG_STAMP.sub("", raw.decode("utf-8", "replace") if isinstance(raw, bytes) else raw).strip()
        if line.startswith("##[error]"):
            return found  # the first failure's own line, or none: a later step's status is not its cause
        elif HTTP_STATUS_LINE.search(line):
            found = line[:300]
    return found


def first_failed_step(job: dict) -> str:
    steps = sorted((step for step in job.get("steps") or [] if step.get("conclusion") in ("failure", "timed_out")),
                   key=lambda step: step.get("number") or 0)
    return f"{job.get('name', '?')} / {steps[0]['name']}" if steps else str(job.get("name", "?"))


def nightly_failure(gh, nightly: list[dict]) -> str:
    """The newest failed nightly-next run since the feed's newest item: its first failing step and the HTTP status
    line of that job's log. Reads one job list and one log, only when an alarm is due (at most hourly)."""
    finished = [run for run in nightly if run.get("status") == "completed" and run.get("conclusion") in ("success", "failure", "timed_out")]
    failed = [run for run in finished if run.get("conclusion") in ("failure", "timed_out")]
    if not failed:
        return "No nightly-next run since the feed's newest item has failed."
    run = failed[0]
    try:
        jobs = [job for job in gh.jobs(run) if job.get("conclusion") in ("failure", "timed_out")]
    except (*TRANSPORT, KeyError, TypeError) as error:
        jobs = []
        print(f"::warning::could not read the jobs of {run.get('html_url')}: {error!r}")
    step = first_failed_step(jobs[0]) if jobs else "no failed job recorded"
    line = ""
    if jobs and jobs[0].get("id"):
        try:
            line = status_line(gh.job_log(jobs[0]["id"]))
        except (*TRANSPORT, ValueError) as error:
            print(f"::warning::could not read the log of job {jobs[0]['id']}: {error!r}")
    return (f"The newest failed nightly-next run {run.get('html_url')} on {str(run.get('head_sha', ''))[:12]} first failed at "
            f"\"{step}\"" + (f": {line}" if line else "") +
            f" ({len(failed)} of {len(finished)} nightly-next runs finished since the feed's newest item failed).")


def latest_running(nightly: list[dict]) -> str:
    run = next((run for run in nightly if run.get("status") != "completed"), None)
    return f"Run {run.get('html_url')} on {str(run.get('head_sha', ''))[:12]} is building now." if run else ""


def alarm_due(now: dt.datetime, newest: dt.datetime, stage: Stage, previous_body: str) -> bool:
    """Whether to alarm the coordinator now: the oldest waiting push (stage.since) or the feed's newest build,
    whichever is older, is FEED_ALARM_AFTER old, pushes have waited past the limit (stage.stale), and this stale
    episode (keyed by the feed's newest item) has not alarmed within FEED_ALARM_REPEAT (the marker the last alarm
    left in the issue body). A gate job queued GATE_PAGE_MINUTES with no runner alarms without waiting out
    FEED_ALARM_AFTER: nothing starts it, so waiting only loses the next nightly.

    The waiting push's age is the lag a person sees (NOW's nightly_freshness_minutes). The feed's age alone missed
    a fresh publish of an old commit: on 2026-11-19 build 4450292330201 of 34acb4912 published at 10:39:52Z while
    37788c3 (06:51:30Z) waited behind it, and nothing paged until 12:39Z, 348 min after that landing."""
    if not stage.stale or stage.since is None:
        return False
    oldest = min(newest, stage.since)
    if now - oldest < FEED_ALARM_AFTER and stage.gate_wait < GATE_PAGE_MINUTES:
        return False
    marker = ALARM_MARKER.search(previous_body or "")
    if not marker or marker.group(1) != stamp(newest):
        return True
    try:
        return now - parse_time(marker.group(2)) >= FEED_ALARM_REPEAT
    except ValueError:
        return True


def feed_alarm(gh, now: dt.datetime, newest: dt.datetime, stage: Stage, nightly: list[dict],
               previous_body: str) -> tuple[str, str]:
    """(the alarm block the issue body carries, the alarm text when one is due now, else "").

    The block is the ALARM_HEAD line and its marker. A run with no alarm due carries the episode's last block
    forward, so the marker that spaces alarms an hour apart survives the body's rewrite every 10 minutes."""
    if not alarm_due(now, newest, stage, previous_body):
        marker = ALARM_MARKER.search(previous_body or "")
        if stage.stale and marker and marker.group(1) == stamp(newest):
            line = next((line for line in (previous_body or "").splitlines() if line.startswith(ALARM_HEAD)), "")
            return "\n\n".join(filter(None, [line, marker.group(0)])), ""
        return "", ""
    failure = nightly_failure(gh, nightly)
    if failure.startswith("No nightly-next run"):
        failure += f" {stage.reason}"  # nothing failed: the stuck stage is the news (a promotion stall, a queue)
    elif latest_running(nightly):
        failure += f" {latest_running(nightly)}"
    if stage.gate_wait >= GATE_PAGE_MINUTES:
        failure += f" A nightly-gating job has waited {stage.gate_wait:.0f} min for a runner. {stage.detail}"
    text = (f"the nightly-next feed has had no new build for {(now - newest).total_seconds() / 3600:.1f}h "
            f"(newest {stamp(newest)}) while feat-cmux-next pushes have waited {stage.waited_hours:.1f}h "
            f"(since {stamp(stage.since) if stage.since else '?'}). {failure}")
    marker = f"<!-- nightly-next-feed-alarm: episode={stamp(newest)} at={stamp(now)} -->"
    print(f"::error title=nightly-next feed alarm::{text}")
    return f"{ALARM_HEAD}{text}\n\n{marker}", text


def ls_remote_sha(repo: str, branch: str, timeout: float = 60) -> str:
    """A branch's tip from git's smart-HTTP ref advertisement, not the REST API.

    The repository is public, so this needs no token and spends none of the installation's
    API budget. On 2026-11-04 that budget ran out and the tick's `git/ref/heads/nightly-next`
    read failed, so ticks 41791114042 and 41791169626 promoted nothing. Raises OSError,
    subprocess.SubprocessError or ValueError; callers fall back to the API."""
    server = os.environ.get("GITHUB_SERVER_URL", "https://github.com").rstrip("/")
    out = subprocess.run(
        ["git", "ls-remote", "--exit-code", f"{server}/{repo}", f"refs/heads/{branch}"],
        capture_output=True, text=True, timeout=timeout, check=True, stdin=subprocess.DEVNULL,
        env={**os.environ, "GIT_TERMINAL_PROMPT": "0"}).stdout
    sha = out.split()[0].lower() if out.split() else ""
    if not re.fullmatch(r"[0-9a-f]{40}", sha):
        raise ValueError(f"git ls-remote {branch}: no sha in {out[:80]!r}")
    return sha


class GitHub:
    def __init__(self, repo: str, token: str, dry_run: bool):
        self.base = f"https://api.github.com/repos/{repo}"
        self.repo = repo
        self.token = token
        self.dry_run = dry_run

    def call(self, method: str, path: str, body: dict | None = None):
        if self.dry_run and method != "GET":
            print(f"dry run: {method} {path} {json.dumps(body)[:200] if body else ''}")
            return {}
        return github_api.request_json(
            self.base + path, self.token, method=method, body=body,
            user_agent="cmux-nightly-next-feed-watch")

    def runs_page(self, workflow: str, branch: str, created: str | None = None, per_page: int = 100, page: int = 1, **extra) -> dict:
        query = {"branch": branch, "event": "push", "per_page": per_page, "page": page, **extra}
        if created:
            query["created"] = created
        return self.call("GET", f"/actions/workflows/{workflow}/runs?{urllib.parse.urlencode(query)}")

    def runs(self, workflow: str, branch: str, created_since: dt.datetime | None = None, per_page: int = 100):
        return self.runs_page(workflow, branch, ">=" + stamp(created_since) if created_since else None, per_page)["workflow_runs"]

    def queued_runs(self, workflow: str, branch: str) -> list[dict]:
        """Queued and in-progress runs, newest first: a run is in_progress while its other jobs
        run and its gate job still waits for a runner, so both statuses are read."""
        runs: dict = {}
        for status in ("queued", "in_progress"):
            query = {"branch": branch, "status": status, "per_page": GATE_RUNS_READ}
            for run in self.call("GET", f"/actions/workflows/{workflow}/runs?{urllib.parse.urlencode(query)}")["workflow_runs"]:
                runs.setdefault(run.get("id"), run)
        return sorted(runs.values(), key=lambda run: run.get("created_at") or "", reverse=True)

    def jobs(self, run: dict) -> list[dict]:
        return self.call("GET", f"/actions/runs/{run['id']}/jobs?filter=latest&per_page=100")["jobs"]

    def job_log(self, job_id: int):
        """A job's log, streamed line by line. The API answers with a redirect to a signed blob URL, which is
        followed without the token (the blob store refuses an Authorization header)."""
        class Stop(urllib.request.HTTPRedirectHandler):
            def redirect_request(self, *args, **kwargs):
                return None
        request = urllib.request.Request(f"{self.base}/actions/jobs/{job_id}/logs", headers={
            "Authorization": f"Bearer {self.token}", "Accept": "application/vnd.github+json",
            "X-GitHub-Api-Version": "2022-11-28"})
        try:
            response = urllib.request.build_opener(Stop).open(request, timeout=30)
        except urllib.error.HTTPError as error:
            location = error.headers.get("Location") if error.code in (301, 302, 303, 307, 308) else None
            if not location:
                raise
            response = urllib.request.urlopen(urllib.request.Request(
                location, headers={"User-Agent": "cmux-nightly-next-feed-watch"}), timeout=60)
        with response:
            yield from response

    def recent_runs(self, workflow: str, branch: str | None = None,
                    now: dt.datetime | None = None) -> list[dict]:
        """Every run of one workflow new enough to still be active.

        Runs come back newest first, so this pages only until a page's oldest
        run predates ACTIVE_LOOKBACK: no delivery run outlives its own timeout
        by six hours, so nothing active can be older than that. A quiet
        workflow costs one call; a busy one pages until it is sure, instead of
        stopping at 100 and missing a stuck run displaced by newer ones.
        Filtering by status would be fewer rows but would miss `requested` and
        `pending`, which ACTIVE counts.
        """
        cutoff = (now or dt.datetime.now(dt.timezone.utc)) - ACTIVE_LOOKBACK
        runs: list[dict] = []
        for page in range(1, 11):
            query = {"per_page": 100, "page": page}
            if branch:
                query["branch"] = branch
            batch = self.call("GET", f"/actions/workflows/{workflow}/runs?{urllib.parse.urlencode(query)}")["workflow_runs"]
            runs.extend(batch)
            if len(batch) < 100:
                break
            oldest = min((parse_time(run["created_at"]) for run in batch if run.get("created_at")),
                         default=None)
            if oldest is not None and oldest < cutoff:
                break
        return runs

    def ref_sha(self, branch: str) -> str:
        """git ls-remote first (no API budget), the refs API only when that fails."""
        try:
            return ls_remote_sha(self.repo, branch)
        except (OSError, subprocess.SubprocessError, ValueError) as error:
            print(f"git ls-remote {branch} failed ({error!r}); reading it through the API")
        return self.call("GET", f"/git/ref/heads/{branch}")["object"]["sha"]

    def ref_commit(self, branch: str) -> tuple[str, dt.datetime | None]:
        """The branch tip and when it landed, for the age comparison below.

        The time is None when it cannot be read; a guard treats that as "every
        active run might already carry the tip" and so never doubles a build.
        """
        sha = self.ref_sha(branch)
        try:
            return sha, parse_time(self.call("GET", f"/commits/{sha}")["commit"]["committer"]["date"])
        except TRANSPORT:
            raise
        except (AttributeError, KeyError, TypeError, ValueError):
            return sha, None

    def dispatch(self, workflow: str, ref: str, inputs: dict[str, str] | None = None) -> None:
        self.call("POST", f"/actions/workflows/{workflow}/dispatches", {"ref": ref, "inputs": inputs or {}})

    def tick_refusal(self) -> str:
        try:
            runs = self.call("GET", f"/actions/workflows/{TICK_WORKFLOW}/runs?status=success&per_page=1")["workflow_runs"]
            for job in self.jobs(runs[0]) if runs else []:
                for note in self.call("GET", f"/check-runs/{job['id']}/annotations?per_page=50"):
                    if note.get("title") == TICK_ANNOTATION:
                        return f"{note.get('message', '').strip()} ({runs[0]['html_url']})"
        except TRANSPORT:
            raise
        except (KeyError, IndexError, TypeError):
            pass
        return ""


ACTIVE = {"queued", "requested", "waiting", "pending", "in_progress"}
# No nightly, tick, train or promotion run outlives its own timeout by this
# much, so a run older than this cannot still be delivering.
ACTIVE_LOOKBACK = dt.timedelta(hours=6)


def is_active_delivery_run(workflow: str, branch: str | None, run: dict) -> bool:
    if run.get("status") not in ACTIVE:
        return False
    if workflow == "nightly.yml" and branch == "main" and run.get("event") == "schedule":
        title = run.get("display_title", "")
        if "17 */6" in title:
            return False
        if "2,17,32,47 * * * *" in title or "5 8 * * *" in title or "17 * * * *" in title or "47 8" in title:
            return True
        # Legacy unnamed schedules fail closed during rollout: never dispatch
        # a competing classic publication while its purpose is ambiguous.
        return True
    return True


# cmux NEXT's rolling rule: the tip is dispatched once the feed or the tip is
# this old and no started build carries it. This watch runs every 10 minutes, so the tip is
# asked for at most 30 minutes after the feed's last publication; the tick
# dispatches at landing besides (nightly-next-tick.yml), so this is the backstop.
NEXT_STARVATION_MINUTES = 20.0
# A queued run that has not started is not building anything. A run counts as
# started while a job of it runs, waits on an environment gate, or has waited
# less than this for a runner. On 2026-10-28 and -29 nightly-next runs sat 34
# and 73 minutes with `decide` queued on a Linux label that started nothing,
# and every one of them counted as active, so neither this guard nor the tick
# started a newer build (pattern audit, cmuxterm-hq#4946 item 2).
UNSTARTED_MINUTES = 10.0
# The publication job: once it has finished, the run has nothing left that
# moves the feed (deltas and release names follow it).
PUBLISH_JOB = "publish-nightly"


def queued_minutes(job: dict, run: dict, now: dt.datetime) -> float:
    """How long a queued job has waited, from the first timestamp the API gave: the job's
    created_at, its started_at (a queued job's equals created_at), then the run's run_started_at
    and created_at, which the runs API always supplies. With none of them the job counts as
    waiting forever: a missing time never reads as zero, so it never keeps a stuck run active."""
    for source, field in ((job, "created_at"), (job, "started_at"), (run, "run_started_at"), (run, "created_at")):
        value = source.get(field)
        if not value:
            continue
        try:
            return (now - parse_time(value)).total_seconds() / 60
        except (TypeError, ValueError):
            continue
    return float("inf")


def holds_push_group(run: dict) -> bool:
    """Whether a nightly.yml run on nightly-next is in the shared push group
    (nightly-build-nightly-next-push, feat-cmux-next's nightly.yml): a push, or the loop's retry
    dispatch. Sign stages, resumes and other dispatches have groups of their own."""
    if run.get("head_branch") not in (None, "nightly-next"):
        return False
    title = str(run.get("display_title") or "")
    if run.get("event") == "push":
        return not RESUME_TITLE.match(title)
    return run.get("event") == "workflow_dispatch" and bool(RETRY_TITLE.match(title))


# The one-job nightly-next build (feat-cmux-next's nightly.yml, vars.NIGHTLY_NEXT_ONE_JOB). It holds the push
# slot itself (its job group, one per signer Mac since 2026-11-21: nightly-next-one-push-<host>, design
# manaflow-ai/cmuxterm-hq#17011), so the run's tail after the feed holds nothing. The jobs API names no group, so
# run_holds_group and the starvation guard (started) match the job by this name, which covers every host's group.
ONE_JOB = "nightly-next-one"


def run_holds_group(run: dict, jobs: list[dict], now: dt.datetime,
                    unstarted_minutes: float = UNSTARTED_MINUTES) -> bool:
    """Whether an active run still holds its concurrency group: `run_is_building` without the
    publication cut-off, since a run that published keeps its group through its tail (deltas, the
    GitHub release, the sign handoff), and a newer push then waits behind it.

    A loop run whose nightly-next-one ran holds the push slot only while that job is not done: the slot is the
    job's own group, and its tail (published-build, dSYMs, the GitHub release, dispatch-published-in) held the
    next landing 5-10 min more (holders 43581845419 and 43605506661: 22.1 and 23.9 min landing to run created).
    Until then it holds however long it waits: queued or pending, it is the one loop run at the slot, and a
    promotion would only get it replaced (2026-11-12). A skipped nightly-next-one (the split jobs build) keeps
    the rule below. A run pending on a concurrency group with no job yet holds too, for the same reason."""
    if run.get("status") == "completed":
        return False
    one = next((job for job in jobs if job.get("name") == ONE_JOB), None)
    if one is not None:
        if one.get("status") != "completed":
            return True
        if one.get("conclusion") != "skipped":
            return False
    if not jobs:
        # No job yet: pending on its concurrency group (holds), or just created.
        if run.get("status") == "pending":
            return True
        return queued_minutes({}, run, now) < unstarted_minutes
    if any(job.get("status") in ("in_progress", "waiting") for job in jobs):
        return True
    unserved = [job for job in jobs if job.get("status") in ("queued", "pending", "requested")
                and not job.get("runner_name")]
    return not unserved or any(queued_minutes(job, run, now) < unstarted_minutes for job in unserved)


def run_is_building(run: dict, jobs: list[dict], now: dt.datetime,
                    unstarted_minutes: float = UNSTARTED_MINUTES) -> bool:
    """Whether an active run is still on its way to the feed.

    False for a completed run, a run whose publication job has finished, and a
    run with nothing running whose queued jobs have all waited
    `unstarted_minutes` or more without a runner (a label that starts nothing;
    `queued_minutes`). A job `waiting` on an environment is gated, not stuck,
    so it keeps the run.
    """
    if run.get("event") == "workflow_dispatch" and str(run.get("display_title") or "").startswith(FINISH_TITLE):
        return False
    if any(job.get("name") == PUBLISH_JOB and job.get("status") == "completed" for job in jobs):
        return False
    return run_holds_group(run, jobs, now, unstarted_minutes)


def started(gh: "GitHub", run: dict, now: dt.datetime, errors: list[Exception] | None = None) -> bool:
    """run_is_building for one run, reading its jobs. A failed read keeps the run (fail
    closed: it may be carrying the tip, and a doubled build is the worse mistake)."""
    try:
        return run_is_building(run, gh.jobs(run), now)
    except TRANSPORT as error:
        if errors is not None:
            errors.append(error)
        return True
    except Exception:  # noqa: BLE001 - malformed job data fails closed
        return True


# A promotion on main (nightly.yml, run-name "Promote nightly-next to ...") moves nightly-next in about 20 s and its
# push run appears within about 20 s more. One created this recently counts as a start whatever its status reads; one
# still running counts until PROMOTION_MINUTES, past which it is stuck, not about to start a build. The rolling rule
# (nightly_next_rolling.py) and this watch's starvation dispatch both read it here (promotion_may_start).
PROMOTION_TITLE = "Promote nightly-next to"
PROMOTION_MINUTES = 15.0
PROMOTION_RACE_MINUTES = 2.0


def promotion_may_start(run: dict, now: dt.datetime, promotion_minutes: float = PROMOTION_MINUTES) -> float | None:
    """The age in minutes of a promotion run on main that may still start a nightly-next build (its push run may not
    be listed yet), None when it is no promotion, or it cannot start one any more."""
    if not str(run.get("display_title") or "").startswith(PROMOTION_TITLE):
        return None
    try:
        age = (now - parse_time(run["created_at"])).total_seconds() / 60
    except (KeyError, TypeError, ValueError):
        return None
    if age < 0:
        return None
    if age < PROMOTION_RACE_MINUTES or (run.get("status") != "completed" and age < promotion_minutes):
        return age
    return None


def next_promotion_in_flight(gh: "GitHub", now: dt.datetime, errors: list[Exception] | None = None) -> str:
    """Why cmux NEXT's starvation dispatch waits for a promotion on main, "" when none may still start a build.

    2026-11-29: tick 46249552481 promoted 98fdc253 at 09:53Z; this watch dispatched the tick at 09:54:11, 32 s before
    that promotion's push run (46249701256) existed, so nothing held it. The dispatched tick promoted 6e5f123e at
    10:02, 98fdc253's run left its slot unbuilt, and 6e5f123e's run failed: nothing published 09:33Z to 11:00Z.
    A failed read holds nothing (with a warning): the tick applies the rolling rule to a dispatch too."""
    try:
        runs = gh.runs_page("nightly.yml", "main", per_page=10, event="workflow_dispatch")["workflow_runs"]
    except TRANSPORT as error:
        if errors is not None:
            errors.append(error)
        print(f"::warning::could not read main's promotions ({error!r}); the tick's rolling rule holds a dispatch")
        return ""
    except Exception as error:  # noqa: BLE001 - a malformed listing holds nothing; the tick still holds
        print(f"::warning::could not read main's promotions ({error!r}); the tick's rolling rule holds a dispatch")
        return ""
    for run in runs:
        age = promotion_may_start(run, now)
        if age is not None:
            return (f"promotion {run.get('html_url', run.get('id', '?'))} ({age * 60:.0f} s old, "
                    f"{run.get('status')}) may still start a nightly-next build")
    return ""


def next_delivery_workflows(train: str) -> list[tuple[str, str]]:
    """The (workflow, branch) runs that may hold cmux NEXT's starvation dispatch back: nightly-next's
    own builds, and the train when it is on (repository variable NIGHTLY_NEXT_TRAIN; a dry run
    publishes nothing). Each counts only when it builds the tip or a commit containing it
    (`next_carries_tip`). Main's runs are not here: classic NIGHTLY is unsupported (Leo,
    2026-10-27), and a classic build or an unsigned resume on main carries no feat-cmux-next tip,
    yet a main run created after the tip landed held the NEXT dispatch back (review of 47a10b07).
    A promotion in flight is not a run here: `next_promotion_in_flight` holds the dispatch for it
    (2026-11-29, 98fdc253's push run was not listed yet). A tick in flight is not counted: the
    dispatch this allows asks the tick, whose rolling rule holds it while a build runs.
    """
    flows = [("nightly.yml", "nightly-next")]
    # GitHub compares strings case-insensitively; so does this.
    if train.strip().lower() == "on":
        flows.append(("nightly-next-train.yml", "feat-cmux-next"))
    return flows


def next_carries_tip(gh: "GitHub", run: dict, tip: str, tip_landed: dt.datetime | None = None,
                     errors: list[Exception] | None = None) -> bool:
    """Whether a cmux NEXT delivery run builds `tip` or a commit that contains it, judged by the
    run's head_sha against the compare API, never by when the run was created. A run with no
    head_sha, or a compare that fails, does not carry it (the dispatch then asks the tick, and the
    promotion ignores a request that does not move nightly-next forward). An unsigned resume never
    carries it: it is dispatched on nightly-next's head but signs an older run's saved app."""
    if RESUME_TITLE.match(str(run.get("display_title") or "")):
        return False
    head = (run.get("head_sha") or "").lower()
    if not head:
        return False
    if head == tip.lower():
        return True
    try:
        status = gh.call("GET", f"/compare/{tip}...{head}").get("status")
    except TRANSPORT as error:
        if errors is not None:
            errors.append(error)
        else:
            print(f"::warning::could not compare {tip[:12]}...{head[:12]} ({error!r}); the run does not count")
        return False
    except Exception as error:  # noqa: BLE001 - malformed compare fails toward dispatching
        print(f"::warning::could not compare {tip[:12]}...{head[:12]} ({error!r}); the run does not count")
        return False
    return status in ("identical", "ahead")


def next_started(gh: "GitHub", run: dict, now: dt.datetime, errors: list[Exception] | None = None) -> bool:
    """`started` for cmux NEXT's guard: a push-group holder counts until it frees the group
    (`run_holds_group`), other runs until they publish. Same fail-closed reads as `started`."""
    if not holds_push_group(run):
        return started(gh, run, now, errors)
    try:
        return run_holds_group(run, gh.jobs(run), now)
    except TRANSPORT as error:
        if errors is not None:
            errors.append(error)
        return True
    except Exception:  # noqa: BLE001 - malformed job data fails closed
        return True


def next_holds_dispatch(gh: "GitHub", run: dict, tip: str, tip_landed: dt.datetime | None = None,
                        errors: list[Exception] | None = None) -> bool:
    """`next_carries_tip`, and also any run in the nightly-next push group (`holds_push_group`: a push
    or the loop's retry), whatever commit it builds. nightly-next pushes share one concurrency group (nightly.yml on feat-cmux-next), so a dispatch beside a started
    push build starts nothing beside it: its promotion's push run waits on the group, and the next one
    gets it cancelled. 13 of 17 nightly-next builds went that way on 2026-11-12 (Leo, ask-4f5b99b22b).
    The tick promotes the newest tip when that build finishes; a push run that has not started does
    not reach this (`started`), so a stuck holder still lets the dispatch through."""
    if holds_push_group(run):
        return True
    return next_carries_tip(gh, run, tip, tip_landed, errors)


def carries_tip(run: dict, tip: str, tip_landed: dt.datetime | None) -> bool:
    """Whether an active run can already be building `tip`.

    True when it is that commit, or when the run was created after the commit
    landed: a tick, a train and a promotion all read the branch tip themselves
    when they dispatch, so anything that started later may be carrying it. A
    run that started earlier is building something older by construction.
    An unsigned resume never carries it: it signs an older run's saved app,
    so a newer tip still builds beside it.
    """
    if RESUME_TITLE.match(str(run.get("display_title") or "")):
        return False
    if (run.get("head_sha") or "").lower() == tip.lower():
        return True
    created = run.get("created_at")
    if tip_landed is None or not created:
        return True
    try:
        return parse_time(created) >= tip_landed
    except ValueError:
        return True


def starvation_dispatch(gh: GitHub, now: dt.datetime, *, feed: dt.datetime | None,
                        published_sha: str, branch: str, workflow: str,
                        ref: str, inputs: dict[str, str] | None = None,
                        active_workflows: list[tuple[str, str | None]] | None = None,
                        minutes: float = 25.0, tip_input: str | None = None,
                        feed_unknown: bool = False, by_tip_age: bool = False,
                        carries=None, api_errors: list[Exception] | None = None,
                        started_check=None, holding=None) -> str:
    """Start one build of the branch tip after `minutes` without a publication.

    Nothing is ever cancelled: a newer tip builds alongside a running build,
    it never evicts it. An active run suppresses the dispatch only when it
    could already carry this tip (`carries_tip`). Before that test, ANY active
    run suppressed it, so a build stuck on an old commit held the feed back for
    as long as it hung -- on 2026-10-26 three nightly-next runs created at
    03:27Z, 04:18Z and 04:23Z kept the guard quiet while the tip moved four
    hours ahead of the feed. A run that has not started (`started`: nothing
    running, every queued job waiting UNSTARTED_MINUTES for a runner) does not
    hold it back either: it is building nothing.

    Two scheduled runs cannot race here: the workflow's concurrency group
    `nightly-next-feed-watch` has `cancel-in-progress: false`, so one runs at
    a time. A run that is already building the tip but started before the tip
    landed can still make this dispatch a duplicate; the tick coalesces, and
    the promotion ignores a request that does not move nightly-next forward.

    Two limits this does not close. `tip_landed` is the commit's committer
    date, not the moment it reached the branch; for this repository they are
    the same, because every commit on these branches arrives by squash merge,
    which sets the committer date at merge time.

    And a tip the release marker already calls published dispatches nothing
    even when a feed path is behind or unreadable. A build cannot fix that
    case -- the promotion ignores a request that does not move the branch
    forward -- and the alarm does not raise it either, because no push is
    waiting. Nothing here covers it, so the run says so in as many words
    rather than reporting a bare "unchanged".

    `tip_input` names the dispatch input that carries the commit, filled in
    from the tip this call resolved. Reading it here rather than in the
    caller's argument list keeps a `fresh` or `unchanged` answer free of API
    calls, and means the dispatched commit is exactly the one that was
    judged stale.

    `carries(run, tip, tip_landed)` replaces `carries_tip`: cmux NEXT passes
    `next_carries_tip`, which reads the run's head_sha against the compare
    API instead of trusting the run's creation time.

    `by_tip_age` (cmux NEXT) is the rolling rule: past `minutes` since the
    feed's newest item OR since the tip landed, the tip is dispatched unless a
    started build carries it. It costs the tip read on every pass, two calls.

    `holding()` (cmux NEXT: `next_promotion_in_flight`) returns why a build that
    is starting but not yet listed holds the dispatch, "" when nothing does.
    """
    if feed_unknown:
        # A feed path we could not read is not evidence of freshness. Usually
        # it is a path the publish step never wrote, which a build does fix,
        # so treat it as stale and let the checks below decide. They are the
        # bound on how often this can fire: a branch that has not moved past
        # the published commit dispatches nothing at all.
        pass
    elif feed is None:
        return "feed unknown, nothing dispatched"
    elif (now - feed).total_seconds() < minutes * 60 and not by_tip_age:
        return "fresh"
    tip, tip_landed = gh.ref_commit(branch)
    if not tip:
        return "unchanged"
    if by_tip_age and not feed_unknown and feed is not None and (now - feed).total_seconds() < minutes * 60:
        # The rolling rule: a feed published a minute ago can still carry a commit
        # from long before the tip, so a fresh feed is fresh only while the tip is
        # younger than `minutes` too.
        if tip_landed is None or (now - tip_landed).total_seconds() < minutes * 60:
            return "fresh"
    if tip == published_sha:
        # The branch has not moved past what the release already carries, so a
        # build would be dispatched for a commit the promotion then ignores.
        # The feed's age is reported, not diagnosed: on a branch that has been
        # quiet for an hour an old newest item is exactly what a correct feed
        # looks like, and this check cannot tell that from a publication that
        # never reached a path. Only the alarm, which compares the feed against
        # the pushes waiting behind it, can, and nothing here covers the case
        # where the tip is published and a feed path still lags.
        if feed_unknown or feed is None:
            return "unchanged: the tip is published and its feed could not be read"
        return f"unchanged: the tip is published, feed newest {feed.isoformat()}"
    active = [run for name, run_branch in (active_workflows or [(workflow, branch)])
              for run in gh.recent_runs(name, run_branch, now)
              if is_active_delivery_run(name, run_branch, run)
              and (carries or carries_tip)(run, tip, tip_landed)
              and (started_check or started)(gh, run, now, api_errors)]
    if active:
        return f"running {active[0].get('html_url', active[0].get('id', '?'))}"
    held = holding() if holding else ""
    if held:
        return f"held: {held}"
    gh.dispatch(workflow, ref, {**(inputs or {}), tip_input: tip} if tip_input else inputs)
    return f"dispatched {workflow} for {tip}"


def feed_source_commit(feed_xml: str) -> str:
    """Source of the highest Sparkle build, matching the publisher's build ordering.

    A missing or conflicting source on the highest build is unknown, never
    evidence that an older item is current. Read namespaced elements/attributes
    rather than depending on XML prefixes or the order of items.
    """
    sparkle = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
    source_tag = "{https://cmux.com/xml-namespaces/cmux}sourceCommit"
    try:
        root = ET.fromstring(feed_xml)
    except ET.ParseError:
        return ""
    highest = -1
    sources: set[str] = set()
    for item in root.iter("item"):
        versions = [element.text or "" for element in item.iter(sparkle + "version")]
        versions.extend(element.get(sparkle + "version", "") for element in item.iter()
                        if sparkle + "version" in element.attrib)
        if not versions:
            continue
        if any(not re.fullmatch(r"[0-9]{1,20}", value.strip()) for value in versions):
            return ""
        build = max(int(value.strip()) for value in versions)
        if build < highest:
            continue
        if build > highest:
            highest, sources = build, set()
        commits = [(element.text or "").strip().lower() for element in item.findall(source_tag)]
        sources.add(commits[0] if len(commits) == 1 and re.fullmatch(r"[0-9a-f]{40}", commits[0]) else "")
    return next(iter(sources)) if len(sources) == 1 else ""


def published_commit(gh: GitHub) -> str:
    # Publication to the CDN can precede the advisory GitHub release mirror.
    # Use the appcast clients actually poll for freshness and recovery decisions.
    try:
        source = feed_source_commit(fetch_feed(BARE_FEED_URL))
    except TRANSPORT:
        source = ""
    if source:
        return source
    print("::warning::nightly feed source unavailable; falling back to GitHub release marker")
    try:
        body = gh.call("GET", "/releases/tags/nightly-next").get("body") or ""
    except TRANSPORT:
        raise
    except Exception:  # noqa: BLE001 - a malformed release only loses one line
        return ""
    match = PUBLISHED_MARKER.search(body)  # scripts/ci/nightly-publication-marker.py
    return match.group(1).lower() if match else ""


def oldest_waiting_push(gh: GitHub, published_sha: str, newest: dt.datetime) -> dict | None:
    """The oldest feat-cmux-next push after the published commit's push (else since the
    feed's newest item). Runs list newest first and a busy day has hundreds, so read
    the count and then the last page; a filtered listing stops at 1000 results, which
    is still far past the limit."""
    created = ">=" + stamp(newest)
    if published_sha:
        own = gh.runs_page(PUSH_WORKFLOW, "feat-cmux-next", per_page=1, head_sha=published_sha)["workflow_runs"]
        if own:
            created = ">" + stamp(parse_time(own[0]["created_at"]))
    total = gh.runs_page(PUSH_WORKFLOW, "feat-cmux-next", created, per_page=1)["total_count"]
    if not total:
        return None
    return gh.runs_page(PUSH_WORKFLOW, "feat-cmux-next", created, per_page=1, page=min(total, 1000))["workflow_runs"][0]


def fetch_feed(url: str) -> str:
    # The CDN answers Python's default user agent with 403.
    request = urllib.request.Request(url, headers={"Cache-Control": "no-cache", "User-Agent": "cmux-nightly-next-feed-watch"})
    with urllib.request.urlopen(request, timeout=30) as response:
        return response.read().decode("utf-8", "replace")


def read_feed(url: str) -> dt.datetime | None:
    return newest_item(fetch_feed(url))


def nightly_builds(feed_xml: str) -> list[tuple[int, dt.datetime]]:
    """Each Nightly-ring item's build and date: tagged cmux-next, as nightly_next_ring.py select
    keeps them (an untagged item is on no ring)."""
    builds = []
    for item in re.findall(r"<item>.*?</item>", feed_xml, re.DOTALL):
        channel = re.search(r"<sparkle:channel>([^<]*)</sparkle:channel>", item)
        version = re.search(r"<sparkle:version>\s*(\d+)\s*</sparkle:version>", item)
        date = re.search(r"<pubDate>([^<]+)</pubDate>", item)
        if not (version and date and channel and channel.group(1) == "cmux-next"):
            continue
        try:
            builds.append((int(version.group(1)), as_utc(email.utils.parsedate_to_datetime(date.group(1)))))
        except (TypeError, ValueError):
            continue  # one malformed item never hides the rest of the feed, as in newest_item
    return builds


def legacy_lag(now: dt.datetime, next_xml: str, legacy_xml: str,
               max_lag_minutes: float = LEGACY_MAX_LAG_MINUTES) -> tuple[int | None, str]:
    """(the build cmux NIGHTLY's feed has waited for past the limit, or None; what was found).
    Reads only the two feeds, so an API error never hides a stale feed."""
    legacy = nightly_builds(legacy_xml)
    old, old_published = max(legacy, default=(0, None))
    # Every Nightly build cmux NIGHTLY's feed lacks. The wait runs from the oldest of them, so a
    # newer publication never restarts it; the newest is the one the legacy jobs should publish.
    builds = nightly_builds(next_xml)
    missing = sorted(item for item in builds if item[0] > old)
    if not missing:
        return None, f"current at build {old}"
    since = min(published for _, published in missing)
    # A skipped republish leaves cmux NEXT's feed without its earlier items (cx-urd.67), so the
    # oldest missing build may be gone: then the wait runs from cmux NIGHTLY's own newest build.
    if old_published is not None and not any(build <= old for build, _ in builds):
        since = min(since, old_published)
    waited = (now - since).total_seconds() / 60
    build = missing[-1][0]
    if waited <= max_lag_minutes:
        return None, f"build {build} is {waited:.0f} min behind; the legacy jobs have {max_lag_minutes:g}"
    return build, f"cmux NIGHTLY's feed {LEGACY_FEED_URL} is at build {old}, {waited:.0f} min behind cmux NEXT (newest {build})"


def legacy_rerun(gh: GitHub, build: int) -> str:
    """Re-run the earliest failed legacy job of the nightly-next run that built `build` (a nightly
    build is its run id and a two-digit attempt: 4023540480101 is run 40235404801). A job's re-run
    also re-runs the jobs that need it, so the later legacy jobs follow; no other job is touched."""
    run = gh.call("GET", f"/actions/runs/{build // 100}")
    url = run.get("html_url", str(build // 100))
    if not str(run.get("path", "")).endswith("nightly.yml") or run.get("head_branch") != "nightly-next":
        return f"run {url} is not a nightly-next nightly.yml run"
    if run.get("status") in ACTIVE:
        return f"its run {url} is still running"
    failed = {job["name"]: job for job in gh.jobs(run) if job.get("name") in LEGACY_JOBS and job.get("conclusion") in LEGACY_UNPUBLISHED}
    if not failed:
        return f"run {url} has no failed legacy job to re-run"
    if int(run.get("run_attempt") or 1) >= LEGACY_MAX_ATTEMPTS:
        return f"{', '.join(failed)} still failed after {LEGACY_MAX_ATTEMPTS} attempts of {url}"
    first = next(name for name in LEGACY_JOBS if name in failed)
    gh.call("POST", f"/actions/jobs/{failed[first]['id']}/rerun")
    return f"re-ran {first} of {url}"


def read_feeds(urls) -> tuple[dt.datetime | None, list[str]]:
    """The OLDEST newest-item across `urls`, and a note for every feed that failed.

    A feed that errors or carries no dated item is reported rather than guessed
    at, and never makes the others look fresher than the slowest one.
    """
    newest: dt.datetime | None = None
    missing: list[str] = []
    for url in urls:
        try:
            item = read_feed(url)
        except (*TRANSPORT, ValueError) as error:
            missing.append(f"{url}: {error}")
            continue
        if item is None:
            missing.append(f"{url}: no dated item")
            continue
        newest = item if newest is None else min(newest, item)
    return newest, missing


def heal(label: str, guard, errors: list[Exception] | None = None) -> None:
    """Run one starvation guard inside its own boundary.

    No guard may be skipped because another call failed. On 2026-10-26 every
    scheduled run from 01:35Z to 04:52Z hit a 403 on the installation's REST
    budget inside the alarm path and returned before reaching the guards, so
    the feed sat four hours stale while the schedule stayed green.

    Every exception is caught, not just OSError: the guards run before the
    alarm now, so a malformed response (a KeyError or a JSONDecodeError, not
    only a transport error) must not take the alarm down with it.
    """
    try:
        print(f"{label} starvation: {guard()}")
    except Exception as error:  # noqa: BLE001 - a guard never takes the check down
        print(f"::warning::{label} starvation guard skipped: {error!r}")
        if errors is not None:
            errors.append(error)


def sync_issue(gh: GitHub, stage: Stage, body: str, max_lag_hours: float, run_url: str, alarm=None) -> str:
    """One open issue while stale (oldest kept, duplicates closed); closed when not.

    alarm(previous_body) -> (block, text) is feed_alarm for this run: the block goes in the body, and a due
    alarm's text is also commented on an issue that already exists."""
    open_issues = sorted(gh.call("GET", f"/issues?labels={LABEL}&state=open&per_page=100"), key=lambda issue: issue["number"])
    if not stage.stale:
        for issue in open_issues:
            gh.call("POST", f"/issues/{issue['number']}/comments", {"body": f"The nightly-next feed caught up: {run_url}"})
            gh.call("PATCH", f"/issues/{issue['number']}", {"state": "closed"})
        return f"current ({stage.waited_hours:.1f}h waited); closed {len(open_issues)} issue(s)"
    title = f"nightly-next feed: feat-cmux-next pushes waiting more than {max_lag_hours:g}h"
    block, alarm_text = alarm((open_issues[0].get("body") or "") if open_issues else "") if alarm else ("", "")
    if block:
        body = f"{body}\n\n{block}"
    alarmed = "; alarmed the coordinator" if alarm_text else ""
    if not open_issues:
        gh.call("POST", "/issues", {"title": title, "body": body, "labels": [LABEL]})
        return "stale; opened an issue" + alarmed
    keep, *duplicates = open_issues
    gh.call("PATCH", f"/issues/{keep['number']}", {"title": title, "body": body})
    if stage.reason not in (keep.get("body") or ""):
        gh.call("POST", f"/issues/{keep['number']}/comments", {"body": stage.reason})
    if alarm_text:
        gh.call("POST", f"/issues/{keep['number']}/comments", {"body": ALARM_HEAD + alarm_text})
    for issue in duplicates:
        gh.call("POST", f"/issues/{issue['number']}/comments", {"body": f"Duplicate of #{keep['number']}."})
        gh.call("PATCH", f"/issues/{issue['number']}", {"state": "closed"})
    return f"stale; updated #{keep['number']}" + alarmed


def record_unavailable(error: Exception, count: int = 1) -> None:
    """Leave a durable Actions signal when GitHub could not be queried."""
    message = f"GitHub API failure; release health was not assessed: {error}"
    print(f"::error title=nightly-next feed health unavailable::{message}")
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary:
        try:
            with open(summary, "a", encoding="utf-8") as output:
                output.write("## Nightly feed health degraded\n\n")
                output.write(f"GitHub API access failed ({count} failure(s)); this run could not assess release health.\n\n")
                output.write(f"`{error}`\n")
        except OSError as summary_error:
            print(f"::warning::could not write GITHUB_STEP_SUMMARY: {summary_error}")


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--repo", required=True)
    parser.add_argument("--max-lag-hours", type=float, default=0.5)
    parser.add_argument("--feed-url", dest="feed_urls", action="append",
                        help="a cmux NEXT appcast; repeatable, and defaults to both NEXT feeds")
    parser.add_argument("--legacy-feed-url", default=LEGACY_FEED_URL)
    parser.add_argument("--legacy-identity", default="on",
                        help="repository variable NIGHTLY_NEXT_LEGACY_IDENTITY; off stops the legacy jobs, so their feed is not watched")
    parser.add_argument("--train", default="",
                        help="repository variable NIGHTLY_NEXT_TRAIN; only on makes a running train a delivery run")
    parser.add_argument("--run-url", default="this check")
    parser.add_argument("--dry-run", action="store_true", help="read and decide, never write issues")
    args = parser.parse_args(argv)
    token = os.environ.get("GH_TOKEN", "")
    if not token:
        print("GH_TOKEN is required", file=sys.stderr)
        return 2
    newest, missing = read_feeds(args.feed_urls or list(NEXT_FEED_URLS))
    for note in missing:
        print(f"::warning::could not read {note}")
    if newest is None:
        # The alarm needs a timestamp; NEXT recovery can still use tip age.
        print("::warning::no cmux NEXT feed had a dated item")
    gh = GitHub(args.repo, token, args.dry_run)
    now = dt.datetime.now(dt.timezone.utc)

    # Resolve the NEXT published source once, inside whichever boundary asks for it
    # first. Reading them up here instead is what made the 2026-10-26 stall
    # invisible: one 403 on a release lookup raised before any guard ran, and
    # the run still reported success.
    published_sha: str | None = None
    api_errors: list[Exception] = []

    def published() -> str:
        nonlocal published_sha
        if published_sha is None:
            published_sha = published_commit(gh)
        return published_sha

    # Heal first, inside its own boundary so a failure cannot skip the legacy
    # NEXT feed repair or alarm below.
    heal("next", lambda: starvation_dispatch(
        gh, now, feed=newest, published_sha=published(), minutes=NEXT_STARVATION_MINUTES, by_tip_age=True,
        branch="feat-cmux-next", workflow="nightly-next-tick.yml", ref="main", tip_input="sha",
        feed_unknown=bool(missing),
        active_workflows=next_delivery_workflows(args.train),
        carries=lambda run, tip, landed: next_holds_dispatch(gh, run, tip, landed, api_errors),
        started_check=next_started,
        holding=lambda: next_promotion_in_flight(gh, now, api_errors),
        api_errors=api_errors), api_errors)
    # cmux NIGHTLY's feed on its own: its staleness comes from the two feeds, so neither a failed
    # re-run nor an API error elsewhere can turn a stale feed green.
    try:
        if args.legacy_identity == "off":
            legacy_build, legacy = None, "not watched: NIGHTLY_NEXT_LEGACY_IDENTITY is off"
        else:
            legacy_build, legacy = legacy_lag(now, fetch_feed(FEED_URL), fetch_feed(args.legacy_feed_url))
    except (*TRANSPORT, ValueError) as error:
        legacy_build, legacy = None, ""
        print(f"::warning::could not compare cmux NIGHTLY's feed {args.legacy_feed_url} with {FEED_URL}: {error}")
    legacy_stale = legacy_build is not None
    if legacy_stale:
        try:
            legacy = f"{legacy}; {legacy_rerun(gh, legacy_build)}"
        except Exception as error:  # noqa: BLE001 - a failed re-run never hides the stale feed
            legacy = f"{legacy}; the re-run failed: {error!r}"
            if isinstance(error, TRANSPORT):
                api_errors.append(error)
    if legacy:
        print("cmux NIGHTLY feed: " + legacy)

    if newest is None:
        if legacy_stale:
            print(f"::error title=cmux NIGHTLY feed behind::{legacy}")
        if api_errors:
            record_unavailable(api_errors[0], len(api_errors))
            return EXIT_UNAVAILABLE
        return EXIT_STALE if legacy_stale else EXIT_OK
    try:
        published_sha = published()
        oldest = oldest_waiting_push(gh, published_sha, newest)
        stage = assess(
            now, newest,
            pushes=[oldest] if oldest else [],
            nightly=(nightly := gh.runs("nightly.yml", "nightly-next", newest)),
            jobs_of=gh.jobs,
            artifacts=gh.runs("cmux-tui-artifacts.yml", "feat-cmux-next", per_page=1),
            compiles=gh.runs("cmux-next.yml", "feat-cmux-next", per_page=5),
            max_lag_hours=args.max_lag_hours,
            tick_refusal=gh.tick_refusal,
        )
        if stage.stale:
            # Only a stale feed pays for these reads (four listings, at most
            # GATE_RUNS_READ job lists each), and a failed read never hides the alarm.
            try:
                waiting = queued_gate_jobs(now, [(name, gh.queued_runs(name, branch)) for name, branch in GATE_RUNS], gh.jobs)
            except (*TRANSPORT, KeyError, TypeError) as error:
                waiting = []
                print(f"::warning::could not read queued gate jobs: {error}")
                if isinstance(error, TRANSPORT):
                    api_errors.append(error)
            gates = "; ".join(text for _, text in waiting)
            if gates:
                stage = dataclasses.replace(stage, detail=" ".join(filter(None, [f"Waiting for a runner: {gates}.", stage.detail])),
                                            gate_wait=max(waited for waited, _ in waiting))
        print(f"feed newest {newest.isoformat()}, waited {stage.waited_hours:.1f}h: {stage.reason}")
        alarm_stage = stage
        print(sync_issue(gh, stage, issue_body(stage, newest, now, published_sha, args.max_lag_hours, args.run_url), args.max_lag_hours, args.run_url,
                         lambda previous: feed_alarm(gh, now, newest, alarm_stage, nightly, previous)))
    except TRANSPORT as error:  # the next check runs in 10 minutes
        api_errors.append(error)
        record_unavailable(error, len(api_errors))
        if legacy_stale:
            print(f"::error title=cmux NIGHTLY feed behind::{legacy}")
        return EXIT_UNAVAILABLE
    if api_errors:
        record_unavailable(api_errors[0], len(api_errors))
        return EXIT_UNAVAILABLE
    if stage.stale:
        print(f"::error title=nightly-next feed stale::feat-cmux-next pushes have waited {stage.waited_hours:.1f}h "
              f"(limit {args.max_lag_hours:g}h). {' '.join(filter(None, [stage.reason, stage.detail]))}")
        return EXIT_STALE
    if legacy_stale:
        print(f"::error title=cmux NIGHTLY feed behind::{legacy}")
        return EXIT_STALE
    return EXIT_OK


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
