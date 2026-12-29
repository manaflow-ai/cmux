#!/usr/bin/env python3
"""Base-red skip: a pull request job that is red on the base branch right now is not run again on the pull request.

Leo, 2026-11-23 21:10Z: "we're drowning in our own workflow". On 2026-11-23 11:12-23:12Z (controller timing feed)
two PR jobs were red on every base push run that decided them, and their PR runs were red too, so a PR run told
nobody anything gh-merge-green does not already excuse (scripts/ci/base_red_excuse.py: a red the base shares is no
PR's red):
- tooling-tests: base 23 red and 0 green, PR 15 of 326 green, 110 runner-h a day;
- the Cloud journey (PR CLI on staging): 7 of 101 green on PRs while journey-staging was red, 77 runner-h a day.
CmuxMobileKit tests (base 21 of 21 red, PR 0 of 258 green) is not skipped: Leo wants every pull request to get a
proper run of it (his words of 2026-11-22 in cmux-next-ios-kit.yml).

A pre-job the PR job already waits on (or a one-step job) runs `decide`. It reads the newest base push runs of the
job's workflow on the base branch, newest first, and takes that job's newest decided verdict (success or failure;
skipped, cancelled and unfinished runs are passed over, at most --runs runs, none created over --max-age-hours
ago: a red no base push has re-judged in that long, say a workflow whose paths the fixing push did not touch,
runs the job again; base push runs skip the job often (cmux-next.yml's cargo tier: 462 of 548 on 2026-11-25, so
12 runs held no verdict about 14% of the time), and the caller sets --runs past that). When it is a failure the PR job is
skipped, and the annotation names the base run that is red. A green, a missing verdict, or any read that fails or
runs past the deadline runs the job: the skip fails open.

`--events push,workflow_dispatch --dispatch-title PREFIX` also reads the base's dispatched runs whose title starts
with PREFIX (one page of 100, each event keeping its own --runs): cmux-next.yml's generated files job is judged on
the base only by the `cmux-next base tier` dispatch (cmux-next-base-tier-kick.yml); its push runs skip it.

What runs anyway:
- a pull request labeled full-ci (a PR that fixes the base red proves it there, or merges and the next base push
  run proves it);
- AUDIT_PERCENT (default 10) of skips, seeded by the run id and attempt, so a PR that adds its own red to a job
  already red on the base is still seen on some runs (detector);
- every push, dispatch and schedule run: only pull_request runs are skipped.
`vars.CI_SKIP_WHILE_BASE_RED == '0'` turns the skip off everywhere (the workflows read it as
format('{0}', vars.CI_SKIP_WHILE_BASE_RED) != '0', docs/handbook unset-var-reads-as-zero).

The miss: a PR that adds a new red inside a job already red on the base merges. The next base push run of that job
is red where it was red already; base-red-watch bisects its new failing tests over the covered pushes.

One writer per shared answer (Leo, 2026-11-28: "> scheduled job hit GitHub's shared rate limit"): a decide read
about 7 GITHUB_TOKEN calls on every PR run (one runs list, about 6 jobs reads; the 2026-11-28 14:57Z gh-call log),
the same answer each time. So the base push run that decides a job saves it once: `record` writes
{workflow, job, red, url, created_at} when the job's result is success or failure, and the workflow saves that file to
the Actions cache under `base-red-v1-<workflow>-<job>-<run id>-<attempt>`. A PR run restores the newest entry
(actions/cache/restore restore-keys, the cache service, no REST call) and passes it as `--cached FILE`: a verdict
for this workflow and job written within --cached-max-age-hours (default 2, never past --max-age-hours) is used with
no API read. A missing, stale, foreign or unparseable file reads the API as before, so the cache only ever saves
calls: the audit, full-ci and CI_SKIP_WHILE_BASE_RED apply to a cached verdict as to a read one.

A workflow with several such jobs runs `decide-many` once, in one pre-job, and each job checks its own name in the
`red_jobs` list it prints (one list read and at most --runs jobs reads in all).

usage:
  base_red_skip.py decide-many --workflow FILE --job NAME [--job NAME ...] [same options] -> `red_jobs=["NAME",...]`
  base_red_skip.py decide --workflow FILE --job NAME [--base feat-cmux-next] [--events push] [--dispatch-title PREFIX] [--runs 6]
      [--max-age-hours 12]
      [--audit-percent 10] -> `base_red=true|false` and `base_run=<url>` lines on stdout (for $GITHUB_OUTPUT)
Environment: GITHUB_REPOSITORY, GH_TOKEN (actions: read), GH_TOKEN_FALLBACK (optional, actions: read: read with it
once GH_TOKEN is refused with a 401, 403 or 429), GITHUB_RUN_ID, GITHUB_RUN_ATTEMPT, GITHUB_EVENT_NAME.
"""
from __future__ import annotations

import argparse
import concurrent.futures
import datetime as dt
import hashlib
import http.client
import json
import os
import sys
import threading
import time
import urllib.parse
import urllib.request

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import deadline_http  # noqa: E402

_ORIG_DEADLINE_REQUEST = deadline_http.request
_HTTP_POOL = deadline_http.ConnectionPool(max_per_host=8)

API = os.environ.get("GITHUB_API_URL", "https://api.github.com")
# The whole read set (one list, then at most --runs jobs reads) ends by DEADLINE_S; each read try by READ_S of it, so
# one slow answer is tried again instead of eating the budget. 2026-11-25 from 12Z GitHub answered slowly, and with
# one 40 s budget for up to 13 reads and no retry, decide-many failed open on PRs whose base was red (~2.0k PR
# minutes of cargo that day). The cmux-next.yml step that runs it allows 3 minutes.
DEADLINE_S = 90.0
READ_S = 20.0
READ_TRIES = 3
RETRY_STATUSES = frozenset({429, 500, 502, 503, 504})
DECIDED = {"success": False, "failure": True}


class Refused(RuntimeError):
    """A 401, 403 or 429: this token is bad, out of quota or without the right; another token may still be let in.

    401 is here since 2026-12-09: cmux#78558's pull request run (48386417719) sent secrets.BASE_RED_READ_TOKEN as
    GH_TOKEN, GitHub answered 401 (a revoked or expired token), and the read gave up without trying github.token,
    which pr-pipeline.yml passes as GH_TOKEN_FALLBACK for exactly this."""


def get_json(path: str, token: str, deadline: deadline_http.Deadline, sleep=time.sleep):
    """GET PATH as JSON: a timeout, a dropped connection or a 5xx is tried again (READ_TRIES tries, each at
    most READ_S, all inside DEADLINE); a 401, 403 or 429 raises Refused at once, so token_reader moves to the next token
    instead of spending the deadline on a spent quota; any other status, or the last try's failure, raises."""
    req = urllib.request.Request(f"{API}{path}", headers={
        "Accept": "application/vnd.github+json",
        "Authorization": f"Bearer {token}",
        "X-GitHub-Api-Version": "2022-11-28",
    })
    last = ""
    for attempt in range(READ_TRIES):
        left = deadline.at - deadline.clock()
        if left <= 0:
            break
        if attempt:
            pause = min(2.0 ** attempt, left / 2)
            sleep(pause)
            left -= pause
        try:
            call_deadline = deadline_http.Deadline(min(READ_S, left), clock=deadline.clock)
            if deadline_http.request is _ORIG_DEADLINE_REQUEST:
                status, body, headers = _HTTP_POOL.request(req, deadline=call_deadline)
            else:
                status, body, headers = deadline_http.request(req, deadline=call_deadline)
        except (OSError, http.client.HTTPException) as err:  # RequestTimeout and URLError are OSErrors
            last = f"{type(err).__name__}: {err}"
            continue
        if status in (401, 403, 429):
            from github_refusal import refusal  # noqa: PLC0415 - only a refusal needs it
            raise Refused(f"GET {path}: HTTP {status} ({refusal(body, headers)})")
        if status in RETRY_STATUSES:
            last = f"HTTP {status}"
            continue
        if status != 200:
            raise RuntimeError(f"GET {path}: HTTP {status}")
        return json.loads(body)
    raise RuntimeError(f"GET {path}: {last or 'no time left'} (after {READ_TRIES} tries or the {deadline.seconds:g} s deadline)")


def token_reader(tokens: list[str], deadline: deadline_http.Deadline, get=get_json):
    """A read that moves to the next token when one is refused (401/403/429), and keeps it for the reads after.

    The workflow's GITHUB_TOKEN shares one hourly quota with every job of the repository: on 2026-11-24 18-19Z it
    answered 403 to 4 of 6 generated-files decides, so each ran the 20-60 min job the base already had red. The
    jobs pass a GitHub App token as GH_TOKEN_FALLBACK, which has its own quota."""
    state = {"at": 0}
    lock = threading.Lock()

    def read(path: str):
        errors = []
        while True:
            with lock:
                idx = state["at"]
            if idx >= len(tokens):
                break
            try:
                return get(path, tokens[idx], deadline)
            except Refused as err:
                errors.append(str(err))
                with lock:
                    if state["at"] == idx:
                        state["at"] += 1
        raise RuntimeError("; ".join(errors) or "no token to read the base with")
    return read


def tokens_of(env) -> list[str]:
    """GH_TOKEN (or GITHUB_TOKEN), then GH_TOKEN_FALLBACK when set: the order token_reader tries them in."""
    tokens = [t for t in (env.get("GH_TOKEN") or env.get("GITHUB_TOKEN") or "", env.get("GH_TOKEN_FALLBACK") or "")
              if t]
    return list(dict.fromkeys(tokens)) or [""]


def base_verdicts(repo: str, workflow: str, jobs: list[str], base: str, runs: int, read, max_age_hours: float = 12.0,
                  now: dt.datetime | None = None, events: tuple[str, ...] = ("push",),
                  dispatch_title: str = "") -> dict[str, tuple[bool, str]]:
    """{job: (red, url)} for each of JOBS with a decided verdict on BASE's newest EVENTS runs of WORKFLOW.

    One list read per event, then one jobs read per run until every job has its newest decided verdict, so a
    workflow's pre-job decides all of its jobs for the price one job cost (row 12 of hq RFD 0148: a breaker per job,
    not per workflow)."""
    now = now or dt.datetime.now(dt.timezone.utc)

    def list_event(event: str) -> list[dict]:
        titled = event == "workflow_dispatch" and bool(dispatch_title)
        # A titled list reads one page of 100 (about 12 h of cmux-next.yml dispatches, 2026-11-24) and keeps --runs.
        query = urllib.parse.urlencode({"branch": base, "event": event, "status": "completed",
                                        "per_page": 100 if titled else min(runs, 100)})
        listed = read(f"/repos/{repo}/actions/workflows/{urllib.parse.quote(workflow)}/runs?{query}")
        out = []
        for run in listed.get("workflow_runs") or []:
            # cmux-next.yml's dispatches are mostly DEV daily runs without the job; only the base tier judges it.
            if titled and not (run.get("display_title") or "").startswith(dispatch_title):
                continue
            out.append(run)
            if len(out) >= runs:
                break
        return out

    listed_runs = []
    if len(events) > 1:
        with concurrent.futures.ThreadPoolExecutor(max_workers=len(events)) as executor:
            for batch in executor.map(list_event, events):
                listed_runs.extend(batch)
    else:
        for event in events:
            listed_runs.extend(list_event(event))
    # Newest first across the events (ISO timestamps sort as text); one event keeps GitHub's own order. Each event
    # keeps its own --runs: base pushes come every few minutes, and a shared cap would leave out the slower dispatch.
    if len(events) > 1:
        listed_runs.sort(key=lambda run: run.get("created_at") or "", reverse=True)
    want = set(jobs)
    found: dict[str, tuple[bool, str]] = {}
    for run in listed_runs:
        if not want - set(found):
            break
        created = run.get("created_at") or ""
        try:
            age_h = (now - dt.datetime.strptime(created, "%Y-%m-%dT%H:%M:%SZ").replace(
                tzinfo=dt.timezone.utc)).total_seconds() / 3600
        except ValueError:
            break  # no readable age: no verdict past here to skip on
        if age_h > max_age_hours:
            break
        try:
            listed_jobs = read(f"/repos/{repo}/actions/runs/{run['id']}/jobs?filter=latest&per_page=100")
        except Exception:
            # A slow GitHub ends the walk, not the verdicts already read: a red found on a newer run still skips.
            if found:
                break
            raise
        for item in listed_jobs.get("jobs") or []:
            name = item.get("name")
            if name in want and name not in found and item.get("conclusion") in DECIDED:
                found[name] = (DECIDED[item["conclusion"]], item.get("html_url") or run.get("html_url", ""))
    return found


def base_verdict(repo: str, workflow: str, job: str, base: str, runs: int, read, max_age_hours: float = 12.0,
                 now: dt.datetime | None = None, events: tuple[str, ...] = ("push",),
                 dispatch_title: str = "") -> tuple[bool | None, str]:
    """(red, run url) of JOB's newest decided verdict on BASE's EVENTS runs of WORKFLOW; (None, '') when none is."""
    return base_verdicts(repo, workflow, [job], base, runs, read, max_age_hours, now, events,
                         dispatch_title).get(job, (None, ""))


def events_of(args) -> tuple[str, ...]:
    return tuple(e.strip() for e in (getattr(args, "events", None) or "push").split(",") if e.strip()) or ("push",)


def audited(percent: int, run_id: str, attempt: str, job: str) -> bool:
    if percent <= 0:
        return False
    seed = hashlib.sha256(f"{run_id}:{attempt}:{job}".encode()).digest()
    return int.from_bytes(seed[:4], "big") % 100 < percent


CACHED_MAX_AGE_H = 2.0


def parse_time(text: str) -> dt.datetime:
    return dt.datetime.fromisoformat(text.replace("Z", "+00:00"))


def cached_verdicts(paths, workflow: str, jobs, max_age_hours: float, now: dt.datetime | None = None,
                    cached_max_age_hours: float = CACHED_MAX_AGE_H) -> dict[str, tuple[bool, str]]:
    """{job: (red, url)} from the `record` files in PATHS that answer WORKFLOW's JOBS and are fresh; {} on any doubt."""
    now = now or dt.datetime.now(dt.timezone.utc)
    bound = dt.timedelta(hours=min(max_age_hours, cached_max_age_hours))
    found: dict[str, tuple[bool, str]] = {}
    for path in paths or ():
        try:
            with open(path, encoding="utf-8") as fh:
                entry = json.load(fh)
            if entry.get("v") != 1 or entry.get("workflow") != workflow or entry.get("job") not in jobs:
                continue
            if not isinstance(entry.get("red"), bool):
                continue
            age = now - parse_time(entry["created_at"])
            if age < dt.timedelta(minutes=-5) or age > bound:  # a clock past now by more than skew is no answer
                continue
            found.setdefault(entry["job"], (entry["red"], str(entry.get("url") or "")))
        except Exception:  # fail open: an unreadable file is no answer, so the API is read
            continue
    return found


def record(args, env=os.environ, now=None) -> int:
    """Write the base push run's verdict of ARGS.job to ARGS.out; nothing for a result that decides nothing."""
    if args.result not in DECIDED:
        print(f"::notice title=base-red verdict: {args.job}::result {args.result!r} decides nothing; not saved",
              file=sys.stderr)
        return 0
    now = now or dt.datetime.now(dt.timezone.utc)
    server = env.get("GITHUB_SERVER_URL", "https://github.com")
    url = f"{server}/{env.get('GITHUB_REPOSITORY', '')}/actions/runs/{env.get('GITHUB_RUN_ID', '')}"
    entry = {"v": 1, "workflow": args.workflow, "job": args.job, "red": DECIDED[args.result], "url": url,
             "created_at": now.strftime("%Y-%m-%dT%H:%M:%SZ")}
    os.makedirs(os.path.dirname(os.path.abspath(args.out)), exist_ok=True)
    with open(args.out, "w", encoding="utf-8") as fh:
        json.dump(entry, fh)
    print(json.dumps(entry))
    return 0


def cached_of(args, jobs, now) -> dict[str, tuple[bool, str]]:
    return cached_verdicts(getattr(args, "cached", None) or [], args.workflow, jobs,
                           getattr(args, "max_age_hours", 12.0), now,
                           getattr(args, "cached_max_age_hours", CACHED_MAX_AGE_H))


def decide(args, env=os.environ, read=None, now=None) -> list[str]:
    job = args.job
    if env.get("GITHUB_EVENT_NAME") != "pull_request":
        return ["base_red=false"]
    repo = env.get("GITHUB_REPOSITORY", "")
    cached = cached_of(args, [job], now)
    if read is None:
        read = token_reader(tokens_of(env), deadline_http.Deadline(DEADLINE_S))
    try:
        if job in cached:
            red, url = cached[job]
            print(f"base-red skip: {job}: the base's saved verdict answered (red={red}, {url}); no API read",
                  file=sys.stderr)
        else:
            red, url = base_verdict(repo, args.workflow, job, args.base, args.runs, read,
                                    getattr(args, "max_age_hours", 12.0), now, events_of(args),
                                    getattr(args, "dispatch_title", "") or "")
    except Exception as err:  # fail open: an unread base runs the job
        print(f"::notice title=base-red skip: {job}::the base verdict could not be read ({err}); running it",
              file=sys.stderr)
        return ["base_red=false"]
    if not red:
        return ["base_red=false"]
    if audited(args.audit_percent, env.get("GITHUB_RUN_ID", ""), env.get("GITHUB_RUN_ATTEMPT", "1"), job):
        print(f"::notice title=base-red skip: {job} (audit)::red on {args.base} ({url}); this run is the "
              f"{args.audit_percent}% audit and runs in full", file=sys.stderr)
        return ["base_red=false", f"base_run={url}"]
    print(f"::notice title=base-red skip: {job}::not run on this pull request: it is red on {args.base} now "
          f"({url}), so gh-merge-green excuses the same red here. The next base push run judges it; label full-ci "
          f"to run it anyway (scripts/ci/base_red_skip.py)", file=sys.stderr)
    return ["base_red=true", f"base_run={url}"]


def decide_many(args, env=os.environ, read=None, now=None) -> list[str]:
    """`red_jobs=<JSON list>`: the jobs of ARGS.job red on the base now, less the audited ones; `[]` on any doubt.

    A job reads it as `!contains(fromJSON(needs.base-red.outputs.red_jobs || '[]'), '<its check name>')`."""
    jobs = list(dict.fromkeys(args.job))
    if env.get("GITHUB_EVENT_NAME") != "pull_request" or not jobs:
        return ["red_jobs=[]"]
    repo = env.get("GITHUB_REPOSITORY", "")
    if read is None:
        read = token_reader(tokens_of(env), deadline_http.Deadline(DEADLINE_S))
    try:
        found = cached_of(args, jobs, now)
        missing = [j for j in jobs if j not in found]
        if missing:
            found.update(base_verdicts(repo, args.workflow, missing, args.base, args.runs, read,
                                       getattr(args, "max_age_hours", 12.0), now, events_of(args),
                                       getattr(args, "dispatch_title", "") or ""))
    except Exception as err:  # fail open: an unread base runs every job
        print(f"::notice title=base-red skip::the base verdicts could not be read ({err}); running every job",
              file=sys.stderr)
        return ["red_jobs=[]"]
    red = []
    for job in jobs:
        is_red, url = found.get(job, (False, ""))
        if not is_red:
            continue
        if audited(args.audit_percent, env.get("GITHUB_RUN_ID", ""), env.get("GITHUB_RUN_ATTEMPT", "1"), job):
            print(f"::notice title=base-red skip: {job} (audit)::red on {args.base} ({url}); this run is the "
                  f"{args.audit_percent}% audit and runs in full", file=sys.stderr)
            continue
        print(f"::notice title=excused: base red: {job}::not run on this pull request: it is red on {args.base} now "
              f"({url}), so gh-merge-green excuses the same red here. The next push after {args.base} goes green runs "
              f"it; label full-ci to run it anyway (scripts/ci/base_red_skip.py)", file=sys.stderr)
        red.append(job)
    return [f"red_jobs={json.dumps(red, separators=(',', ':'))}"]


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = parser.add_subparsers(dest="cmd", required=True)
    for name in ("decide", "decide-many"):
        d = sub.add_parser(name)
        d.add_argument("--workflow", required=True, help="workflow file name, e.g. backend.yml")
        if name == "decide":
            d.add_argument("--job", required=True, help="the job's check name")
        else:
            d.add_argument("--job", required=True, action="append", help="a job's check name (repeat it)")
        d.add_argument("--base", default="feat-cmux-next")
        d.add_argument("--runs", type=int, default=6)
        d.add_argument("--events", default="push",
                       help="comma-separated base run events; cmux-next.yml's base tier runs are workflow_dispatch")
        d.add_argument("--dispatch-title", default="", help="keep only dispatched runs whose title starts with this")
        d.add_argument("--max-age-hours", type=float, default=12.0)
        d.add_argument("--audit-percent", type=int, default=int(os.environ.get("AUDIT_PERCENT") or 10))
        d.add_argument("--cached", action="append", default=[],
                       help="a `record` file restored from the Actions cache (repeat it); a fresh one skips the API")
        d.add_argument("--cached-max-age-hours", type=float, default=CACHED_MAX_AGE_H)
    r = sub.add_parser("record", help="write a base push run's verdict for the Actions cache")
    r.add_argument("--workflow", required=True)
    r.add_argument("--job", required=True)
    r.add_argument("--result", required=True, help="needs.<job>.result: success or failure is saved")
    r.add_argument("--out", required=True)
    args = parser.parse_args(argv)
    if args.cmd == "record":
        return record(args)
    for line in (decide if args.cmd == "decide" else decide_many)(args):
        print(line)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
