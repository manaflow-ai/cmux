#!/usr/bin/env python3
"""Keep feat-cmux-next work moving to the nightly-next feed.

nightly-next ships feat-cmux-next: a green push is promoted to the
`nightly-next` branch, whose nightly.yml run publishes appcast-arm64.xml. Any
stage can stall: a red Release compile or an unpublished cmux-tui tree stops
promotion, a red nightly stops publication. Lawrence and Leo daily-drive the
feed, so this checks it every five minutes from main (schedule runs only there).

Waiting is measured from the oldest feat-cmux-next push after the published
commit's own push (cmux-next guards runs on every such push), so a quiet spell
never alarms however old the feed is, and a push that landed while the
published build ran still counts. Past --max-lag-hours it keeps ONE open
`nightly-next-feed-stale` issue, updated in place, naming the last published
commit and the stage that is stuck (the body only: no comment per stage change),
and closes the issue once nothing has waited that long.

usage: nightly_next_feed_watch.py --repo OWNER/NAME [--max-lag-hours 4] [--dry-run]
Needs GH_TOKEN with actions: read and issues: write.
"""
from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
import datetime as dt
import email.utils
import json
import os
import re
import sys
import urllib.parse
import urllib.request

_STDLIB_URLOPEN = urllib.request.urlopen
_HTTP_POOL = None


def _http_pool():
    global _HTTP_POOL
    if _HTTP_POOL is None:
        try:
            ci_dir = os.path.dirname(os.path.abspath(__file__))
            if ci_dir not in sys.path:
                sys.path.insert(0, ci_dir)
            import deadline_http  # noqa: PLC0415
            _HTTP_POOL = deadline_http.ConnectionPool(max_per_host=4)
        except ImportError:
            return None
    return _HTTP_POOL

FEED_URL = "https://files-next.cmux.com/nightly-next/appcast-arm64.xml"  # the one feed, cmux NIGHTLY (hq#7156)
CLASSIC_FEED_URL = "https://files.cmux.com/nightly/appcast-arm64.xml"
# The compatibility appcast is the feed installed cmux NIGHTLY clients poll.
# It is written only by the legacy-identity jobs, so a queued or failed signer
# can leave cmux NEXT current while the app users actually run stays stale.
LEGACY_FEED_URL = "https://files-next.cmux.com/nightly-next/appcast-arm64.xml"
LEGACY_JOBS = ("legacy-identity-target", "sign-nightly-identity-legacy",
               "verify-nightly-identity-legacy", "publish-nightly-identity-legacy",
               "nightly-identity-legacy-published")
LEGACY_MAX_LAG_MINUTES = 15.0
LEGACY_MAX_ATTEMPTS = 3
LEGACY_UNPUBLISHED = ("failure", "timed_out", "cancelled")
LABEL = "nightly-next-feed-stale"
PUSH_WORKFLOW = "cmux-next-guards.yml"  # every feat-cmux-next push, no path filter
RELEASE_COMPILE_JOB = "cmux-next Release compile (Xcode 26)"
PUBLISHED_MARKER = re.compile(r"<!--\s*cmux-published-sha:\s*([0-9a-f]{40})\s*-->", re.IGNORECASE)


@dataclass(frozen=True)
class Stage:
    """What the watcher found; `reason` is the issue line that names the stuck stage."""
    stale: bool
    waited_hours: float
    since: dt.datetime | None
    reason: str


def parse_time(value: str) -> dt.datetime:
    return dt.datetime.fromisoformat(value.replace("Z", "+00:00"))


def newest_item(feed_xml: str) -> dt.datetime | None:
    dates = [email.utils.parsedate_to_datetime(m) for m in re.findall(r"<pubDate>([^<]+)</pubDate>", feed_xml)]
    return max(dates) if dates else None


def failed_steps(jobs: list[dict]) -> str:
    out = []
    for job in jobs:
        if job.get("conclusion") not in ("failure", "timed_out"):
            continue
        steps = [step["name"] for step in job.get("steps") or [] if step.get("conclusion") == "failure"]
        out.append(f"{job['name']} (step: {', '.join(steps)})" if steps else job["name"])
    return "; ".join(out) or "no failed job recorded"


def assess(now: dt.datetime, newest: dt.datetime, pushes: list[dict], nightly: list[dict],
           jobs_of, artifacts: list[dict], compiles: list[dict], max_lag_hours: float) -> Stage:
    """pushes: the waiting feat-cmux-next push runs (only the oldest matters); nightly: nightly-next push runs since
    `newest` (newest first); artifacts / compiles: the latest feat-cmux-next cmux-tui artifacts
    and cmux-next push runs (newest first); jobs_of(run) lists a run's jobs."""
    if not pushes:
        return Stage(False, 0.0, None, "No feat-cmux-next push since the feed's newest item.")
    since = min(parse_time(run["created_at"]) for run in pushes)
    waited = (now - since).total_seconds() / 3600
    # The newest nightly-next run that is building or decided: a newer build supersedes an older failure.
    latest = next((run for run in nightly if run.get("status") != "completed" or run.get("conclusion") in ("success", "failure", "timed_out")), None)
    if latest and latest.get("status") != "completed":
        reason = f"nightly-next run {latest['html_url']} on {latest['head_sha'][:12]} is still building."
    elif latest and latest.get("conclusion") == "success":
        reason = f"nightly-next run {latest['html_url']} on {latest['head_sha'][:12]} passed but did not publish (debounced or skipped publication)."
    elif latest:
        reason = f"nightly-next run {latest['html_url']} on {latest['head_sha'][:12]} failed: {failed_steps(jobs_of(latest))}."
    else:
        reason = "Nothing was promoted to nightly-next since the feed's newest item."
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
    return Stage(waited > max_lag_hours, waited, since, reason)


def issue_body(stage: Stage, newest: dt.datetime, now: dt.datetime, published_sha: str, max_lag_hours: float, run_url: str) -> str:
    feed_hours = (now - newest).total_seconds() / 3600
    return "\n\n".join([
        f"feat-cmux-next pushes have waited {stage.waited_hours:.1f} hours (limit {max_lag_hours:g}h) for the nightly-next feed, "
        f"since {stage.since.isoformat(timespec='minutes') if stage.since else '?'}. The feed's newest item is {feed_hours:.1f} hours old "
        f"({newest.isoformat(timespec='minutes')}). Installed nightly-next apps report \"Up to Date\".",
        f"Last published commit: {published_sha or '(unknown)'}.",
        stage.reason,
        f"Checked by {run_url}. This issue is updated in place every 30 minutes, gets a comment when the stuck stage changes, and closes when the feed catches up.",
    ])


def stamp(when: dt.datetime) -> str:
    return when.astimezone(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


class GitHub:
    def __init__(self, repo: str, token: str, dry_run: bool):
        self.base = f"https://api.github.com/repos/{repo}"
        self.token = token
        self.dry_run = dry_run

    def call(self, method: str, path: str, body: dict | None = None):
        if self.dry_run and method != "GET":
            print(f"dry run: {method} {path} {json.dumps(body)[:200] if body else ''}")
            return {}
        request = urllib.request.Request(
            self.base + path, method=method, data=json.dumps(body).encode() if body is not None else None,
            headers={"Authorization": f"Bearer {self.token}", "Accept": "application/vnd.github+json",
                     "X-GitHub-Api-Version": "2022-11-28"})
        # user-agent: GitHub's API, no CDN
        opener = urllib.request.urlopen
        pool = _http_pool() if opener is _STDLIB_URLOPEN else None
        if pool is not None:
            _, data, _ = pool.request(request, 30, raise_errors=True)
        else:
            with opener(request, timeout=30) as response:
                data = response.read()
        return json.loads(data) if data else None

    def runs_page(self, workflow: str, branch: str, created: str | None = None, per_page: int = 100, page: int = 1, **extra) -> dict:
        query = {"branch": branch, "event": "push", "per_page": per_page, "page": page, **extra}
        if created:
            query["created"] = created
        return self.call("GET", f"/actions/workflows/{workflow}/runs?{urllib.parse.urlencode(query)}")

    def runs(self, workflow: str, branch: str, created_since: dt.datetime | None = None, per_page: int = 100):
        return self.runs_page(workflow, branch, ">=" + stamp(created_since) if created_since else None, per_page)["workflow_runs"]

    def jobs(self, run: dict) -> list[dict]:
        return self.call("GET", f"/actions/runs/{run['id']}/jobs?filter=latest&per_page=100")["jobs"]

    def workflow_runs(self, workflow: str, branch: str | None = None) -> list[dict]:
        query = {"per_page": 100, "page": 1}
        if branch:
            query["branch"] = branch
        first = self.call("GET", f"/actions/workflows/{workflow}/runs?{urllib.parse.urlencode(query)}")
        batch = list(first["workflow_runs"])
        if len(batch) < 100:
            return batch
        total_count = first.get("total_count")
        max_page = min(10, (int(total_count) + 99) // 100) if isinstance(total_count, int) and total_count > 0 else 10
        if max_page <= 1:
            return batch

        def fetch_page(page: int) -> list[dict]:
            q = {"per_page": 100, "page": page}
            if branch:
                q["branch"] = branch
            return list(self.call("GET", f"/actions/workflows/{workflow}/runs?{urllib.parse.urlencode(q)}")["workflow_runs"])

        pages = list(range(2, max_page + 1))
        with ThreadPoolExecutor(max_workers=min(6, len(pages))) as pool:
            rest = list(pool.map(fetch_page, pages))
        runs = batch
        for page_runs in rest:
            runs.extend(page_runs)
            if len(page_runs) < 100:
                break
        return runs

    def ref_sha(self, branch: str) -> str:
        return self.call("GET", f"/git/ref/heads/{branch}")["object"]["sha"]

    def dispatch(self, workflow: str, ref: str, inputs: dict[str, str] | None = None) -> None:
        self.call("POST", f"/actions/workflows/{workflow}/dispatches", {"ref": ref, "inputs": inputs or {}})


ACTIVE = {"queued", "requested", "waiting", "pending", "in_progress"}


def is_active_delivery_run(workflow: str, branch: str | None, run: dict) -> bool:
    if run.get("status") not in ACTIVE:
        return False
    # nightly.yml's 17 */6 schedule is a cache seed, not a publication. Do
    # not let a long cache warm suppress the 25-minute classic starvation
    # dispatch. The 08:47 catch-up schedule publishes and remains a blocker.
    if workflow == "nightly.yml" and branch == "main" and run.get("event") == "schedule":
        title = run.get("display_title", "")
        if "17 */6" in title:
            return False
        if "47 8" in title:
            return True
        # An older run without the schedule marker is conservatively treated
        # as active publication. This avoids ever dispatching a duplicate
        # while the marker rolls out; the next run carries an explicit name.
        return True
    return True


def published_commit_for_release(gh: GitHub, tag: str) -> str:
    try:
        body = gh.call("GET", f"/releases/tags/{tag}").get("body") or ""
    except OSError:
        return ""
    match = PUBLISHED_MARKER.search(body)
    return match.group(1).lower() if match else ""


def starvation_dispatch(gh: GitHub, now: dt.datetime, *, feed: dt.datetime | None,
                        published_sha: str, branch: str, workflow: str,
                        ref: str, inputs: dict[str, str] | None = None,
                        active_workflows: list[tuple[str, str | None]] | None = None,
                        minutes: float = 25.0, tip_sha: str | None = None) -> str:
    """Start one current-tip tick after 25 minutes of no publication.

    GitHub concurrency is deliberately not used as the starvation guard: a
    newer run may queue behind an active one, but it never cancels that run.
    The guard dispatches only when the branch moved past the published marker
    and no promotion request is active. A nightly for an older commit does not
    block the newest candidate.
    """
    if feed is None or (now - feed).total_seconds() < minutes * 60:
        return "fresh"
    tip = tip_sha if tip_sha is not None else gh.ref_sha(branch)
    if not tip or tip == published_sha:
        return "unchanged"
    # A nightly that is already building the candidate is the only build that
    # suppresses this recovery.  Older nightlies are allowed to finish while
    # the newest tree-ready commit builds beside them: a newer tip never
    # cancels or waits behind an older nightly.  Promotion/tick runs remain a
    # blocker because dispatching another request would only create a stale
    # queued request that can evict the current one.
    def blocks_candidate(name: str, run_branch: str | None, run: dict) -> bool:
        if not is_active_delivery_run(name, run_branch, run):
            return False
        if name == "nightly.yml" and run_branch == "nightly-next":
            run_sha = run.get("head_sha")
            return not run_sha or run_sha == tip
        if name == "nightly.yml" and run_branch == "main" and workflow != name:
            # Main's nightly workflow also owns the promotion job. Only its
            # explicitly named promotion dispatch blocks a new NEXT request; an
            # ordinary main build is unrelated to the NEXT feed. Classic's own
            # guard (workflow == nightly.yml) still waits for every publishing run.
            title = run.get("display_title") or run.get("name") or ""
            return run.get("event") == "workflow_dispatch" and "Promote nightly-next to" in title
        return True

    workflows = active_workflows or [(workflow, branch)]
    if len(workflows) > 1:
        with ThreadPoolExecutor(max_workers=min(4, len(workflows))) as pool:
            wf_runs = list(pool.map(lambda wb: gh.workflow_runs(wb[0], wb[1]), workflows))
    else:
        wf_runs = [gh.workflow_runs(workflows[0][0], workflows[0][1])]
    active = [run for (name, run_branch), runs in zip(workflows, wf_runs)
              for run in runs
              if blocks_candidate(name, run_branch, run)]
    if active:
        return f"running {active[0].get('html_url', active[0].get('id', '?'))}"
    gh.dispatch(workflow, ref, inputs)
    return f"dispatched {workflow} for {tip}"


def published_commit(gh: GitHub) -> str:
    try:
        body = gh.call("GET", "/releases/tags/nightly-next").get("body") or ""
    except Exception:  # noqa: BLE001 - the issue only loses one line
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
    opener = urllib.request.urlopen
    pool = _http_pool() if opener is _STDLIB_URLOPEN else None
    if pool is not None:
        _, data, _ = pool.request(request, 30, follow_redirects=True, raise_errors=True)
        return data.decode("utf-8", "replace")
    with opener(request, timeout=30) as response:
        return response.read().decode("utf-8", "replace")


def read_feed(url: str) -> dt.datetime | None:
    return newest_item(fetch_feed(url))


def nightly_builds(feed_xml: str) -> list[tuple[int, dt.datetime]]:
    """Return explicitly tagged cmux NEXT Nightly builds and their publication times."""
    builds: list[tuple[int, dt.datetime]] = []
    for item in re.findall(r"<item>.*?</item>", feed_xml, re.DOTALL):
        channel = re.search(r"<sparkle:channel>([^<]*)</sparkle:channel>", item)
        version = re.search(r"<sparkle:version>\s*(\d+)\s*</sparkle:version>", item)
        date = re.search(r"<pubDate>([^<]+)</pubDate>", item)
        if not (channel and channel.group(1) == "cmux-next" and version and date):
            continue
        try:
            published = email.utils.parsedate_to_datetime(date.group(1))
            if published.tzinfo is None:
                published = published.replace(tzinfo=dt.timezone.utc)
            else:
                published = published.astimezone(dt.timezone.utc)
            builds.append((int(version.group(1)), published))
        except (TypeError, ValueError):
            continue
    return builds


def legacy_lag(now: dt.datetime, next_xml: str, legacy_xml: str,
               max_lag_minutes: float = LEGACY_MAX_LAG_MINUTES) -> tuple[int | None, str]:
    """Return the newest missing build when the compatibility feed is stale."""
    legacy = nightly_builds(legacy_xml)
    old, old_published = max(legacy, default=(0, None))
    missing = sorted(build for build in nightly_builds(next_xml) if build[0] > old)
    if not missing:
        return None, f"current at build {old}"
    since = min(published for _, published in missing)
    # If NEXT compacted away the oldest missing item, keep the wait anchored to
    # the compatibility feed's last publication instead of restarting it.
    next_builds = {build for build, _ in nightly_builds(next_xml)}
    if old_published is not None and not any(build <= old for build in next_builds):
        since = min(since, old_published)
    waited = (now - since).total_seconds() / 60
    # Retry from the oldest missing run. The newest run may still be active
    # while an older failed signer is the one that actually stranded the feed.
    retry_build = missing[0][0]
    if waited <= max_lag_minutes:
        return None, f"build {retry_build} is {waited:.0f} min behind; the legacy jobs have {max_lag_minutes:g}"
    return retry_build, (f"cmux NIGHTLY's feed {LEGACY_FEED_URL} is at build {old}, {waited:.0f} min behind "
                         f"cmux NEXT (retry begins at {retry_build})")


def legacy_rerun(gh: GitHub, build: int) -> str:
    """Re-run the earliest failed legacy job for the run that produced ``build``."""
    run = gh.call("GET", f"/actions/runs/{build // 100}") or {}
    url = run.get("html_url", str(build // 100))
    if not str(run.get("path", "")).endswith("nightly.yml") or run.get("head_branch") != "nightly-next":
        return f"run {url} is not a nightly-next nightly.yml run"
    if run.get("status") in ACTIVE:
        return f"its run {url} is still running"
    def unpublished(job: dict) -> bool:
        if job.get("conclusion") in LEGACY_UNPUBLISHED:
            return True
        # These legacy jobs use continue-on-error, so GitHub can report a
        # successful job even when an internal step failed. The final sentinel
        # is the non-optional signal that the compatibility feed did not catch up.
        return any(step.get("conclusion") in LEGACY_UNPUBLISHED
                   for step in job.get("steps") or [])

    failed = {job["name"]: job for job in gh.jobs(run)
              if job.get("name") in LEGACY_JOBS and unpublished(job)}
    if not failed:
        return f"run {url} has no failed legacy job to re-run"
    if int(run.get("run_attempt") or 1) >= LEGACY_MAX_ATTEMPTS:
        return f"{', '.join(failed)} still failed after {LEGACY_MAX_ATTEMPTS} attempts of {url}"
    first = next(name for name in LEGACY_JOBS if name in failed)
    gh.call("POST", f"/actions/jobs/{failed[first]['id']}/rerun")
    return f"re-ran {first} of {url}"


def sync_issue(gh: GitHub, stage: Stage, body: str, max_lag_hours: float, run_url: str) -> str:
    """One open issue while stale (oldest kept, duplicates closed); closed when not."""
    open_issues = sorted(gh.call("GET", f"/issues?labels={LABEL}&state=open&per_page=100"), key=lambda issue: issue["number"])
    if not stage.stale:
        for issue in open_issues:
            gh.call("POST", f"/issues/{issue['number']}/comments", {"body": f"The nightly-next feed caught up: {run_url}"})
            gh.call("PATCH", f"/issues/{issue['number']}", {"state": "closed"})
        return f"current ({stage.waited_hours:.1f}h waited); closed {len(open_issues)} issue(s)"
    title = f"nightly-next feed: feat-cmux-next pushes waiting more than {max_lag_hours:g}h"
    if not open_issues:
        gh.call("POST", "/issues", {"title": title, "body": body, "labels": [LABEL]})
        return "stale; opened an issue"
    keep, *duplicates = open_issues
    # The body carries the stage, updated in place; no comment per stage change. A red nightly starts an automated
    # fixer (hq base_red_now), and a person hears only an FYI, so these comments were noise on the issue (#73737).
    gh.call("PATCH", f"/issues/{keep['number']}", {"title": title, "body": body})
    for issue in duplicates:
        gh.call("POST", f"/issues/{issue['number']}/comments", {"body": f"Duplicate of #{keep['number']}."})
        gh.call("PATCH", f"/issues/{issue['number']}", {"state": "closed"})
    return f"stale; updated #{keep['number']}"


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--repo", required=True)
    parser.add_argument("--max-lag-hours", type=float, default=4.0)
    parser.add_argument("--feed-url", default=FEED_URL)
    parser.add_argument("--classic-feed-url", default=CLASSIC_FEED_URL)
    parser.add_argument("--legacy-feed-url", default=LEGACY_FEED_URL)
    parser.add_argument("--legacy-identity", default="on",
                        help="set to off when NIGHTLY_NEXT_LEGACY_IDENTITY is off")
    parser.add_argument("--run-url", default="this check")
    parser.add_argument("--dry-run", action="store_true", help="read and decide, never write issues")
    args = parser.parse_args(argv)
    token = os.environ.get("GH_TOKEN", "")
    if not token:
        print("GH_TOKEN is required", file=sys.stderr)
        return 2
    try:
        next_xml = fetch_feed(args.feed_url)
        newest = newest_item(next_xml)
    except OSError as error:
        print(f"::warning::could not read {args.feed_url}: {error}")
        return 0
    if newest is None:
        print(f"::warning::{args.feed_url} has no dated item")
        return 0
    gh = GitHub(args.repo, token, args.dry_run)
    now = dt.datetime.now(dt.timezone.utc)
    legacy_build: int | None = None
    legacy_message = ""
    if args.legacy_identity == "off":
        legacy_message = "not watched: NIGHTLY_NEXT_LEGACY_IDENTITY is off"
    else:
        try:
            legacy_xml = next_xml if args.legacy_feed_url == args.feed_url else fetch_feed(args.legacy_feed_url)
            legacy_build, legacy_message = legacy_lag(now, next_xml, legacy_xml)
        except OSError as error:
            legacy_message = f"could not compare cmux NIGHTLY's feed {args.legacy_feed_url}: {error}"
            print(f"::warning::{legacy_message}")
    if legacy_build is not None:
        try:
            legacy_message += "; " + legacy_rerun(gh, legacy_build)
        except Exception as error:  # noqa: BLE001 - a failed re-run never hides feed staleness
            legacy_message += f"; the re-run failed: {error!r}"
    if legacy_message:
        print("cmux NIGHTLY feed: " + legacy_message)
    stage: Stage | None = None
    try:
        def _read_classic_feed() -> dt.datetime | None:
            try:
                return read_feed(args.classic_feed_url)
            except OSError as error:
                print(f"::warning::could not read classic feed {args.classic_feed_url}: {error}")
                return None

        with ThreadPoolExecutor(max_workers=6) as pool:
            f_pub = pool.submit(published_commit, gh)
            f_classic_feed = pool.submit(_read_classic_feed)
            f_nightly = pool.submit(gh.runs, "nightly.yml", "nightly-next", newest)
            f_artifacts = pool.submit(gh.runs, "cmux-tui-artifacts.yml", "feat-cmux-next", None, 1)
            f_compiles = pool.submit(gh.runs, "cmux-next.yml", "feat-cmux-next", None, 5)
            f_classic_sha = pool.submit(published_commit_for_release, gh, "nightly")
            f_feat_tip = pool.submit(gh.ref_sha, "feat-cmux-next")
            published_sha = f_pub.result()
            f_oldest = pool.submit(oldest_waiting_push, gh, published_sha, newest)
            classic_newest = f_classic_feed.result()
            oldest = f_oldest.result()
            nightly_runs = f_nightly.result()
            artifact_runs = f_artifacts.result()
            compile_runs = f_compiles.result()
        stage = assess(
            now, newest,
            pushes=[oldest] if oldest else [],
            nightly=nightly_runs,
            jobs_of=gh.jobs,
            artifacts=artifact_runs,
            compiles=compile_runs,
            max_lag_hours=args.max_lag_hours,
        )
        print(f"feed newest {newest.isoformat()}, waited {stage.waited_hours:.1f}h: {stage.reason}")
        if stage.stale:
            print(f"::warning title=nightly-next feed stale::{stage.reason}")
        print(sync_issue(gh, stage, issue_body(stage, newest, now, published_sha, args.max_lag_hours, args.run_url), args.max_lag_hours, args.run_url))
        # Explicit coalescing/starvation guards. A running build is never
        # cancelled; each guard reads the branch tip when it dispatches. The
        # tick's request job performs the shared cmux-next/tui-tree check and
        # skips a stale or not-yet-ready candidate before promoting it.
        feat_tip = f_feat_tip.result()
        classic_sha = f_classic_sha.result()
        with ThreadPoolExecutor(max_workers=2) as pool:
            f_next_starve = pool.submit(
                starvation_dispatch,
                gh, now, feed=newest, published_sha=published_sha,
                branch="feat-cmux-next", workflow="nightly-next-tick.yml", ref="main",
                inputs={"sha": feat_tip}, tip_sha=feat_tip,
                active_workflows=[("nightly-next-tick.yml", "main"), ("nightly-next-train.yml", "feat-cmux-next"),
                                  ("nightly.yml", "nightly-next"), ("nightly.yml", "main")],
            )
            f_classic_starve = pool.submit(
                starvation_dispatch,
                gh, now, feed=classic_newest, published_sha=classic_sha,
                branch="main", workflow="nightly.yml", ref="main",
                inputs={"force": "false"},
            )
            print("next starvation: " + f_next_starve.result())
            print("classic starvation: " + f_classic_starve.result())
    except OSError as error:  # urllib.error.URLError and HTTPError; the next check runs in 30 minutes
        print(f"::warning::GitHub API error, skipped this check: {error}")
    if legacy_build is not None:
        print(f"::error title=cmux NIGHTLY feed behind::{legacy_message}")
        return 1
    return 1 if stage is not None and stage.stale else 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
