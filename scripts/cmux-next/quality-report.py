#!/usr/bin/env python3
"""cmux NEXT nightly quality report: crash and hang counts, and the three quality metrics as one JSON.

Leo, 2026-11-10: "the lags, the crashes ... it's not acceptable ... to put that out there, have my name on it."
So the nightly tracks three numbers over time, each from the source that already measures it:

  crash_free_session_rate   Sentry release health (org manaflow, project cmuxterm-macos; cmux NEXT's environments
                            nightly-next and dev). CmuxNextCrashReporting leaves Sentry's automatic session tracking
                            on, so every reporting launch is a session; a session that ends in a crash is not
                            crash free.
  interaction_p95_ms        the perf cron's newest p95 per interaction row (scripts/cmux-next/perf-cron.py's
                            state.json: row_history, else last_good), and the god-vs-small gate's rows when its
                            output is given (--god-small; a row fails over GOD_SMALL_LIMIT x small).
  animation_token_coverage  the share of animations that go through the motion tokens (--anim-coverage, the
                            coverage script's JSON).
  ci_health                 Leo, 2026-11-10: "WE DO NOT STAND FOR BAD CI AND LOW QUALITY STUFF EVER". From the check
                            runs of the last --ci-commits commits of each --ci-branches branch (GitHub GraphQL, every
                            attempt of every run): green_share, the share of checks whose newest finished run on the
                            branch is green, and flake_rate, the share of (commit, check) pairs that failed and then
                            passed on the same commit. The checks red now are listed with their failure counts.
  first_user_journey        Leo, 2026-11-12: "We need to, like, actually properly, like, click through and utilize every
                            single thing." The newest results.json of each first-user journey surface (web: the webviews
                            click-through on the mock daemon; mac: the fresh-user Nightly walk; ios: the simulator walk),
                            each a matrix of harness x sign-in state cells (or iOS screens) with its reds by rule class
                            (error-without-next-step, raw-error-code, dead-button, permanent-spinner, layout-break, ...).
                            A result older than JOURNEY_MAX_AGE_H is stale and not counted. HQ docs/qa/first-user-journey.md.
  nightly_speed             Leo, 2026-11-12: "we need to start freaking enforcing, like, the speed". Over the window:
                            nightlies published, merge to feed p50 and p95 against SPEED_BUDGET_MIN (30), how many
                            were over it, and the stage with the largest p50. From the history that
                            scripts/ci/nightly_speed.py keeps in the cmuxterm-hq issue SPEED_TITLE (GH_TOKEN with
                            issues read on cmuxterm-hq).
  v2_home                   hq#11702: whether the v2 gate home wrote its god-vs-small rows (--v2-home-exit,
                            --v2-home-stderr, --v2-home-output). When it wrote nothing or exited non-zero, the
                            report's first line says so with the home's error line, and the sticky's history row
                            records it; cmuxterm-hq NOW reads that for quality.v2_home_blind_h (goal
                            v2-gate-home-reports), which wakes the goal's owner once per flip.

And the crash section of the report: crashes and hangs of the last --hours, by signature, new or returning,
NIGHTLY or DEV. From Sentry when its API answers (SENTRY_AUTH_TOKEN with event:read and org:read); else from
leo-workspace tools/hang_watch.py's cmuxterm-hq issues (titles "hang-watch SIG: KIND in FRAME", one per stack
signature; their report lines carry each report's time and build), read with `gh` (GH_TOKEN with issues read on
cmuxterm-hq). The section says which source answered and why the other did not.

    quality-report.py report [--hours 24] [--perf-state state.json] [--god-small FILE] [--anim-coverage FILE]
                             [--ci-branches feat-cmux-next,main] [--ci-commits 50] [--ci-repo manaflow-ai/cmux] [--speed]
                             [--first-user-journey RESULTS.json]... [--v2-home-exit N --v2-home-stderr FILE
                             --v2-home-output FILE --v2-home-seconds N --v2-home-limit N] --json OUT [--md OUT]
    quality-report.py fetch-journey --repo OWNER/NAME --workflow FILE.yml --artifact NAME --dir DIR [--tries 5]
    quality-report.py sticky --report OUT.json --md OUT.md [--repo manaflow-ai/cmuxterm-hq]
    quality-report.py done-today [--repo manaflow-ai/cmuxterm-hq]
    quality-report.py merge-god-small --out FILE INPUT.json...

`report` writes the metrics JSON (--json), the full report with signature names (--md, for the private sticky
issue) and the numbers only (--public-md, for this public repository's step summary). `sticky` puts the report in
the one open cmuxterm-hq issue titled STICKY_TITLE (opening it the first time) and keeps a dated row per night in
it, so the three numbers can be read over time in one place. A source that cannot be read leaves its metric null
with a `why`; nothing here fails a build. Input slots that other checks fill, by shape:

  --god-small      {"rows": [{"name": str, "small_p95": num, "god_p95": num}, ...], "errors": [str, ...]} (or a
                   bare list of those rows; `small`/`god` are accepted for the two numbers, and a given `ratio` is
                   used as is). `errors` are the v2 gate home's lines it could not place on a row; the report lists
                   them. `merge-god-small` merges the v2 home's and the degenerate lab's inputs into one, rows and
                   errors both.
  --anim-coverage  {"coverage": 0..1} or {"covered": int, "total": int} (`animated` for total is accepted)
  --first-user-journey  {"schema": 1, "surface": "web"|"mac"|"ios", "generated_at", "build", "run_url",
                   "cells": [{"cell", "harness", "state", "outcome": "pass"|"red"|"needs-account"|"skip", "steps",
                   "reds": [{"rule", "where", "step", "detail", "screenshot"}]}], "missing_accounts": [...]};
                   `fetch-journey` downloads the newest run's artifact of that shape into DIR/results.json.

Tests: scripts/cmux-next/tests/test_quality_report.py (python3 -m unittest, no network).
"""
from __future__ import annotations

import argparse
import base64
import datetime as dt
import json
import os
import re
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request
import zlib
from typing import Any, Callable, Dict, List, Optional, Tuple

SCHEMA = 1
SENTRY_API = "https://sentry.io/api/0"
SENTRY_ORG = "manaflow"
SENTRY_PROJECT = "cmuxterm-macos"
# The project id in CmuxNextCrashReporting's DSN (CrashReporter.dsn): the sessions API takes ids, not slugs.
SENTRY_PROJECT_ID = "4510796264636416"
# CrashReportingPolicy.Channel.environment: NIGHTLY builds report as nightly-next, DEV builds (only with
# CMUX_NEXT_DEV_SENTRY=1) as dev; rc-next and release-next are RELEASE. A hang-watch report that names neither
# NIGHTLY nor DEV (a release build's, or another cmux's) is OTHER.
SENTRY_ENVIRONMENTS = {"nightly-next": "NIGHTLY", "dev": "DEV", "rc-next": "RELEASE", "release-next": "RELEASE"}
HQ_REPO = "manaflow-ai/cmuxterm-hq"
HANG_WATCH_TAG = "hang-watch"
STICKY_TITLE = "cmux NEXT nightly quality report"
STICKY_MARK = "<!-- cmux-next-quality-report -->"
HISTORY_RE = re.compile(r"<!-- quality-history: (\[.*?\]) -->", re.S)
HISTORY_KEEP = 60
# scripts/ci/nightly_speed.py's issue and its hidden history (ISSUE_TITLE, ISSUE_MARK, HISTORY_Z_RE, HISTORY_RE,
# INFLATE_CAP, BUDGET_MIN there): compressed and base64, or the plain JSON of the first form.
SPEED_TITLE = "cmux NEXT nightly speed budget"
SPEED_MARK = "<!-- cmux-next-nightly-speed -->"
SPEED_HISTORY_RE = re.compile(r"<!-- nightly-speed-history: (\{.*?\}) -->", re.S)
SPEED_HISTORY_Z_RE = re.compile(r"<!-- nightly-speed-history-z: (.*?) -->", re.S)
SPEED_INFLATE_CAP = 4_000_000
SPEED_BUDGET_MIN = 30.0
GOD_SMALL_LIMIT = 1.2
V2_HOME_ERROR_MAX = 300  # characters of the gate home's error line kept in the report
V2_HOME_UNFINISHED = -1  # the exit the workflow pre-writes, so a home killed by its timeout reads as unfinished
TOP_SIGNATURES = 15
# Interaction rows of the perf cron: latencies a person waits on. Background and shape rows (idle CPU, long-task
# totals, slopes, heap) are not interaction latencies and stay out of this metric.
NOT_INTERACTION = re.compile(r"idle|long_ms|long_tasks|slope|heap|wakeups|\.cls@|_px@|rows_lost|dom_content_loaded")
SIBLING_RE = re.compile(r"with signature `([0-9a-f]{6,})`")
TITLE_RE = re.compile(r"^hang-watch ([0-9a-f]{6,}): (\w+)(?: \(([^)]*)\))? in (.+)$")
REPORT_LINE_RE = re.compile(r"^- `([^`]+)`(.*)$")
# hang_watch.py lists at most 20 reports per post, then "- and N more".
MORE_RE = re.compile(r"^- and (\d+) more$")
# A post's held block ("Earlier reports of this signature, held until it recurred:") lists reports already outside
# hang-watch's issue; they are older than the post and are read by their own times like any other line.
# A report's time as hang_watch.py writes it: ISO with Z (app hang files, file names with - for :) or a macOS report's
# local time with its offset ("2026-11-05 17:52:59.00 -0800").
STAMP_RE = re.compile(r"(\d{4}-\d{2}-\d{2})[T ](\d{2})[:-](\d{2})[:-](\d{2})(?:\.\d+)?(?:\s*(Z|[+-]\d{2}:?\d{2}))?")


def now_utc() -> dt.datetime:
    return dt.datetime.now(dt.timezone.utc).replace(microsecond=0)


def iso(t: dt.datetime) -> str:
    return t.astimezone(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def parse_time(text: Optional[str]) -> Optional[dt.datetime]:
    if not text:
        return None
    m = STAMP_RE.search(text)
    if not m:
        return None
    day, hh, mm, ss, zone = m.groups()
    try:
        t = dt.datetime.strptime(f"{day} {hh} {mm} {ss}", "%Y-%m-%d %H %M %S").replace(tzinfo=dt.timezone.utc)
    except ValueError:
        return None
    if zone and zone != "Z":
        sign = -1 if zone[0] == "-" else 1
        digits = zone[1:].replace(":", "")
        t -= sign * dt.timedelta(hours=int(digits[:2]), minutes=int(digits[2:]))
    return t


# Sentry

class SourceError(Exception):
    """A source that could not be read; its message is the report's `why`."""


NEXT_CURSOR = re.compile(r'<[^>]*[?&]cursor=([^&>]+)[^>]*>;\s*rel="next";\s*results="true"')
SENTRY_PAGES = 5


def sentry_get(path: str, params: List[Tuple[str, str]], token: str, opener: Callable = urllib.request.urlopen) -> Any:
    """One GET, or for a list endpoint every page up to SENTRY_PAGES (Sentry's Link header cursor)."""
    out: List[Any] = []
    cursor = None
    for _ in range(SENTRY_PAGES):
        page = sentry_page(path, params + ([("cursor", cursor)] if cursor else []), token, opener)
        body, link = page
        if not isinstance(body, list):
            return body
        out += body
        m = NEXT_CURSOR.search(link or "")
        if not m:
            break
        cursor = urllib.parse.unquote(m.group(1))
    return out


def sentry_page(path: str, params: List[Tuple[str, str]], token: str, opener: Callable) -> Tuple[Any, str]:
    url = f"{SENTRY_API}{path}?{urllib.parse.urlencode(params)}"
    req = urllib.request.Request(url, headers={"Authorization": f"Bearer {token}", "User-Agent": "cmux-quality-report"})
    try:
        with opener(req, timeout=30) as resp:
            return json.loads(resp.read().decode("utf-8")), resp.headers.get("Link", "") if getattr(resp, "headers", None) else ""
    except urllib.error.HTTPError as e:
        hint = " (the token needs org:read and event:read)" if e.code in (401, 403) else ""
        raise SourceError(f"Sentry answered HTTP {e.code} for {path}{hint}") from e
    except (urllib.error.URLError, TimeoutError, OSError, ValueError) as e:
        raise SourceError(f"Sentry did not answer {path}: {e}") from e


def sentry_crash_free(get: Callable[[str, List[Tuple[str, str]]], Any], hours: int) -> Dict[str, Any]:
    """Crash-free session rate per cmux NEXT environment over the window, and overall (session-weighted)."""
    params = [("project", SENTRY_PROJECT_ID), ("field", "sum(session)"), ("field", "crash_free_rate(session)"),
              ("groupBy", "environment"), ("statsPeriod", f"{hours}h"), ("interval", f"{hours}h")]
    params += [("environment", env) for env in SENTRY_ENVIRONMENTS]
    data = get(f"/organizations/{SENTRY_ORG}/sessions/", params)
    by_env: Dict[str, Any] = {}
    sessions = crashed = 0.0
    for group in data.get("groups") or []:
        env = (group.get("by") or {}).get("environment")
        totals = group.get("totals") or {}
        n = totals.get("sum(session)") or 0
        rate = totals.get("crash_free_rate(session)")
        if env not in SENTRY_ENVIRONMENTS:
            continue
        by_env[env] = {"sessions": int(n), "crash_free_rate": rate}
        if n and isinstance(rate, (int, float)):
            sessions += n
            crashed += n * (1 - rate)
    value = round(1 - crashed / sessions, 6) if sessions else None
    return {"value": value, "sessions": int(sessions), "by_environment": by_env, "source": "sentry",
            "why": None if sessions else "Sentry has no cmux NEXT sessions in the window"}


def sentry_kind(issue: Dict[str, Any]) -> str:
    """crash (a fatal event), hang (an app hang or main-thread hang report) or error (any other error event, such as a
    browser failure): only the first two are counted as crashes and hangs; errors are reported beside them."""
    if issue.get("level") == "fatal":
        return "crash"
    text = " ".join(str(issue.get(k) or "") for k in ("title", "culprit", "type"))
    text += " " + json.dumps(issue.get("metadata") or {})
    return "hang" if re.search(r"app ?hang|apphang|main.?thread.?hang|watchdog", text, re.I) else "error"


def sentry_crashes(get: Callable[[str, List[Tuple[str, str]]], Any], hours: int, since: dt.datetime) -> Dict[str, Any]:
    """Unresolved error and fatal issues of cmux NEXT with events in the window, one query per environment."""
    sigs: Dict[str, Dict[str, Any]] = {}
    for env, channel in SENTRY_ENVIRONMENTS.items():
        params = [("project", SENTRY_PROJECT_ID), ("environment", env), ("statsPeriod", f"{hours}h"),
                  ("query", "!is:resolved level:[fatal,error] app:cmux-next"), ("sort", "freq"), ("limit", "100")]
        for issue in get(f"/organizations/{SENTRY_ORG}/issues/", params) or []:
            key = str(issue.get("shortId") or issue.get("id"))
            first = parse_time(issue.get("firstSeen"))
            s = sigs.setdefault(key, {
                "id": key, "title": str(issue.get("title") or "")[:140],
                "kind": sentry_kind(issue),
                "url": issue.get("permalink"), "first_seen": issue.get("firstSeen"),
                "new": bool(first and first >= since), "counts": {}})
            s["counts"][channel] = s["counts"].get(channel, 0) + int(issue.get("count") or 0)
    return summarize_signatures(list(sigs.values()), "sentry")


# hang-watch issues

def gh_hang_watch_issues(since: dt.datetime, repo: str = HQ_REPO, run: Callable = subprocess.run) -> List[Dict[str, Any]]:
    """hang-watch issues updated in the window, by title (triage may replace the hang-watch label)."""
    cmd = ["gh", "issue", "list", "--repo", repo, "--state", "all", "--limit", "200",
           "--search", f'"{HANG_WATCH_TAG}" in:title updated:>={since.strftime("%Y-%m-%dT%H:%M:%SZ")}',
           "--json", "number,title,state,createdAt,url,body,comments"]
    try:
        done = run(cmd, capture_output=True, text=True, timeout=120)
    except (OSError, subprocess.SubprocessError) as e:
        raise SourceError(f"gh could not list the hang-watch issues: {e}") from e
    if done.returncode != 0:
        raise SourceError(f"gh could not list the hang-watch issues: {(done.stderr or done.stdout).strip()[-200:]}")
    try:
        issues = json.loads(done.stdout or "[]")
    except ValueError as e:
        raise SourceError(f"gh returned no JSON for the hang-watch issues: {e}") from e
    # `gh issue list --json comments` gives the first 100 comments, oldest first; hang-watch comments every tick a
    # signature recurs, so a busy issue's newest reports are past them. Read those issues' comments of the window.
    for issue in issues:
        if len(issue.get("comments") or []) >= 100:
            issue["comments"] = gh_comments_since(repo, issue["number"], since, run)
    return issues


def gh_comments_since(repo: str, number: int, since: dt.datetime, run: Callable) -> List[Dict[str, Any]]:
    path = f"repos/{repo}/issues/{number}/comments?since={since.strftime('%Y-%m-%dT%H:%M:%SZ')}&per_page=100"
    # One bounded page: hang-watch comments at most once a tick (15 min), so a day's window is under 100.
    cmd = ["gh", "api", path, "--jq", ".[] | {createdAt: .created_at, body: .body}"]
    try:
        done = run(cmd, capture_output=True, text=True, timeout=120)
    except (OSError, subprocess.SubprocessError) as e:
        raise SourceError(f"gh could not read hang-watch issue #{number}'s comments: {e}") from e
    if done.returncode != 0:
        raise SourceError(f"gh could not read hang-watch issue #{number}'s comments: {(done.stderr or done.stdout).strip()[-200:]}")
    try:
        return [json.loads(line) for line in (done.stdout or "").splitlines() if line.strip()]
    except ValueError as e:
        raise SourceError(f"gh returned no JSON for issue #{number}'s comments: {e}") from e


def report_channel(line: str) -> str:
    low = line.lower()
    if "(dev)" in low or ".debug" in low or " dev " in f" {low} " or "cmux dev" in low:
        return "DEV"
    if "nightly" in low:
        return "NIGHTLY"
    return "OTHER"


def held_block(text: str, line: str) -> bool:
    """Whether `line` is in the post's held block: an undated held report is not this post's, so it is not counted."""
    head, sep, _ = (text or "").partition("held until it recurred:")
    return bool(sep) and line in text[len(head):]


def report_lines(text: str, posted: Optional[dt.datetime]) -> List[Tuple[dt.datetime, str]]:
    """(time, channel) per report line of an issue body or comment. A line's own time is the report's start (or the
    time in its file name); a line with none takes the post's time."""
    out: List[Tuple[dt.datetime, str]] = []
    channel_of_post = None
    for raw in (text or "").splitlines():
        more = MORE_RE.match(raw.strip())
        if more and posted is not None:
            # The unlisted reports are dated by the post and take the listed reports' most common channel.
            channels = [c for _, c in out] or ["OTHER"]
            channel_of_post = max(set(channels), key=channels.count)
            out += [(posted, channel_of_post)] * int(more.group(1))
            continue
        m = REPORT_LINE_RE.match(raw.strip())
        if not m:
            continue
        path, rest = m.groups()
        when = parse_time(rest) or parse_time(os.path.basename(path))
        if when is None and not held_block(text, raw):
            when = posted
        if when is not None:
            out.append((when, report_channel(raw)))
    return out


def hang_watch_crashes(issues: List[Dict[str, Any]], since: dt.datetime) -> Dict[str, Any]:
    sigs = []
    for issue in issues:
        m = TITLE_RE.match(str(issue.get("title") or ""))
        if not m:
            continue
        sig, kind, binary, headline = m.groups()
        created = parse_time(issue.get("createdAt"))
        lines = report_lines(issue.get("body") or "", created)
        came_back = False
        for c in issue.get("comments") or []:
            body = c.get("body") or ""
            sib = SIBLING_RE.search(body) if body.startswith("Another signature of this stall") else None
            if sib:
                # A new signature that joined this issue (hang_watch.py sibling_body): its own signature.
                posted = parse_time(c.get("createdAt"))
                sib_counts: Dict[str, int] = {}
                for when, channel in report_lines(body, posted):
                    if when >= since:
                        sib_counts[channel] = sib_counts.get(channel, 0) + 1
                if sib_counts:
                    sigs.append({"id": sib.group(1), "title": f"{kind} in {headline} (joined #{issue.get('number')})"[:140],
                                 "kind": kind, "url": issue.get("url"), "first_seen": c.get("createdAt"),
                                 "new": bool(posted and posted >= since), "came_back": False, "counts": sib_counts})
                continue
            lines += report_lines(body, parse_time(c.get("createdAt")))
            if body.startswith("Came back after the close") and (parse_time(c.get("createdAt")) or since) >= since:
                came_back = True
        counts: Dict[str, int] = {}
        for when, channel in lines:
            if when >= since:
                counts[channel] = counts.get(channel, 0) + 1
        if not counts:
            continue
        sigs.append({"id": sig, "title": f"{kind}{f' ({binary})' if binary else ''} in {headline}"[:140],
                     "kind": kind, "url": issue.get("url"), "first_seen": issue.get("createdAt"),
                     "new": bool(created and created >= since and not came_back), "came_back": came_back,
                     "counts": counts})
    return summarize_signatures(sigs, "hang-watch")


def summarize_signatures(sigs: List[Dict[str, Any]], source: str) -> Dict[str, Any]:
    """Totals of crashes and hangs (hang-watch's resource reports included); Sentry's other error issues are counted
    apart, in `errors`, and listed after them."""
    for s in sigs:
        s["count"] = sum(s["counts"].values())
    errors = [s for s in sigs if s["kind"] == "error"]
    sigs = [s for s in sigs if s["kind"] != "error"]
    sigs.sort(key=lambda s: (-s["count"], s["id"]))
    by_channel: Dict[str, int] = {}
    by_kind: Dict[str, int] = {}
    for s in sigs:
        for ch, n in s["counts"].items():
            by_channel[ch] = by_channel.get(ch, 0) + n
        by_kind[s["kind"]] = by_kind.get(s["kind"], 0) + s["count"]
    return {"source": source, "total": sum(s["count"] for s in sigs), "signatures_seen": len(sigs),
            "new_signatures": sum(1 for s in sigs if s["new"]),
            "returning_signatures": sum(1 for s in sigs if not s["new"]),
            "by_channel": by_channel, "by_kind": by_kind, "signatures": sigs[:TOP_SIGNATURES],
            "errors": sum(s["count"] for s in errors),
            "error_signatures": sorted(errors, key=lambda s: (-s["count"], s["id"]))[:TOP_SIGNATURES]}


# Perf, god-vs-small and animation coverage inputs

def load_json(path: Optional[str]) -> Tuple[Any, Optional[str]]:
    if not path:
        return None, "no input given"
    try:
        with open(path, encoding="utf-8") as f:
            return json.load(f), None
    except FileNotFoundError:
        return None, f"{path} does not exist"
    except (OSError, ValueError) as e:
        return None, f"{path} is not readable JSON: {e}"


def interaction_p95(state: Any, why: Optional[str]) -> Dict[str, Any]:
    """Newest p95 per interaction row of a perf-cron state. perf-cron.py keeps a row that regressed or went over its
    target out of last_good and row_history, so the newest value is taken from every place a measurement lands: the
    last measurement (`last`), open regressions and unconfirmed candidates (both marked `held`), row_history and
    last_good. Each row says when it was measured, so a stale state shows."""
    if not isinstance(state, dict):
        return {"source": None, "rows": {}, "over_budget": [], "held": [], "worst_p95_ms": None,
                "why": why or "the perf cron state is not an object"}
    good_rec = state.get("last_good") or {}
    good = good_rec.get("rows") or {}
    last_rec = state.get("last") or {}
    hist = state.get("row_history") if isinstance(state.get("row_history"), dict) else {}
    meta: Dict[str, Dict[str, Any]] = {}
    seen: Dict[str, List[Dict[str, Any]]] = {}

    def add(name: Any, value: Any, at: Any, sha: Any, held: bool = False, info: Optional[Dict[str, Any]] = None) -> None:
        if not isinstance(name, str) or not isinstance(value, (int, float)):
            return
        seen.setdefault(name, []).append({"p95": value, "at": at, "sha": sha, "held": held})
        if info:
            m = meta.setdefault(name, {})
            for k in ("unit", "budget"):
                if info.get(k) is not None and m.get(k) is None:
                    m[k] = info[k]

    for name, r in good.items():
        add(name, (r or {}).get("p95"), good_rec.get("measured_at"), good_rec.get("sha"), info=r)
    for name, h in hist.items():
        if isinstance(h, list) and h and isinstance(h[-1], dict):
            add(name, h[-1].get("p95"), h[-1].get("at"), h[-1].get("sha"))
    for name, r in (last_rec.get("rows") or {}).items():
        add(name, (r or {}).get("p95"), last_rec.get("measured_at"), last_rec.get("sha"), info=r)
    for r in list(state.get("regressions") or []) + list(state.get("unconfirmed") or []):
        if isinstance(r, dict):
            at = r.get("at") or (r.get("first_bad") or {}).get("measured_at")
            add(r.get("name"), r.get("p95"), at, r.get("sha") or (r.get("first_bad") or {}).get("sha"), held=True, info=r)
    rows: Dict[str, Any] = {}
    for name in sorted(seen):
        unit = (meta.get(name) or {}).get("unit")
        if unit != "ms" or NOT_INTERACTION.search(name):
            continue
        newest = max(seen[name], key=lambda v: (parse_time(v["at"]) or dt.datetime.min.replace(tzinfo=dt.timezone.utc), v["held"]))
        rows[name] = {**newest, "budget": (meta.get(name) or {}).get("budget")}
    over = sorted((n for n, r in rows.items() if isinstance(r["budget"], (int, float)) and r["budget"] > 0
                   and r["p95"] > r["budget"]), key=lambda n: -rows[n]["p95"] / rows[n]["budget"])
    worst = max(rows.values(), key=lambda r: r["p95"])["p95"] if rows else None
    stamps = [t for t in (parse_time(r["at"]) for r in rows.values()) if t]
    return {"source": "perf-cron", "rows": rows, "over_budget": over, "held": sorted(n for n, r in rows.items() if r["held"]),
            "worst_p95_ms": worst, "newest_at": iso(max(stamps)) if stamps else None,
            "why": None if rows else "the perf cron state has no interaction rows"}


def god_small_errors(doc: Any) -> List[str]:
    """The input's `errors`: the v2 gate home's lines that no row holds (an unknown row name)."""
    raw = doc.get("errors") if isinstance(doc, dict) else None
    return [e for e in raw if isinstance(e, str)] if isinstance(raw, list) else []


def merge_god_small(paths: List[str]) -> Dict[str, Any]:
    """One --god-small input from several (the v2 gate home's, the degenerate lab's): every input's rows and
    `errors`, in order. A home error reached the report only through its last stderr line before this."""
    rows: List[Any] = []
    errors: List[str] = []
    for path in paths:
        with open(path, encoding="utf-8") as f:
            data = json.load(f)
        raw = data.get("rows") if isinstance(data, dict) else data
        rows += raw if isinstance(raw, list) else []
        errors += god_small_errors(data)
    return {"rows": rows, "errors": errors}


def god_vs_small(doc: Any, why: Optional[str]) -> Dict[str, Any]:
    raw = doc.get("rows") if isinstance(doc, dict) else doc
    errors = god_small_errors(doc)
    if not isinstance(raw, list):
        return {"source": None, "limit": GOD_SMALL_LIMIT, "rows": [], "failing": [], "worst_ratio": None,
                "errors": errors, "why": why or "the god-vs-small input has no rows"}
    rows = []
    failing = []
    for r in raw:
        if not isinstance(r, dict):
            continue
        small = r.get("small_p95", r.get("small"))
        god = r.get("god_p95", r.get("god"))
        ratio = r.get("ratio")
        if not isinstance(ratio, (int, float)):
            ratio = round(god / small, 3) if isinstance(small, (int, float)) and small > 0 and isinstance(god, (int, float)) else None
        status = r.get("status")
        status_given = isinstance(status, str)
        if not isinstance(status, str):
            status = "skipped" if ratio is None else ("ok" if ratio <= GOD_SMALL_LIMIT else "red")
        reason = r.get("reason")
        name = str(r.get("name") or "?")
        rows.append({"name": name, "small_p95": small, "god_p95": god, "ratio": ratio,
                     "status": status, "reason": reason if isinstance(reason, str) else None})
        if (status == "red" if status_given else
                isinstance(ratio, (int, float)) and ratio > GOD_SMALL_LIMIT):
            failing.append(name)
    ratios = [r["ratio"] for r in rows if isinstance(r["ratio"], (int, float))]
    return {"source": "god-vs-small", "limit": GOD_SMALL_LIMIT, "rows": rows,
            "failing": failing, "errors": errors,
            "worst_ratio": max(ratios) if ratios else None, "why": None if rows else "the god-vs-small input has no rows"}


def v2_home(exit_code: Optional[int], stderr_text: Optional[str], output_path: Optional[str],
            seconds: Optional[float] = None, limit: Optional[float] = None) -> Dict[str, Any]:
    """Whether the v2 gate home (`cargo bench --profile gate -p acpmux --bench v2`) wrote its god-vs-small rows.

    hq#11702: cmux#43403 (2026-11-15) added a gate line the home could not read; the home exited 2 before it wrote
    anything, the steps around it are continue-on-error, and the report said only "no input given" for nights. So
    the report names it in its first lines: `status` is "wrote" (exit 0 and a non-empty output), "exited N" (it
    wrote, but exited non-zero) or "no report" (no output), with the home's own error line. No exit given means the
    step did not run (`status` None)."""
    base = {"seconds": seconds, "limit": limit}
    if exit_code is None:
        return {"status": None, "exit": None, "error": None, "why": "the gate home was not run", **base}
    wrote = bool(output_path) and os.path.isfile(output_path) and os.path.getsize(output_path) > 0
    if exit_code == 0 and wrote:
        return {"status": "wrote", "exit": 0, "error": None, "why": None, **base}
    lines = [line.strip() for line in (stderr_text or "").splitlines() if line.strip()]
    own = [line for line in lines if line.startswith("v2 bench:")]  # the home's own error lines
    error = own[-1] if own else (lines[-1] if lines else None)
    if exit_code == 124:
        if limit and limit > 0:
            minutes = limit / 60
            minute_text = str(int(minutes)) if minutes.is_integer() else f"{minutes:.1f}"
            error = f"the gate home ran past {minute_text} minutes"
        else:
            error = "the gate home ran past its timeout"
        if lines:
            error += f"; last line: {error if not lines else lines[-1]}"
    elif exit_code == V2_HOME_UNFINISHED:
        error = "the gate home did not finish (killed or timed out)" + (f"; last line: {error}" if error else "")
    elif error is None:
        error = "it printed no error"
    if len(error) > V2_HOME_ERROR_MAX:
        error = error[:V2_HOME_ERROR_MAX - 3] + "..."
    return {"status": f"exited {exit_code}" if wrote else "no report", "exit": exit_code, "error": error,
            "why": None, **base}


def v2_home_timing(h: Dict[str, Any]) -> Optional[str]:
    seconds, limit = h.get("seconds"), h.get("limit")
    if not isinstance(seconds, (int, float)) or not isinstance(limit, (int, float)) or limit <= 0:
        return None
    if seconds <= limit * 0.7:
        return None
    minutes = limit / 60
    minute_text = str(int(minutes)) if minutes.is_integer() else f"{minutes:.1f}"
    return f"elapsed {seconds:g}s, over 70% of the {minute_text}-minute limit"


def v2_home_line(h: Dict[str, Any]) -> Optional[str]:
    """The report's first line for a failed home or one that ran close to its limit."""
    if h.get("status") is None:
        return None
    timing = v2_home_timing(h)
    suffix = f" ({timing})" if timing else ""
    if h.get("status") == "wrote":
        return f"**v2 gate home timing:** {timing}" if timing else None
    if h["status"] == "no report":
        return f"**v2 gates: no report.** The gate home wrote nothing (exit {h['exit']}): {h['error']}{suffix}"
    return f"**v2 gates: the gate home exited {h['exit']}** after writing its rows: {h['error']}{suffix}"


def anim_coverage(doc: Any, why: Optional[str]) -> Dict[str, Any]:
    value = None
    if isinstance(doc, dict):
        if isinstance(doc.get("coverage"), (int, float)):
            value = float(doc["coverage"])
        else:
            covered, total = doc.get("covered"), doc.get("total", doc.get("animated"))
            if isinstance(covered, (int, float)) and isinstance(total, (int, float)) and total > 0:
                value = covered / total
    if value is not None and value > 1:  # a percentage
        value /= 100.0
    return {"value": round(value, 4) if value is not None else None, "source": "anim-coverage" if value is not None else None,
            "why": None if value is not None else (why or "the coverage input has no coverage figure")}


# First-user journey

JOURNEY_SURFACES = ("web", "mac", "ios")
JOURNEY_MAX_AGE_H = 48  # a nightly that has not run for two nights is stale, not green
JOURNEY_TOP_REDS = 12


def journey_surface(doc: Any, why: Optional[str], t: dt.datetime) -> Dict[str, Any]:
    """One surface's results.json as counts: cells by outcome, reds by rule, the harnesses missing a test account."""
    out: Dict[str, Any] = {"surface": None, "cells": 0, "pass": 0, "red": 0, "needs_account": 0, "skip": 0,
                           "steps": 0, "reds_by_rule": {}, "red_cells": [], "top_reds": [], "missing_accounts": [],
                           "generated_at": None, "build": None, "run_url": None, "why": why}
    if why:
        return out
    if not isinstance(doc, dict) or not isinstance(doc.get("cells"), list):
        out["why"] = "the results have no cells list"
        return out
    surface = doc.get("surface")
    out.update(surface=surface if surface in JOURNEY_SURFACES else None, generated_at=doc.get("generated_at"), build=doc.get("build"),
               run_url=doc.get("run_url"))
    stamp = doc.get("generated_at")
    at = parse_time(stamp) if isinstance(stamp, str) else None
    if at is None:
        out["why"] = "the results have no generated_at"
        return out
    if t - at > dt.timedelta(hours=JOURNEY_MAX_AGE_H):
        out["why"] = f"stale: generated {doc.get('generated_at')}, over {JOURNEY_MAX_AGE_H} h old"
        return out
    rules: Dict[str, int] = {}
    for c in doc["cells"]:
        if not isinstance(c, dict):
            continue
        outcome = str(c.get("outcome") or "skip").replace("-", "_")
        out["cells"] += 1
        out[outcome if outcome in ("pass", "red", "needs_account", "skip") else "skip"] += 1
        steps = c.get("steps")
        out["steps"] += steps if isinstance(steps, int) and not isinstance(steps, bool) else 0
        raw_reds = c.get("reds")
        reds = [r for r in raw_reds if isinstance(r, dict)] if isinstance(raw_reds, list) else []
        if outcome == "red":
            out["red_cells"].append(str(c.get("cell")))
        for r in reds:
            rule = str(r.get("rule") or "unnamed")
            rules[rule] = rules.get(rule, 0) + 1
            if len(out["top_reds"]) < JOURNEY_TOP_REDS:
                out["top_reds"].append({"cell": str(c.get("cell")), "rule": rule, "where": str(r.get("where") or ""),
                                        "detail": " ".join(str(r.get("detail") or "").split())[:200]})
    out["reds_by_rule"] = dict(sorted(rules.items(), key=lambda kv: (-kv[1], kv[0])))
    missing = doc.get("missing_accounts")
    out["missing_accounts"] = sorted(str(h) for h in missing) if isinstance(missing, list) else []
    out["why"] = None
    return out


def first_user_journey(paths: List[str], t: dt.datetime) -> Dict[str, Any]:
    """Every given surface, keyed by its surface name (a path whose file is missing keys by its position)."""
    surfaces: Dict[str, Any] = {}
    for i, path in enumerate(paths):
        doc, why = load_json(path)
        try:
            row = journey_surface(doc, why, t)
        except Exception as e:  # an odd artifact costs its surface, never the report
            row = journey_surface(None, f"unreadable results: {type(e).__name__}: {e}", t)
        key = row["surface"] or f"input{i + 1}"
        surfaces[key if key not in surfaces else f"input{i + 1}"] = row
    live = [v for v in surfaces.values() if v["why"] is None]
    return {"surfaces": surfaces,
            "cells": sum(v["cells"] for v in live) if live else None,
            "red_cells": sum(v["red"] for v in live) if live else None,
            "reds": sum(sum(v["reds_by_rule"].values()) for v in live) if live else None,
            "why": None if live else ("no input given" if not paths else "no surface has fresh results")}


# CI health

CI_REPO = "manaflow-ai/cmux"
CI_COMMITS = 50
CI_PAGE = 5  # commits per GraphQL page: each carries up to 100 suites of up to 100 runs
CI_TOP_RED = 15
CI_CALL_TIMEOUT = 45  # seconds per read: 20 reads stay inside the job's limit
# A finished run counts as green or red; skipped, neutral, cancelled (superseded by a newer push) and still running
# runs say nothing about the check's health.
CI_GREEN = {"SUCCESS"}
CI_RED = {"FAILURE", "TIMED_OUT", "STARTUP_FAILURE", "ACTION_REQUIRED"}
CI_QUERY = """query($owner:String!,$name:String!,$expr:String!,$n:Int!,$after:String){
 repository(owner:$owner,name:$name){ object(expression:$expr){ ... on Commit {
  history(first:$n, after:$after){ pageInfo{endCursor hasNextPage} nodes{ oid committedDate
   checkSuites(first:100){ nodes{ app{slug} workflowRun{ workflow{name} }
     checkRuns(first:100, filterBy:{checkType:ALL}){ nodes{ name conclusion startedAt completedAt } } } } } } } } } }"""


def gh_graphql(query: str, variables: Dict[str, Any], run: Callable = subprocess.run) -> Dict[str, Any]:
    """One GraphQL read with gh: on CI_GH_TOKEN (the workflow's checks-read token) when set, else gh's own login."""
    cmd = ["gh", "api", "graphql", "-f", "query=" + query]
    env = None
    if os.environ.get("CI_GH_TOKEN"):
        env = {**os.environ, "GH_TOKEN": os.environ["CI_GH_TOKEN"]}
    elif "CI_GH_TOKEN" in os.environ:
        raise SourceError("no checks-read token (CI_GH_TOKEN is empty: the App mint failed or there is no App)")
    for k, v in variables.items():
        if v is not None:
            cmd += ["-F" if isinstance(v, int) else "-f", f"{k}={v}"]
    try:
        done = run(cmd, capture_output=True, text=True, timeout=CI_CALL_TIMEOUT, env=env)
    except (OSError, subprocess.SubprocessError) as e:
        raise SourceError(f"gh could not read the check runs: {e}") from e
    if done.returncode != 0:
        raise SourceError("gh could not read the check runs: " + " ".join((done.stderr or done.stdout).split())[:240])
    try:
        return json.loads(done.stdout or "{}")
    except ValueError as e:
        raise SourceError(f"gh returned no JSON for the check runs: {e}") from e


def gh_ci_history(repo: str, branch: str, commits: int, graphql: Callable = gh_graphql) -> List[Dict[str, Any]]:
    """The newest `commits` commits of `branch`, newest first, each with its check suites and every run attempt."""
    owner, name = repo.split("/", 1)
    out: List[Dict[str, Any]] = []
    after = None
    while len(out) < commits:
        r = graphql(CI_QUERY, {"owner": owner, "name": name, "expr": branch, "n": min(CI_PAGE, commits - len(out)), "after": after})
        obj = ((r.get("data") or {}).get("repository") or {}).get("object")
        if not obj:
            raise SourceError(f"{repo}@{branch} has no commit history to read ({(r.get('errors') or [{}])[0].get('message', 'no data')})")
        h = obj["history"]
        out += h.get("nodes") or []
        if not (h.get("pageInfo") or {}).get("hasNextPage"):
            break
        after = h["pageInfo"]["endCursor"]
    return out[:commits]


def ci_branch_health(commits: List[Dict[str, Any]]) -> Dict[str, Any]:
    """green_share and flake_rate of one branch's commits (newest first). A check is `workflow / job`, or the app's
    name for a check that no workflow runs. Its attempts on one commit (re-runs, and a dispatch on the same commit)
    are read in start order: the last finished one is the commit's result, and a red before a later green on the
    same commit is a flake."""
    per_check: Dict[str, Dict[str, Any]] = {}
    pairs = flaky = 0
    flaky_checks: Dict[str, int] = {}
    for c in commits:
        attempts: Dict[str, List[Dict[str, Any]]] = {}
        for s in ((c.get("checkSuites") or {}).get("nodes") or []):
            wf = ((s.get("workflowRun") or {}).get("workflow") or {}).get("name") or ((s.get("app") or {}).get("slug") or "?")
            for run in ((s.get("checkRuns") or {}).get("nodes") or []):
                attempts.setdefault(f"{wf} / {run.get('name')}", []).append(run)
        for check, runs in attempts.items():
            done = [r for r in sorted(runs, key=lambda r: r.get("startedAt") or r.get("completedAt") or "")
                    if r.get("conclusion") in CI_GREEN | CI_RED]
            if not done:
                continue
            pairs += 1
            final = done[-1]["conclusion"]
            if final in CI_GREEN and any(r["conclusion"] in CI_RED for r in done[:-1]):
                flaky += 1
                flaky_checks[check] = flaky_checks.get(check, 0) + 1
            st = per_check.setdefault(check, {"runs": 0, "red": 0, "newest": None})
            st["runs"] += 1
            st["red"] += final in CI_RED
            if st["newest"] is None:  # commits come newest first
                st["newest"] = "green" if final in CI_GREEN else "red"
    green = sum(1 for v in per_check.values() if v["newest"] == "green")
    red_now = sorted((k for k, v in per_check.items() if v["newest"] == "red"),
                     key=lambda k: (-per_check[k]["red"], -per_check[k]["red"] / per_check[k]["runs"], k))
    return {"commits": len(commits),
            "from": commits[-1].get("committedDate") if commits else None,
            "to": commits[0].get("committedDate") if commits else None,
            "head_sha": commits[0].get("oid") if commits else None,
            "checks": len(per_check), "green_checks": green,
            "green_share": round(green / len(per_check), 4) if per_check else None,
            "pairs": pairs, "flaky_pairs": flaky,
            "flake_rate": round(flaky / pairs, 4) if pairs else None,
            "red_now": [{"check": k, "red": per_check[k]["red"], "runs": per_check[k]["runs"]} for k in red_now[:CI_TOP_RED]],
            "red_now_count": len(red_now),
            "flaky": [{"check": k, "flaky": n} for k, n in sorted(flaky_checks.items(), key=lambda kv: (-kv[1], kv[0]))[:CI_TOP_RED]]}


def ci_health(branches: List[str], commits: int, repo: str, history: Optional[Callable] = None) -> Dict[str, Any]:
    """CI health over the base branches: the two headline numbers pool every branch's checks and pairs."""
    if not branches or history is None:
        return {"green_share": None, "flake_rate": None, "branches": {}, "source": None, "why": "no --ci-branches given"}
    per: Dict[str, Any] = {}
    whys = []
    for b in branches:
        try:
            per[b] = ci_branch_health(history(repo, b, commits))
        except Exception as e:  # any odd reply costs this branch's numbers, never the report
            why = str(e) if isinstance(e, SourceError) else f"unreadable check runs: {type(e).__name__}: {e}"
            per[b] = {"why": why}
            whys.append(f"{b}: {why}")
    read = [v for v in per.values() if "why" not in v]
    checks = sum(v["checks"] for v in read)
    pairs = sum(v["pairs"] for v in read)
    return {"source": "github-checks" if read else None, "repo": repo, "commits_per_branch": commits,
            "green_share": round(sum(v["green_checks"] for v in read) / checks, 4) if checks else None,
            "flake_rate": round(sum(v["flaky_pairs"] for v in read) / pairs, 4) if pairs else None,
            "checks": checks, "pairs": pairs, "branches": per,
            "why": "; ".join(whys) if whys and not read else (None if read else "no check runs were read")}


# Nightly speed

def gh_speed_history(repo: str = HQ_REPO, run: Callable = subprocess.run) -> Dict[str, Any]:
    """The speed issue's hidden history document (nightly_speed.py history_doc)."""
    cmd = ["gh", "issue", "list", "--repo", repo, "--state", "open", "--search", f'"{SPEED_TITLE}" in:title',
           "--json", "number,title,body", "--limit", "10"]
    try:
        done = run(cmd, capture_output=True, text=True, timeout=60)
    except (OSError, subprocess.SubprocessError) as e:
        raise SourceError(f"gh could not list the speed issue: {e}") from e
    if done.returncode != 0:
        raise SourceError(f"gh could not list the speed issue: {(done.stderr or done.stdout).strip()[-200:]}")
    try:
        issues = json.loads(done.stdout or "[]")
    except ValueError as e:
        raise SourceError(f"gh returned no JSON for the speed issue: {e}") from e
    own = [i for i in issues if i.get("title") == SPEED_TITLE and SPEED_MARK in (i.get("body") or "")]
    if not own:
        raise SourceError(f"no open {repo} issue \"{SPEED_TITLE}\" (nightly-speed.yml has not written it)")
    body = min(own, key=lambda i: i["number"])["body"]
    try:
        z = SPEED_HISTORY_Z_RE.search(body)
        if z:
            inflate = zlib.decompressobj()
            raw = inflate.decompress(base64.b64decode(z.group(1), validate=True), SPEED_INFLATE_CAP)
            doc = None if inflate.unconsumed_tail or not inflate.eof else json.loads(raw)
        else:
            m = SPEED_HISTORY_RE.search(body)
            doc = json.loads(m.group(1)) if m else None
    except (ValueError, zlib.error, RecursionError):
        doc = None
    if not isinstance(doc, dict) or not isinstance(doc.get("records"), list):
        raise SourceError("the speed issue has no readable history")
    return doc


def speed_num(v: Any) -> bool:
    """A number of minutes (nightly_speed.py is_num): no bool, NaN, infinity, or integer too large for a float."""
    return isinstance(v, (int, float)) and not isinstance(v, bool) and -1e9 < v < 1e9


def quantile(values: List[float], p: float) -> Optional[float]:
    """Linear interpolation between closest ranks (nightly_speed.py's, so the two agree)."""
    v = sorted(values)
    if not v:
        return None
    k = p * (len(v) - 1)
    lo = int(k)
    hi = min(lo + 1, len(v) - 1)
    return round(v[lo] + (v[hi] - v[lo]) * (k - lo), 2)


def nightly_speed(doc: Any, why: Optional[str], since: dt.datetime) -> Dict[str, Any]:
    """Nightlies whose feed upload is in the window, against the budget."""
    empty = {"source": None, "published": 0, "p50_min": None, "p95_min": None, "over_budget": None,
             "budget_min": SPEED_BUDGET_MIN, "largest_stage": None, "largest_stage_p50_min": None}
    # The document is text in an issue: valid JSON of another shape is no history and a value of another type is
    # skipped, never an exception in the report.
    if not isinstance(doc, dict) or not isinstance(doc.get("records"), list):
        return {**empty, "why": why or "no speed history"}
    budget = doc.get("budget_min") if speed_num(doc.get("budget_min")) else SPEED_BUDGET_MIN
    recs = [r for r in doc["records"] if isinstance(r, dict) and isinstance(r.get("feed_at"), str)
            and (parse_time(r["feed_at"]) or since) > since]
    mtf = [r["merge_to_feed"] for r in recs if speed_num(r.get("merge_to_feed"))]
    # The top-level stages only (a step inside a stage, or a job wall, would double count).
    top = [k for k in doc.get("top_stages") or [] if isinstance(k, str)] if isinstance(doc.get("top_stages"), list) else []
    p50s = {}
    for k in top:
        vals = [r["stages"][k] for r in recs if isinstance(r.get("stages"), dict) and speed_num(r["stages"].get(k))]
        if vals:
            p50s[k] = quantile(vals, 0.5)
    largest = max(p50s, key=lambda k: p50s[k]) if p50s else None
    return {"source": "nightly-speed-issue", "published": len(recs), "p50_min": quantile(mtf, 0.5),
            "p95_min": quantile(mtf, 0.95), "over_budget": sum(1 for v in mtf if v > budget), "budget_min": budget,
            "largest_stage": largest, "largest_stage_p50_min": p50s.get(largest) if largest else None,
            "why": None if mtf else "no nightly with a landing time was published in the window"}


# The report

def build_report(hours: int, t: dt.datetime, sentry_token: Optional[str], perf_state: Optional[str],
                 god_small_path: Optional[str], anim_path: Optional[str],
                 sentry_getter: Optional[Callable] = None,
                 hang_watch: Callable[[dt.datetime], List[Dict[str, Any]]] = gh_hang_watch_issues,
                 ci_branches: Optional[List[str]] = None, ci_commits: int = CI_COMMITS, ci_repo: str = CI_REPO,
                 ci_history: Optional[Callable] = None,
                 speed_history: Optional[Callable[[], Dict[str, Any]]] = None,
                 journey_paths: Optional[List[str]] = None,
                 v2_home_state: Optional[Dict[str, Any]] = None) -> Dict[str, Any]:
    since = t - dt.timedelta(hours=hours)
    get = sentry_getter or (lambda path, params: sentry_get(path, params, sentry_token or ""))
    sentry_why = None if sentry_token or sentry_getter else "no SENTRY_AUTH_TOKEN"
    crash_free: Dict[str, Any] = {"value": None, "sessions": 0, "by_environment": {}, "source": None, "why": sentry_why}
    crashes: Optional[Dict[str, Any]] = None
    if sentry_why is None:
        # Two reads, each with its own reason: a token that can read issues but not sessions still counts crashes.
        try:
            crash_free = sentry_crash_free(get, hours)
        except SourceError as e:
            crash_free["why"] = str(e)
        try:
            crashes = sentry_crashes(get, hours, since)
        except SourceError as e:
            sentry_why = str(e)
    if crashes is None:
        try:
            crashes = hang_watch_crashes(hang_watch(since), since)
            crashes["sentry_why"] = sentry_why
        except SourceError as e:
            crashes = {"source": None, "total": None, "signatures": [], "by_channel": {}, "by_kind": {},
                       "why": f"Sentry: {sentry_why}; hang-watch: {e}"}
    state, state_why = load_json(perf_state)
    god, god_why = load_json(god_small_path)
    anim, anim_why = load_json(anim_path)
    speed_doc, speed_why = None, "no speed history source given"
    if speed_history is not None:
        try:
            speed_doc, speed_why = speed_history(), None
        except SourceError as e:
            speed_why = str(e)
        except Exception as e:  # an odd reply costs this metric, never the report
            speed_why = f"unreadable speed history: {type(e).__name__}: {e}"
    return {"schema": SCHEMA, "generated_at": iso(t), "window_hours": hours, "since": iso(since),
            "head_sha": os.environ.get("GITHUB_SHA") or None,
            "crash_free_session_rate": crash_free, "crashes": crashes,
            "interaction_p95_ms": interaction_p95(state, state_why),
            "god_vs_small": god_vs_small(god, god_why),
            "v2_home": v2_home_state or v2_home(None, None, None),
            "animation_token_coverage": anim_coverage(anim, anim_why),
            "ci_health": ci_health(ci_branches or [], ci_commits, ci_repo, ci_history),
            "nightly_speed": nightly_speed(speed_doc, speed_why, since),
            "first_user_journey": first_user_journey(journey_paths or [], t)}


def public_report(r: Dict[str, Any]) -> Dict[str, Any]:
    """The report without what names a crash (signature ids, titles, links, Sentry's messages): for this public
    repository's artifact. The full report goes only to the private sticky issue."""
    out = json.loads(json.dumps(r))
    cr = out.get("crashes") or {}
    for key in ("signatures", "error_signatures"):
        cr.pop(key, None)
    # Session counts are usage numbers: the rate is public, how many sessions it is over is not.
    cf = out.get("crash_free_session_rate") or {}
    cf.pop("sessions", None)
    for env in (cf.get("by_environment") or {}).values():
        env.pop("sessions", None)
    # A journey red's cell, screen and text name what the person saw (and the Mac walk's run is private): counts only.
    for v in ((out.get("first_user_journey") or {}).get("surfaces") or {}).values():
        for key in ("top_reds", "red_cells", "run_url", "build"):
            v.pop(key, None)
    return out


def read_text(path: Optional[str]) -> Optional[str]:
    if not path:
        return None
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            return f.read()
    except OSError:
        return None


def pct(v: Optional[float]) -> str:
    return "n/a" if v is None else f"{v * 100:.2f}%"


def headline(r: Dict[str, Any], public: bool = False) -> Dict[str, str]:
    cf = r["crash_free_session_rate"]
    cr = r["crashes"]
    p = r["interaction_p95_ms"]
    g = r["god_vs_small"]
    a = r["animation_token_coverage"]
    ci = r.get("ci_health") or {"why": "not in this report"}
    fj = r.get("first_user_journey") or {"why": "not in this report"}
    sp = r.get("nightly_speed") or {"why": "not in this report"}
    return {
        "Crash-free sessions": (pct(cf["value"]) + ("" if public else f" of {cf.get('sessions')}")) if cf["value"] is not None else f"n/a ({cf['why']})",
        "Crashes and hangs": (f"{cr['total']} ({', '.join(f'{k} {v}' for k, v in sorted(cr['by_channel'].items())) or 'none'}; "
                              f"{cr.get('new_signatures', 0)} new, {cr.get('returning_signatures', 0)} returning signatures; "
                              f"from {cr['source']})") if cr.get("total") is not None else f"n/a ({cr.get('why')})",
        "Interaction p95": (f"worst {p['worst_p95_ms']} ms over {len(p['rows'])} rows, {len(p['over_budget'])} over budget"
                            if p["rows"] else f"n/a ({p['why']})"),
        "God vs small": (f"worst {g['worst_ratio']}x (limit {g['limit']}x), {len(g['failing'])} over"
                         if g["rows"] else f"n/a ({g['why']})"),
        "v2 gate home": v2_home_cell(r.get("v2_home") or {}),
        "Animation token coverage": pct(a["value"]) if a["value"] is not None else f"n/a ({a['why']})",
        "CI checks green on base": (f"{pct(ci['green_share'])} of {ci['checks']} checks, newest run on "
                                    + ", ".join(b for b, v in ci["branches"].items() if "why" not in v) if ci.get("green_share") is not None else f"n/a ({ci.get('why')})"),
        "CI flake rate": (f"{pct(ci['flake_rate'])} of {ci['pairs']} commit-check pairs failed then passed on the same commit"
                          if ci.get("flake_rate") is not None else f"n/a ({ci.get('why')})"),
        "First-user journey": (f"{fj['red_cells']} red of {fj['cells']} cells, {fj['reds']} reds ("
                               + ", ".join(f"{k} {'n/a' if v['why'] else str(v['red']) + '/' + str(v['cells'])}"
                                           for k, v in fj["surfaces"].items()) + ")"
                               if fj.get("cells") is not None else f"n/a ({fj.get('why')})"),
        "Nightly merge to feed": speed_line(sp),
    }


def v2_home_cell(h: Dict[str, Any]) -> str:
    if h.get("status") is None:
        return f"n/a ({h.get('why') or 'not in this report'})"
    return h["status"] if h["status"] == "wrote" else f"{h['status']} (exit {h['exit']}: {h['error']})"


def speed_line(sp: Dict[str, Any]) -> str:
    if sp.get("p50_min") is None:
        return f"n/a ({sp.get('why')})"
    line = (f"p50 {sp['p50_min']:.1f} min, p95 {sp['p95_min']:.1f} min (budget p95 under {sp['budget_min']:.0f}); "
            f"{sp['over_budget']} of {sp['published']} published over budget")
    if sp.get("largest_stage"):
        line += f"; largest stage {sp['largest_stage']} p50 {sp['largest_stage_p50_min']:.1f} min"
    return line


def render_markdown(r: Dict[str, Any], public: bool) -> str:
    out = [f"## cmux NEXT quality, {r['window_hours']} h to {r['generated_at']}", ""]
    first = v2_home_line(r.get("v2_home") or {})
    if first:
        out += [first, ""]
    out += ["| Metric | Value |", "| --- | --- |"]
    out += [f"| {k} | {v} |" for k, v in headline(r, public).items()]
    cr = r["crashes"]
    if cr.get("source") == "hang-watch" and cr.get("sentry_why"):
        out += ["", f"Sentry was not read ({cr['sentry_why']}); crash counts are hang-watch's reports from the hosts it "
                    "runs on, not every user's, and there is no crash-free rate without Sentry's sessions."]
    if not public and cr.get("signatures"):
        out += ["", f"### Top signatures ({cr['source']})", "", "| Signature | Kind | Count | NIGHTLY | DEV | New |",
                "| --- | --- | --- | --- | --- | --- |"]
        for s in cr["signatures"]:
            name = f"[{s['id']}]({s['url']})" if s.get("url") else s["id"]
            title = s["title"].replace("|", "\\|")
            state = "new" if s["new"] else ("came back" if s.get("came_back") else "returning")
            out.append(f"| {name} {title} | {s['kind']} | {s['count']} | {s['counts'].get('NIGHTLY', 0)} | "
                       f"{s['counts'].get('DEV', 0)} | {state} |")
    if cr.get("errors"):
        out += ["", f"Other error events (not counted above): {cr['errors']}."]
    p = r["interaction_p95_ms"]
    if p.get("newest_at"):
        out += ["", f"Perf rows measured up to {p['newest_at']}" + (f"; held as regressed or unconfirmed: {len(p['held'])}" if p.get("held") else "") + "."]
    if p["over_budget"]:
        out += ["", "Interaction rows over budget: " + ", ".join(
            f"`{n}` {p['rows'][n]['p95']} ms (budget {p['rows'][n]['budget']})" for n in p["over_budget"][:10])]
    g = r["god_vs_small"]
    if g["failing"]:
        out += ["", f"God over {g['limit']}x small: " + ", ".join(f"`{n}`" for n in g["failing"][:10])]
    skipped = [row for row in g["rows"] if row.get("status") == "skipped"]
    if skipped:
        out += ["", "God-vs-small rows skipped: " + ", ".join(
            f"`{row['name']}`" + (f" ({row['reason']})" if row.get("reason") else "") for row in skipped)]
    failed = [row for row in g["rows"] if row.get("status") == "failed"]
    if failed:
        out += ["", "God-vs-small rows failed: " + ", ".join(
            f"`{row['name']}`" + (f" ({row['reason']})" if row.get("reason") else "") for row in failed)]
    if g.get("errors"):
        out += ["", "God-vs-small errors (lines the v2 gate home placed on no row): "
                + "; ".join(g["errors"])]
    out += ci_markdown(r.get("ci_health") or {})
    out += journey_markdown(r.get("first_user_journey") or {}, public)
    return "\n".join(out) + "\n"


def ci_markdown(ci: Dict[str, Any]) -> List[str]:
    if not ci.get("branches"):
        return []
    out = ["", "### CI health", "", "| Branch | Commits | Green checks | Flaky pairs | Red now |", "| --- | --- | --- | --- | --- |"]
    for b, v in ci["branches"].items():
        if "why" in v:
            out.append(f"| {b} | n/a ({' '.join(str(v['why']).split()).replace('|', '/')}) | | | |")
            continue
        out.append(f"| {b} | {v['commits']} ({v['from']} to {v['to']}) | {v['green_checks']}/{v['checks']} ({pct(v['green_share'])}) | "
                   f"{v['flaky_pairs']}/{v['pairs']} ({pct(v['flake_rate'])}) | {v['red_now_count']} |")
    for b, v in ci["branches"].items():
        if v.get("red_now"):
            out += ["", f"Red now on {b}, most often red first (red of finished commits in the window): " + ", ".join(
                f"`{x['check'].replace('|', '/')}` {x['red']}/{x['runs']}" for x in v["red_now"])]
        if v.get("flaky"):
            out += ["", f"Flaky on {b} (commits where it failed, then passed): " + ", ".join(
                f"`{x['check'].replace('|', '/')}` {x['flaky']}" for x in v["flaky"])]
    return out


def journey_markdown(fj: Dict[str, Any], public: bool) -> List[str]:
    if not fj.get("surfaces"):
        return []
    out = ["", "### First-user journey", "", "| Surface | Cells | Pass | Red | Needs account | Steps | Reds by rule | Run |",
           "| --- | --- | --- | --- | --- | --- | --- | --- |"]
    for k, v in fj["surfaces"].items():
        if v["why"]:
            out.append(f"| {k} | n/a ({' '.join(str(v['why']).split()).replace('|', '/')}) | | | | | | |")
            continue
        rules = ", ".join(f"{rule} {n}" for rule, n in v["reds_by_rule"].items()) or "none"
        run = f"[run]({v['run_url']})" if v.get("run_url") and not public else ""
        out.append(f"| {k} | {v['cells']} | {v['pass']} | {v['red']} | {v['needs_account']} | {v['steps']} | {rules} | {run} |")
    missing = sorted({h for v in fj["surfaces"].values() for h in v.get("missing_accounts") or []})
    if missing:
        out += ["", "No test account yet, so their signed-in cells are not walked: " + ", ".join(f"`{h}`" for h in missing)]
    if not public:
        top = [x for v in fj["surfaces"].values() for x in v.get("top_reds") or []]
        if top:
            out += ["", "Reds (first of each surface's list): " + "; ".join(
                f"`{x['cell']}` {x['rule']} at {x['where']}: {x['detail']}".replace("|", "/") for x in top[:JOURNEY_TOP_REDS])]
    return out


def history_row(r: Dict[str, Any]) -> Dict[str, Any]:
    cr = r["crashes"]
    return {"at": r["generated_at"][:10], "crash_free": r["crash_free_session_rate"]["value"],
            "sessions": r["crash_free_session_rate"]["sessions"], "crashes": cr.get("total"),
            "crash_source": cr.get("source"), "nightly": (cr.get("by_channel") or {}).get("NIGHTLY"),
            "dev": (cr.get("by_channel") or {}).get("DEV"), "new_sigs": cr.get("new_signatures"),
            "worst_p95_ms": r["interaction_p95_ms"].get("worst_p95_ms"),
            "over_budget": len(r["interaction_p95_ms"]["over_budget"]),
            "god_ratio": r["god_vs_small"]["worst_ratio"], "anim": r["animation_token_coverage"]["value"],
            "ci_green": (r.get("ci_health") or {}).get("green_share"), "ci_flake": (r.get("ci_health") or {}).get("flake_rate"),
            "speed_p95": (r.get("nightly_speed") or {}).get("p95_min"),
            "journey_red": (r.get("first_user_journey") or {}).get("red_cells"),
            "journey_cells": (r.get("first_user_journey") or {}).get("cells"),
            # cmuxterm-hq NOW reads this for quality.v2_home_blind_h, the hours since a night's gate home wrote.
            "v2_home": (r.get("v2_home") or {}).get("status"),
            # The marked v2 gates that failed (no measure; cmux#70626's acpmux-lib OOM): a night with any is not done.
            "v2_failed": sum(1 for g in (r.get("god_vs_small") or {}).get("rows") or []
                             if isinstance(g, dict) and g.get("status") == "failed")}


def sticky_history(old_body: str) -> List[Dict[str, Any]]:
    m = HISTORY_RE.search(old_body or "")
    try:
        history = json.loads(m.group(1)) if m else []
    except (TypeError, ValueError):
        history = []
    return [h for h in history if isinstance(h, dict)] if isinstance(history, list) else []


def row_done(h: Dict[str, Any]) -> bool:
    """A night's row is done when its gate home wrote and no marked v2 gate failed. 2026-12-01: the 00:20Z run
    wrote its home with the acpmux-lib gates failed (OOM), and done-today then skipped every later nightly-next run
    that day, the fix's included. A row from before v2_failed was recorded is not done, so it is measured again."""
    return h.get("v2_home") == "wrote" and h.get("v2_failed") == 0


def sticky_done_today(old_body: str, today: str) -> bool:
    return any(h.get("at") == today and row_done(h) for h in sticky_history(old_body))


def sticky_body(r: Dict[str, Any], md: str, old_body: str) -> str:
    """The sticky issue's body: the newest report, then one row per night (newest first), the rows also kept as JSON
    in a comment so the next night appends to them."""
    history = sticky_history(old_body)
    row = history_row(r)
    history = [h for h in history if isinstance(h, dict) and h.get("at") != row["at"]] + [row]
    history = history[-HISTORY_KEEP:]
    lines = ["| Night | Crash-free | Crashes (NIGHTLY/DEV) | New sigs | Worst p95 ms | Over budget | God/small | Anim coverage | CI green | CI flake | Merge to feed p95 min | Journey red cells |",
             "| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |"]
    for h in reversed(history):
        crashes = "n/a" if h.get("crashes") is None else f"{h['crashes']} ({h.get('nightly') or 0}/{h.get('dev') or 0}, {h.get('crash_source')})"
        lines.append(f"| {h['at']} | {pct(h.get('crash_free'))} | {crashes} | {h.get('new_sigs') if h.get('new_sigs') is not None else 'n/a'} | "
                     f"{h.get('worst_p95_ms') if h.get('worst_p95_ms') is not None else 'n/a'} | {h.get('over_budget')} | "
                     f"{h.get('god_ratio') if h.get('god_ratio') is not None else 'n/a'}"
                     f"{'' if h.get('v2_home') in (None, 'wrote') else ' (v2 home: ' + str(h['v2_home']) + ')'} | "
                     f"{pct(h.get('anim'))} | "
                     f"{pct(h.get('ci_green'))} | {pct(h.get('ci_flake'))} | "
                     f"{h.get('speed_p95') if h.get('speed_p95') is not None else 'n/a'} | "
                     f"{'n/a' if h.get('journey_red') is None else str(h['journey_red']) + '/' + str(h.get('journey_cells'))} |")
    return (f"{STICKY_MARK}\nWritten each night by cmux `.github/workflows/cmux-next-quality-report.yml` "
            f"(`scripts/cmux-next/quality-report.py`). Do not edit: the next night replaces this body.\n\n{md}\n"
            f"## Over time\n\n" + "\n".join(lines) + f"\n\n<!-- quality-history: {json.dumps(history, separators=(',', ':'))} -->\n")


def write_sticky(r: Dict[str, Any], md: str, repo: str, run: Callable = subprocess.run) -> str:
    found = run(["gh", "issue", "list", "--repo", repo, "--state", "open", "--search", f'"{STICKY_TITLE}" in:title',
                 "--json", "number,title,body", "--limit", "10"], capture_output=True, text=True, timeout=60)
    if found.returncode != 0:
        raise SourceError(f"gh could not list {repo} issues: {(found.stderr or found.stdout).strip()[-200:]}")
    own = [i for i in json.loads(found.stdout or "[]") if i.get("title") == STICKY_TITLE and STICKY_MARK in (i.get("body") or "")]
    if own:
        old_body = own[0].get("body") or ""
        row = history_row(r)
        if any(h.get("at") == row["at"] and row_done(h) for h in sticky_history(old_body)) and not row_done(row):
            print(f"quality-report: kept the sticky's {row['at']} done v2 home row; this run's home did not write or a gate failed")
            return f"#{own[0]['number']}"
    body = sticky_body(r, md, own[0]["body"] if own else "")
    if own:
        cmd = ["gh", "issue", "edit", str(own[0]["number"]), "--repo", repo, "--body-file", "-"]
    else:
        cmd = ["gh", "issue", "create", "--repo", repo, "--title", STICKY_TITLE, "--body-file", "-"]
    done = run(cmd, input=body, capture_output=True, text=True, timeout=60)
    if done.returncode != 0:
        raise SourceError(f"gh could not write the sticky issue: {(done.stderr or done.stdout).strip()[-200:]}")
    return f"#{own[0]['number']}" if own else (done.stdout or "").strip()


def sticky_done_from_repo(repo: str, today: str, run: Callable = subprocess.run) -> bool:
    found = run(["gh", "issue", "list", "--repo", repo, "--state", "open", "--search", f'"{STICKY_TITLE}" in:title',
                 "--json", "number,title,body", "--limit", "10"], capture_output=True, text=True, timeout=60)
    if found.returncode != 0:
        raise SourceError(f"gh could not list {repo} issues: {(found.stderr or found.stdout).strip()[-200:]}")
    own = [i for i in json.loads(found.stdout or "[]") if i.get("title") == STICKY_TITLE and STICKY_MARK in (i.get("body") or "")]
    return bool(own and sticky_done_today(own[0].get("body") or "", today))


def fetch_journey(repo: str, workflow: str, artifact: str, dest: str, run: Callable = subprocess.run,
                  tries: int = 5) -> str:
    """Download the newest of the workflow's last `tries` finished runs that kept `artifact` into DEST (gh, on
    GH_TOKEN). A red run still carries results (its reds are why it is red), so the conclusion is not filtered."""
    listed = run(["gh", "run", "list", "--repo", repo, "--workflow", workflow, "--status", "completed",
                  "--json", "databaseId,createdAt", "--limit", str(tries)], capture_output=True, text=True, timeout=60)
    if listed.returncode != 0:
        raise SourceError(f"gh could not list {workflow} runs: {(listed.stderr or listed.stdout).strip()[-200:]}")
    for r in json.loads(listed.stdout or "[]"):
        got = run(["gh", "run", "download", str(r["databaseId"]), "--repo", repo, "--name", artifact, "--dir", dest],
                  capture_output=True, text=True, timeout=120)
        if got.returncode == 0:
            return str(r["databaseId"])
    raise SourceError(f"none of the last {tries} {workflow} runs kept the artifact {artifact}")


def main(argv: Optional[List[str]] = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    rep = sub.add_parser("report", help="compute the report")
    rep.add_argument("--hours", type=int, default=24)
    rep.add_argument("--perf-state", help="perf-cron state.json (perf-cron.py fetch-state)")
    rep.add_argument("--god-small", help="the god-vs-small gate's JSON")
    rep.add_argument("--v2-home-exit", type=int, help="the v2 gate home's exit code (-1: it did not finish)")
    rep.add_argument("--v2-home-stderr", help="the v2 gate home's stderr, for its error line")
    rep.add_argument("--v2-home-output", help="the file the v2 gate home was asked to write")
    rep.add_argument("--v2-home-seconds", type=float, help="seconds spent in the v2 gate home")
    rep.add_argument("--v2-home-limit", type=float, help="the v2 gate home's timeout in seconds")
    rep.add_argument("--anim-coverage", help="the animation token coverage JSON")
    rep.add_argument("--ci-branches", default="", help="comma-separated base branches for the CI health section")
    rep.add_argument("--ci-commits", type=int, default=CI_COMMITS, help="commits read per branch")
    rep.add_argument("--ci-repo", default=CI_REPO)
    rep.add_argument("--first-user-journey", action="append", default=[], metavar="RESULTS",
                     help="a first-user journey surface's results.json (repeatable)")
    rep.add_argument("--speed", action="store_true", help="read the nightly speed history from the cmuxterm-hq issue")
    rep.add_argument("--json", required=True, help="the metrics JSON, signature names included (private)")
    rep.add_argument("--public-json", help="the metrics JSON without signature names (public)")
    rep.add_argument("--md", help="the full report (signature names)")
    rep.add_argument("--public-md", help="the numbers only")
    st = sub.add_parser("sticky", help="write the report into the sticky cmuxterm-hq issue")
    st.add_argument("--report", required=True)
    st.add_argument("--md", required=True)
    st.add_argument("--repo", default=HQ_REPO)
    done = sub.add_parser("done-today", help="say whether today's sticky row has a written v2 gate home")
    done.add_argument("--repo", default=HQ_REPO)
    fj = sub.add_parser("fetch-journey", help="download a first-user journey surface's newest results artifact")
    fj.add_argument("--repo", required=True)
    fj.add_argument("--workflow", required=True)
    fj.add_argument("--artifact", required=True)
    fj.add_argument("--dir", required=True)
    fj.add_argument("--tries", type=int, default=5, help="finished runs looked at, newest first")
    mg = sub.add_parser("merge-god-small", help="merge god-vs-small inputs, rows and errors, into one")
    mg.add_argument("--out", required=True)
    mg.add_argument("inputs", nargs="+")
    args = ap.parse_args(argv)
    if args.cmd == "merge-god-small":
        with open(args.out, "w", encoding="utf-8") as f:
            json.dump(merge_god_small(args.inputs), f)
        return 0
    if args.cmd == "fetch-journey":
        try:
            print(f"quality-report: {args.artifact} from run {fetch_journey(args.repo, args.workflow, args.artifact, args.dir, tries=args.tries)}")
        except SourceError as e:
            print(f"quality-report: {e}", file=sys.stderr)
            return 1
        return 0
    if args.cmd == "report":
        branches = [b.strip() for b in args.ci_branches.split(",") if b.strip()]
        r = build_report(args.hours, now_utc(), os.environ.get("SENTRY_AUTH_TOKEN") or None, args.perf_state,
                         args.god_small, args.anim_coverage, ci_branches=branches, ci_commits=args.ci_commits,
                         ci_repo=args.ci_repo, ci_history=gh_ci_history if branches else None,
                         speed_history=gh_speed_history if args.speed else None,
                         journey_paths=args.first_user_journey,
                         v2_home_state=v2_home(args.v2_home_exit, read_text(args.v2_home_stderr), args.v2_home_output,
                                               args.v2_home_seconds, args.v2_home_limit))
        for path, doc in ((args.json, r), (args.public_json, public_report(r) if args.public_json else None)):
            if path:
                with open(path, "w", encoding="utf-8") as f:
                    json.dump(doc, f, indent=2, sort_keys=True)
                    f.write("\n")
        for path, public in ((args.md, False), (args.public_md, True)):
            if path:
                with open(path, "w", encoding="utf-8") as f:
                    f.write(render_markdown(r, public))
        print(json.dumps(headline(r, public=True), indent=2))  # the job log is public
        return 0
    if args.cmd == "done-today":
        try:
            value = sticky_done_from_repo(args.repo, now_utc().date().isoformat())
        except (OSError, SourceError, TypeError, ValueError) as e:
            print(f"quality-report: today's sticky row could not be read: {e}", file=sys.stderr)
            value = False
        print("true" if value else "false")
        return 0
    with open(args.report, encoding="utf-8") as f:
        r = json.load(f)
    with open(args.md, encoding="utf-8") as f:
        md = f.read()
    try:
        print(f"quality-report: sticky issue {write_sticky(r, md, args.repo)}")
    except SourceError as e:
        print(f"quality-report: {e}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
