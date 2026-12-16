#!/usr/bin/env python3
"""Run the full CI suite on main continuously and keep one issue for a red main.

Pull requests run a subset of the suite unless labeled `full-ci`, and the
merge queue that used to run the full suite before landing is off. Without a
full-suite run on main, a break outside that subset would never show.

Runs are batched, one at a time: a push to main starts one when none is in
flight and the last one ended at least the batch gap (DEFAULT_GAP_MINUTES) ago,
on the newest HEAD. A red result covers the commits that landed during one run
and its gap. The every-30-minutes schedule is the gap's tail and a backstop.

`gate` decides whether main's HEAD still needs a full-suite run. It holds when
the run that just completed was already at HEAD, so an idle main never loops,
and when another full-suite run on main is in flight for any commit, since that
run's completion dispatches the next one. An in-flight run older than
STALE_IN_FLIGHT does not hold: a run GitHub never starts would otherwise stop
every later dispatch. Every workflow_dispatch CI run is a full-suite run
(choose_ci_suite.py), so any dispatch run on main for this SHA that is queued,
running, or finished green or red means there is nothing to do. A cancelled run
does not count. Any API error fails open and dispatches.

`report` syncs the single tracking issue with a completed dispatch run on main:
a red run opens the issue or comments on it once, and a green run closes it.
A red report carries the "New since" section main_regression_attribution.py
writes: which tests newly fail and the pull requests suspected of it. It also
lists the concrete failures in the failed jobs' logs (classify_failures.py's
extract_failures: the test and file:line, the compile error) and ends with a
hidden data marker of them, which classify_failures.py reads to tell a pull
request "this also fails on main, not yours".
"""

from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import time
from collections.abc import Iterable, Mapping
from datetime import datetime, timedelta, timezone
from pathlib import Path

# classify_failures.py and its helpers sit next to this script.
sys.path.insert(0, str(Path(__file__).resolve().parent))

CI_WORKFLOW_PATH = ".github/workflows/ci.yml"
CI_WORKFLOW_FILE = "ci.yml"
DISPATCH_EVENT = "workflow_dispatch"
TESTED_CONCLUSIONS = frozenset({"success", "failure"})
FAILED_JOB_CONCLUSIONS = frozenset({"failure", "timed_out"})
ISSUE_LABEL = "main-full-suite-failure"
ISSUE_TITLE = "Main full-suite CI is red"
MAX_LISTED_JOBS = 40
# Failed jobs whose logs are read for concrete failures, and how many are listed.
MAX_LOGGED_JOBS = 12
MAX_LISTED_FAILURES = 20
# Well past a full-suite run plus a long runner queue.
STALE_IN_FLIGHT = timedelta(hours=6)
# Batch gap (TAP / SubmitQueue style, goal ci-min-per-pr-14; Leo: "de facto, im asking for 99% fewer minutes
# of ci time, period."): the next full-suite run starts this many minutes after the last one finished, on the
# newest HEAD, so one run covers every merge since. Back to back, main ran 20 full suites a day (3,299 min on
# 2026-11-26/27). The every-30-minutes schedule is the tail that checks the newest HEAD within the gap once it
# passes. Repository variable MAIN_FULL_SUITE_GAP_MINUTES overrides it; 0 is back to back.
DEFAULT_GAP_MINUTES = 30


def is_main_full_suite_run(run: Mapping[str, object], branch: str) -> bool:
    return (
        run.get("event") == DISPATCH_EVENT
        and run.get("head_branch") == branch
        and run.get("path") == CI_WORKFLOW_PATH
    )


def created_before(run: Mapping[str, object], cutoff: datetime) -> bool:
    try:
        created = datetime.fromisoformat(str(run.get("created_at")).replace("Z", "+00:00"))
    except ValueError:
        return False
    return created < cutoff


def dispatch_decision(
    runs: Iterable[Mapping[str, object]], head_sha: str, branch: str = "main", now: datetime | None = None,
) -> tuple[bool, str]:
    """Return (dispatch, reason) for main's HEAD given its earlier CI runs."""
    cutoff = (now or datetime.now(timezone.utc)) - STALE_IN_FLIGHT
    candidates = [
        run for run in runs
        if is_main_full_suite_run(run, branch) and run.get("head_sha") == head_sha
    ]
    for run in candidates:
        if run.get("status") != "completed" and not created_before(run, cutoff):
            return False, f"run {run.get('id')} for {head_sha} is already {run.get('status')}"
    for run in candidates:
        if run.get("conclusion") in TESTED_CONCLUSIONS:
            return False, f"run {run.get('id')} already tested {head_sha} ({run.get('conclusion')})"
    return True, f"no completed full-suite run for {head_sha}"


def in_flight_run(
    runs: Iterable[Mapping[str, object]], branch: str = "main", now: datetime | None = None,
) -> Mapping[str, object] | None:
    """A queued or running full-suite run on the branch, for any commit, that is not stale."""
    cutoff = (now or datetime.now(timezone.utc)) - STALE_IN_FLIGHT
    for run in runs:
        if (
            is_main_full_suite_run(run, branch)
            and run.get("status") != "completed"
            and not created_before(run, cutoff)
        ):
            return run
    return None


def in_flight_reason(
    runs: Iterable[Mapping[str, object]], branch: str = "main", now: datetime | None = None,
) -> str | None:
    """Why another full-suite run in flight holds this dispatch, or None."""
    busy = in_flight_run(runs, branch, now)
    if busy is None:
        return None
    return (
        f"run {busy.get('id')} for {busy.get('head_sha')} is still {busy.get('status')}; "
        "its completion dispatches the next run on the newest HEAD"
    )


def tested_run_order(run: Mapping[str, object]) -> tuple[str, int]:
    """Creation order, breaking same-second ties by CI's workflow run number."""
    number = run.get("run_number")
    return str(run.get("created_at") or ""), number if isinstance(number, int) else 0


def latest_tested_run(runs: Iterable[Mapping[str, object]], branch: str = "main") -> Mapping[str, object] | None:
    """The newest completed full-suite run on the branch that went green or red."""
    tested = [
        run for run in runs
        if is_main_full_suite_run(run, branch)
        and run.get("status") == "completed"
        and run.get("conclusion") in TESTED_CONCLUSIONS
    ]
    tested.sort(key=tested_run_order, reverse=True)
    return tested[0] if tested else None


def parse_minutes(value: str | None, default: int = DEFAULT_GAP_MINUTES) -> int:
    try:
        return max(0, int(str(value).strip()))
    except (TypeError, ValueError):
        return default


def gap_reason(
    runs: Iterable[Mapping[str, object]], gap_minutes: int, branch: str = "main", now: datetime | None = None,
) -> str | None:
    """Why the batch gap holds this dispatch, or None: the newest completed full-suite run (green, red or
    cancelled) finished less than gap_minutes ago. No completed run in reach does not hold."""
    if gap_minutes <= 0:
        return None
    done = [run for run in runs if is_main_full_suite_run(run, branch) and run.get("status") == "completed"]
    finished = []
    for run in done:
        try:
            finished.append((datetime.fromisoformat(str(run.get("updated_at") or run.get("created_at")).replace("Z", "+00:00")), run))
        except ValueError:
            continue
    if not finished:
        return None
    end, last = max(finished, key=lambda item: item[0])
    waited = ((now or datetime.now(timezone.utc)) - end).total_seconds() / 60
    if waited >= gap_minutes:
        return None
    return (
        f"run {last.get('id')} finished {waited:.0f} min ago, under the {gap_minutes} min batch gap; "
        "the next push or the every-30-minutes schedule after the gap runs the newest HEAD"
    )


def failing_jobs(jobs: Iterable[Mapping[str, object]]) -> list[Mapping[str, object]]:
    return [job for job in jobs if job.get("conclusion") in FAILED_JOB_CONCLUSIONS]


def issue_plan(conclusion: str, has_open_issue: bool, already_reported: bool) -> str:
    """One of open, comment, close, none."""
    if conclusion == "failure":
        if not has_open_issue:
            return "open"
        return "none" if already_reported else "comment"
    if conclusion == "success" and has_open_issue:
        return "close"
    return "none"


SIGNATURE_PREFIX = "<!-- cmux-main-red-signature: "


def red_signature(jobs: Iterable[Mapping[str, object]], failures: Iterable[Mapping[str, object]] | None) -> str:
    """What failed, independent of the run: the failing job names and concrete failure keys."""
    import hashlib

    import classify_failures

    keys = sorted({str(job.get("name")) for job in jobs})
    keys += sorted({classify_failures.failure_key(item) for item in failures or ()})
    return hashlib.sha256("\n".join(keys).encode()).hexdigest()[:16]


def repeat_report(comments: list[Mapping[str, object]], signature: str) -> int | None:
    """The comment to edit instead of posting again: the issue's last comment, when this workflow wrote it for
    the same failures. Each new comment notifies everyone on the issue (and a merger it once @-mentioned), so a
    main that stays red the same way updates its report in place; a changed failure set, or a human reply in
    between, posts a new one."""
    import classify_failures

    if not comments:
        return None
    last = comments[-1]
    if (last.get("user") or {}).get("login") != classify_failures.BOT:
        return None
    if f"{SIGNATURE_PREFIX}{signature} -->" not in str(last.get("body") or ""):
        return None
    try:
        return int(last["id"])
    except (KeyError, TypeError, ValueError):
        return None


def failure_body(
    run: Mapping[str, object], jobs: list[Mapping[str, object]], extra: str = "",
    failures: list[Mapping[str, object]] | None = None, signature: str = "",
) -> str:
    lines = [
        f"Full-suite CI on `main` failed at {run.get('head_sha')}: {run.get('html_url')}",
        "",
    ]
    if jobs:
        lines.append("Failing jobs:")
        for job in jobs[:MAX_LISTED_JOBS]:
            lines.append(f"- [{job.get('name')}]({job.get('html_url')})")
        if len(jobs) > MAX_LISTED_JOBS:
            lines.append(f"- ...and {len(jobs) - MAX_LISTED_JOBS} more")
    else:
        lines.append("No individual job reported failure; see the run summary.")
    if failures is not None:
        import classify_failures

        if failures:
            lines += ["", "Failures in the job logs:"]
            for item in failures[:MAX_LISTED_FAILURES]:
                test = f" {classify_failures.code(item['test'], 100)}" if item.get("test") else ""
                lines.append(f"- {classify_failures.describe(item, False)}{test} ({item.get('job')})")
            if len(failures) > MAX_LISTED_FAILURES:
                lines.append(f"- ...and {len(failures) - MAX_LISTED_FAILURES} more")
        # Pull requests read this to tell their own failures from main's (classify_failures.main_red).
        lines += ["", classify_failures.main_failures_marker(run, failures)]
    if extra.strip():
        lines += ["", extra.strip()]
    lines += [
        "",
        "Pull requests run a subset of the suite, so this run is the first place "
        "a regression outside that subset shows up. This issue closes itself on the next green run.",
    ]
    if signature:
        lines.append(f"{SIGNATURE_PREFIX}{signature} -->")
    return "\n".join(lines)


def concrete_failures(repo: str, jobs: list[Mapping[str, object]]) -> list[dict]:
    """The concrete failures in the failed jobs' logs, gate jobs left out, deduplicated."""
    import classify_failures
    from app_host_failure_census import _gh_api_escape_flag

    found: list[dict] = []
    for job in [j for j in jobs if j.get("name") not in classify_failures.GATE_JOBS][:MAX_LOGGED_JOBS]:
        try:
            log = subprocess.run(
                ["gh", "api", *_gh_api_escape_flag(), f"repos/{repo}/actions/jobs/{job['id']}/logs"],
                check=True, capture_output=True, text=True, errors="replace",
            ).stdout
        except (subprocess.CalledProcessError, KeyError) as error:
            print(f"::warning::no log for {job.get('name')}: {error}", file=sys.stderr)
            continue
        found += [{**item, "job": job.get("name")} for item in classify_failures.extract_failures(log)]
    return classify_failures.dedupe(found)


def failed_command_message(error: subprocess.CalledProcessError) -> str:
    """The command and what it printed on stderr: for gh, GitHub's own reason ("API rate limit exceeded
    for installation", a missing permission), which capture_output otherwise hides (run 44010289849
    showed only "returned non-zero exit status 1")."""
    command = error.cmd if isinstance(error.cmd, str) else " ".join(str(part) for part in error.cmd)
    stderr = error.stderr.decode("utf-8", "replace") if isinstance(error.stderr, bytes) else (error.stderr or "")
    detail = " ".join(stderr.split())[-600:] or "(no stderr)"
    return f"{command[:300]} failed with exit status {error.returncode}: {detail}"


# gh's stderr for a GitHub 5xx or a dropped connection: the same read can succeed a few seconds later.
# Run 46295286884 failed the issue sync on one `read: connection reset by peer` listing ci.yml's runs.
TRANSIENT = re.compile(r"HTTP 5\d\d|bad gateway|service unavailable|gateway time-?out|timed? ?out|"
                       r"connection (reset|refused|closed)|reset by peer|error connecting|unexpected EOF|"
                       r"TLS handshake|temporary failure|something went wrong", re.I)
READ_BACKOFF_S = (5, 20, 60)


def gh_json_lines(args: list[str], sleep=time.sleep) -> list[dict]:
    """A gh api read (every caller is a GET), retried on a transient transport or 5xx failure."""
    for attempt, pause in enumerate((*READ_BACKOFF_S, None)):
        try:
            output = subprocess.run(["gh", "api", *args], check=True, capture_output=True, text=True).stdout
            break
        except subprocess.CalledProcessError as error:
            stderr = error.stderr.decode("utf-8", "replace") if isinstance(error.stderr, bytes) else (error.stderr or "")
            if pause is None or not TRANSIENT.search(stderr):
                raise
            print(f"::warning::gh api read failed (attempt {attempt + 1}), retrying in {pause}s: "
                  f"{' '.join(stderr.split())[-200:]}", file=sys.stderr)
            sleep(pause)
    return [json.loads(line) for line in output.splitlines() if line.strip()]


# gh's stderr when GitHub's secondary (content-creation) rate limit or a 429 refuses a write. The refused write
# never happened, so it is safe to send again. Run 48236585982 (2026-12-09 05:40Z) failed the whole issue sync on
# one `POST .../issues/76082/comments` 403 ("... For more on scraping GitHub ... (HTTP 403)"): the issue gets a
# comment every few hours, so the limit is the org's shared workflow-token budget, not this script's volume.
SECONDARY_LIMIT = re.compile(r"secondary rate limit|abuse detection|scraping GitHub|HTTP 429|"
                             r"exceeded a secondary|API rate limit exceeded", re.I)
RETRY_AFTER = re.compile(r"retry[- ]after:?\s*(\d+)", re.I)
# GitHub asks for at least a minute before a write retry after a secondary limit; the whole retry stays under
# WRITE_DEADLINE_S so the report job never waits long on a tracking-issue comment.
WRITE_BACKOFF_S = (60, 120)
WRITE_DEADLINE_S = 240


def gh_write(args: list[str], sleep=time.sleep) -> bool:
    """A tracking-issue write (`gh api` POST/PATCH). A secondary-limit or 429 refusal is retried with backoff
    (Retry-After when gh prints one, within WRITE_DEADLINE_S); still refused, it is a warning and False, not a
    failed job: the next report run sees the run unreported and posts it then. Any other failure raises."""
    waited = 0
    for attempt, pause in enumerate((*WRITE_BACKOFF_S, None)):
        try:
            subprocess.run(["gh", "api", *args], check=True, capture_output=True, text=True)
            return True
        except subprocess.CalledProcessError as error:
            stderr = error.stderr.decode("utf-8", "replace") if isinstance(error.stderr, bytes) else (error.stderr or "")
            if not SECONDARY_LIMIT.search(stderr):
                raise
            hinted = RETRY_AFTER.search(stderr)
            if hinted and pause is not None:
                pause = max(pause, int(hinted.group(1)))
            if pause is None or waited + pause > WRITE_DEADLINE_S:
                print(f"::warning::GitHub rate-limited the tracking-issue write after {attempt + 1} attempt(s); "
                      f"the next report run retries it: {failed_command_message(error)}", file=sys.stderr)
                return False
            print(f"::warning::GitHub rate-limited the tracking-issue write (attempt {attempt + 1}), retrying in "
                  f"{pause}s: {' '.join(stderr.split())[-200:]}", file=sys.stderr)
            sleep(pause)
            waited += pause
    return False


def list_runs(repo: str, branch: str, extra: list[str]) -> list[dict]:
    return gh_json_lines([
        "-X", "GET", f"repos/{repo}/actions/workflows/{CI_WORKFLOW_FILE}/runs",
        "-f", f"branch={branch}", "-f", f"event={DISPATCH_EVENT}", "-f", "per_page=50", *extra,
        "--jq", ".workflow_runs[] | tojson",
    ])


def write_output(path: str | None, values: Mapping[str, str]) -> None:
    for key, value in values.items():
        print(f"{key}={value}")
    if path:
        with open(path, "a", encoding="utf-8") as handle:
            for key, value in values.items():
                handle.write(f"{key}={value}\n")


def command_gate(args: argparse.Namespace) -> int:
    if args.force:
        dispatch, reason = True, "forced by workflow_dispatch input"
    elif args.completed_sha and args.completed_sha == args.head_sha:
        # Checked before any API call, so a failed lookup cannot fail open into
        # re-running the commit that just finished, cancelled or not.
        dispatch, reason = False, (
            f"main has not moved since the run that just completed at {args.head_sha}; "
            "the schedule retries it if that run was cancelled"
        )
    else:
        try:
            recent = list_runs(args.repo, args.branch, [])
            held = in_flight_reason(recent, args.branch) or gap_reason(recent, args.gap_minutes, args.branch)
            if held is not None:
                dispatch, reason = False, held
            else:
                runs = list_runs(args.repo, args.branch, ["-f", f"head_sha={args.head_sha}"])
                dispatch, reason = dispatch_decision(runs, args.head_sha, args.branch)
        except (subprocess.CalledProcessError, json.JSONDecodeError) as error:
            dispatch, reason = True, f"could not read earlier runs ({error}); dispatching"
    print(reason)
    write_output(args.github_output, {"dispatch": "true" if dispatch else "false"})
    return 0


def open_issue(repo: str) -> dict | None:
    issues = gh_json_lines([
        "-X", "GET", f"repos/{repo}/issues",
        "-f", f"labels={ISSUE_LABEL}", "-f", "state=open", "-f", "per_page=1",
        "--jq", ".[] | tojson",
    ])
    return issues[0] if issues else None


def issue_mentions(repo: str, issue: Mapping[str, object], text: str) -> bool:
    if text in str(issue.get("body") or ""):
        return True
    bodies = gh_json_lines([
        f"repos/{repo}/issues/{issue['number']}/comments", "--paginate",
        "--jq", ".[] | .body | tojson",
    ])
    return any(text in str(body) for body in bodies)


def ensure_label(repo: str) -> None:
    probe = subprocess.run(["gh", "api", f"repos/{repo}/labels/{ISSUE_LABEL}"], capture_output=True, text=True)
    if probe.returncode == 0:
        return
    subprocess.run([
        "gh", "api", f"repos/{repo}/labels",
        "-f", f"name={ISSUE_LABEL}", "-f", "color=b60205",
        "-f", "description=Full-suite CI on main is failing",
    ], check=True, capture_output=True, text=True)


def read_extra_section(path: str | None) -> str:
    """The new-failure attribution, when main_regression_attribution.py wrote one."""
    if not path:
        return ""
    try:
        with open(path, encoding="utf-8") as handle:
            return handle.read()
    except OSError:
        return ""


def command_report(args: argparse.Namespace) -> int:
    recent = list_runs(args.repo, args.branch, ["-f", "status=completed"])
    latest = latest_tested_run(recent, args.branch)
    if args.run_id:
        # Usually the completion event is already in this list. Read by ID
        # only if it has fallen outside the window or is not visible yet.
        run = next((row for row in recent if str(row.get("id")) == str(args.run_id)), None)
        if run is None:
            run = gh_json_lines([f"repos/{args.repo}/actions/runs/{args.run_id}", "--jq", "tojson"])[0]
        if not is_main_full_suite_run(run, args.branch) or run.get("status") != "completed":
            print(f"Run {args.run_id} is not a completed full-suite CI run on {args.branch}; nothing to report.")
            return 0
        # A delayed completion or a rerun of an older dispatch cannot close
        # or reopen the tracking issue for a newer tested run. The periodic
        # sync and the newer run's own event handle its matching attribution.
        if (latest is not None and run.get("created_at") and latest.get("id") != run.get("id")
                and tested_run_order(latest) > tested_run_order(run)):
            print(f"Run {args.run_id} is superseded by tested run {latest['id']}; nothing to report.")
            return 0
    else:
        run = latest
        if run is None:
            print(f"No completed full-suite CI run on {args.branch} yet.")
            return 0

    conclusion = str(run.get("conclusion") or "")
    run_url = str(run.get("html_url") or "")
    issue = open_issue(args.repo)
    already_reported = bool(issue) and issue_mentions(args.repo, issue, run_url)
    plan = issue_plan(conclusion, issue is not None, already_reported)
    print(f"Run {run.get('id')} ({conclusion}) -> {plan}")

    if plan in {"open", "comment"}:
        jobs = failing_jobs(gh_json_lines([
            f"repos/{args.repo}/actions/runs/{run['id']}/jobs", "--paginate",
            "-X", "GET", "-f", "filter=latest", "-f", "per_page=100",
            "--jq", ".jobs[] | {id, name, conclusion, html_url} | tojson",
        ]))
        try:
            failures: list[dict] | None = concrete_failures(args.repo, jobs)
        except Exception as error:  # noqa: BLE001  (a report-only extra must not stop the issue sync)
            print(f"::warning::could not read the failed jobs' failures: {error}", file=sys.stderr)
            failures = None
        signature = red_signature(jobs, failures)
        body = failure_body(run, jobs, read_extra_section(args.extra_section), failures, signature)
        if plan == "open":
            ensure_label(args.repo)
            gh_write([
                f"repos/{args.repo}/issues",
                "-f", f"title={ISSUE_TITLE}", "-f", f"body={body}", "-f", f"labels[]={ISSUE_LABEL}",
            ])
        else:
            comments = gh_json_lines([
                f"repos/{args.repo}/issues/{issue['number']}/comments", "--paginate",
                "--jq", ".[] | {id, user: {login: .user.login}, body} | tojson",
            ])
            repeat = repeat_report(comments, signature)
            if repeat is not None:
                print(f"Same failures as comment {repeat}; editing it in place.")
                gh_write(["-X", "PATCH", f"repos/{args.repo}/issues/comments/{repeat}", "-f", f"body={body}"])
            else:
                gh_write([f"repos/{args.repo}/issues/{issue['number']}/comments", "-f", f"body={body}"])
    elif plan == "close":
        # A rate-limited green comment skips the close too, so the issue never closes without its reason;
        # the next report run finds it still open and does both.
        if gh_write([
            f"repos/{args.repo}/issues/{issue['number']}/comments",
            "-f", f"body=Full-suite CI on `main` is green again at {run.get('head_sha')}: {run_url}",
        ]):
            gh_write([
                "-X", "PATCH", f"repos/{args.repo}/issues/{issue['number']}",
                "-f", "state=closed", "-f", "state_reason=completed",
            ])
    return 0


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--repo", default=os.environ.get("GITHUB_REPOSITORY", ""))
    parser.add_argument("--branch", default="main")
    commands = parser.add_subparsers(dest="command", required=True)

    gate = commands.add_parser("gate", help="decide whether main's HEAD still needs a full-suite run")
    gate.add_argument("--head-sha", required=True)
    gate.add_argument("--force", action="store_true")
    gate.add_argument("--completed-sha", help="head SHA of the full-suite run whose completion triggered this gate")
    gate.add_argument("--gap-minutes", type=parse_minutes, default=parse_minutes(os.environ.get("MAIN_FULL_SUITE_GAP_MINUTES")),
                      help=f"minutes after the last full-suite run ends before the next starts (default {DEFAULT_GAP_MINUTES})")
    gate.add_argument("--github-output", default=os.environ.get("GITHUB_OUTPUT"))
    gate.set_defaults(handler=command_gate)

    report = commands.add_parser("report", help="sync the tracking issue with a completed run")
    report.add_argument("--run-id", help="defaults to the newest green or red full-suite run")
    report.add_argument("--extra-section", help="markdown to add to a failure report, e.g. new-failure attribution")
    report.set_defaults(handler=command_report)

    args = parser.parse_args(argv)
    if not args.repo:
        parser.error("--repo or GITHUB_REPOSITORY is required")
    try:
        return args.handler(args)
    except subprocess.CalledProcessError as error:
        print(f"::error::{failed_command_message(error)}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
