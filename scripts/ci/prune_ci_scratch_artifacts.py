#!/usr/bin/env python3
"""Prune CI scratch artifacts (`app-host-products-v1-*`, `cmux-continuation-tools-*`) older than 1 day.

    prune_ci_scratch_artifacts.py --repo OWNER/NAME [--delete] [--max-deletes N] [--max-age-days D]

Queries only the producer workflows (`ci.yml`, `ci-macos.yml`, `auto-resume-nightly-notarization.yml`)
using a bounded `created=since..cutoff` range so high-frequency workflows (hundreds of runs/day)
jump straight to >1d runs without burning pages on fresh runs. Keeps the newest live artifact per
workflow and per name/prefix, and skips any release or tag runs. Uses GITHUB_TOKEN (`actions: write`).
"""
from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

API = "https://api.github.com"
SCRATCH_PREFIXES = ("app-host-products-v1-", "cmux-continuation-tools-")
PRODUCER_WORKFLOWS = ("ci.yml", "ci-macos.yml", "auto-resume-nightly-notarization.yml")
DEFAULT_MAX_AGE_DAYS = 1.0
LOOKBACK_DAYS = 14
QUOTA_FLOOR = 50
DELETE_INTERVAL = 0.4
TAG_BRANCH_RE = re.compile(r"^(v\d|release[-/]|nightly[-/]|tags/)", re.I)


class Unavailable(Exception):
    """GitHub 5xx or rate limit: stop cleanly and let the next 6 h run continue."""


class SlowDown(Unavailable):
    """GitHub secondary rate limit."""


class GitHub:
    def __init__(self, repo: str, token: str):
        self.repo, self.token = repo, token
        self.calls = 0
        self.remaining: int | None = None

    def request(self, method: str, path: str, query: dict | None = None):
        url = f"{API}/repos/{self.repo}{path}" + (f"?{urllib.parse.urlencode(query)}" if query else "")
        req = urllib.request.Request(
            url,
            method=method,
            headers={
                "Authorization": f"Bearer {self.token}",
                "Accept": "application/vnd.github+json",
                "X-GitHub-Api-Version": "2022-11-28",
            },
        )
        self.calls += 1
        try:
            with urllib.request.urlopen(req, timeout=60) as resp:
                body = resp.read()
                remaining = resp.headers.get("X-RateLimit-Remaining")
        except urllib.error.HTTPError as err:
            if err.code == 429 or (
                err.code == 403
                and (err.headers.get("Retry-After") or err.headers.get("X-RateLimit-Remaining") == "0")
            ):
                raise SlowDown(f"{method} {path}: HTTP {err.code}") from err
            if err.code >= 500:
                raise Unavailable(f"{method} {path}: HTTP {err.code}") from err
            raise
        if remaining is not None and remaining.isdigit():
            self.remaining = int(remaining)
        return json.loads(body) if body else None

    def workflow_runs(
        self,
        workflow: str,
        since: dt.datetime,
        until: dt.datetime | None = None,
        *,
        max_pages: int = 4,
    ) -> list[dict]:
        """List runs for `workflow` in `[since, until]` (or `>= since` when `until` is None)."""
        runs: list[dict] = []
        fmt = lambda t: t.strftime("%Y-%m-%dT%H:%M:%SZ")
        created_q = f"{fmt(since)}..{fmt(until)}" if until is not None else f">={fmt(since)}"
        for page in range(1, max_pages + 1):
            try:
                data = self.request(
                    "GET",
                    f"/actions/workflows/{workflow}/runs",
                    {"created": created_q, "per_page": 100, "page": page},
                )
            except urllib.error.HTTPError as err:
                if err.code == 404:
                    return runs
                raise
            batch = (data or {}).get("workflow_runs", [])
            runs.extend(batch)
            if len(batch) < 100 or low_quota(self):
                break
        return runs

    def run_artifacts(self, run_id: int) -> list[dict]:
        found: list[dict] = []
        page = 1
        while True:
            data = self.request("GET", f"/actions/runs/{run_id}/artifacts", {"per_page": 100, "page": page})
            batch = (data or {}).get("artifacts", [])
            found.extend(batch)
            if len(batch) < 100 or low_quota(self):
                return found
            page += 1

    def delete(self, artifact_id: int) -> None:
        try:
            self.request("DELETE", f"/actions/artifacts/{artifact_id}")
        except urllib.error.HTTPError as err:
            if err.code not in (404, 410):
                raise
        time.sleep(DELETE_INTERVAL)  # sleep-ok: secondary rate limit pacing between DELETEs


def parse_ts(value: str) -> dt.datetime:
    return dt.datetime.fromisoformat(value.replace("Z", "+00:00"))


def expiring(artifact: dict, now: dt.datetime) -> bool:
    stamp = artifact.get("expires_at")
    return bool(stamp) and parse_ts(stamp) <= now


def is_release_or_tag_run(run: dict) -> bool:
    if run.get("event") in ("release", "push_tag"):
        return True
    branch = str(run.get("head_branch") or "")
    if TAG_BRANCH_RE.match(branch):
        return True
    name = str(run.get("name") or "").lower()
    if "release" in name and not any(tok in name for tok in ("release=arm64", "release=x86_64", "release=universal")):
        return True
    return False


def low_quota(api) -> bool:
    remaining = getattr(api, "remaining", None)
    return remaining is not None and remaining < QUOTA_FLOOR


def matching_prefix(name: str) -> str | None:
    for prefix in SCRATCH_PREFIXES:
        if name.startswith(prefix):
            return prefix
    return None


def prune_scratch(
    api,
    now: dt.datetime,
    *,
    delete: bool,
    max_deletes: int = 400,
    max_age_days: float = DEFAULT_MAX_AGE_DAYS,
    workflows: tuple[str, ...] = PRODUCER_WORKFLOWS,
) -> dict:
    cutoff = now - dt.timedelta(days=max_age_days)
    since = now - dt.timedelta(days=LOOKBACK_DAYS)
    summary = {
        "candidates": 0,
        "candidate_bytes": 0,
        "deleted": 0,
        "deleted_bytes": 0,
        "kept_newest": 0,
        "skipped_release": 0,
        "capped": False,
        "by_prefix": {p: {"candidates": 0, "bytes": 0} for p in SCRATCH_PREFIXES},
    }

    seen_artifacts: dict[int, tuple[str, dict]] = {}
    newest_by_wf: dict[str, tuple[dt.datetime, int]] = {}
    newest_by_name: dict[str, tuple[dt.datetime, int]] = {}
    newest_by_prefix: dict[str, tuple[dt.datetime, int]] = {}
    name_counts: dict[str, int] = {}

    def record_run_artifacts(workflow: str, run: dict) -> bool:
        try:
            arts = api.run_artifacts(run["id"])
        except Unavailable as err:
            rid = run["id"]
            print(f"stopping on run {rid}: {err}", file=sys.stderr)
            summary["capped"] = True
            return False
        for art in arts:
            if art.get("expired") or expiring(art, now):
                continue
            name = str(art.get("name") or "")
            prefix = matching_prefix(name)
            if prefix is None:
                continue
            ts = parse_ts(art["created_at"])
            aid = int(art["id"])
            prev_wf = newest_by_wf.get(workflow)
            if prev_wf is None or ts > prev_wf[0]:
                newest_by_wf[workflow] = (ts, aid)
            prev_nm = newest_by_name.get(name)
            if prev_nm is None or ts > prev_nm[0]:
                newest_by_name[name] = (ts, aid)
            prev_px = newest_by_prefix.get(prefix)
            if prev_px is None or ts > prev_px[0]:
                newest_by_prefix[prefix] = (ts, aid)
            name_counts[name] = name_counts.get(name, 0) + 1
            if ts < cutoff:
                seen_artifacts[aid] = (prefix, art)
        return True

    for workflow in workflows:
        if low_quota(api):
            summary["capped"] = True
            break
        # 1. Check up to 5 newest runs in [cutoff, now] so fresh artifacts protect newest_by_wf/prefix.
        try:
            fresh_runs = api.workflow_runs(workflow, cutoff, None, max_pages=1)
        except Unavailable as err:
            print(f"stopping on {workflow} fresh: {err}", file=sys.stderr)
            summary["capped"] = True
            break
        for run in sorted(fresh_runs, key=lambda r: parse_ts(r["created_at"]), reverse=True)[:5]:
            if low_quota(api):
                summary["capped"] = True
                break
            if is_release_or_tag_run(run):
                continue
            if not record_run_artifacts(workflow, run):
                break

        if summary["capped"] or low_quota(api):
            break

        # 2. Jump directly to runs in [since, cutoff] so high-volume workflows (200+/day) reach >1d runs on page 1.
        try:
            old_runs = api.workflow_runs(workflow, since, cutoff, max_pages=4)
        except Unavailable as err:
            print(f"stopping on {workflow} old: {err}", file=sys.stderr)
            summary["capped"] = True
            break

        for run in sorted(old_runs, key=lambda r: parse_ts(r["created_at"]), reverse=True):
            if low_quota(api):
                summary["capped"] = True
                break
            if is_release_or_tag_run(run):
                summary["skipped_release"] += 1
                continue
            if parse_ts(run["created_at"]) >= cutoff:
                continue
            if not record_run_artifacts(workflow, run):
                break

    protected = {aid for _, aid in newest_by_wf.values()} | {aid for _, aid in newest_by_prefix.values()}
    for name, (_, aid) in newest_by_name.items():
        if name_counts.get(name, 0) > 1:
            protected.add(aid)

    eligible: list[tuple[str, dict]] = []
    for aid, (prefix, art) in seen_artifacts.items():
        if aid in protected:
            summary["kept_newest"] += 1
            continue
        eligible.append((prefix, art))

    eligible.sort(key=lambda item: (-int(item[1].get("size_in_bytes") or 0), parse_ts(item[1]["created_at"])))

    for prefix, art in eligible:
        size = int(art.get("size_in_bytes") or 0)
        summary["candidates"] += 1
        summary["candidate_bytes"] += size
        summary["by_prefix"][prefix]["candidates"] += 1
        summary["by_prefix"][prefix]["bytes"] += size
        if not delete:
            continue
        if summary["deleted"] >= max_deletes or low_quota(api):
            summary["capped"] = True
            break
        aid = int(art["id"])
        try:
            api.delete(aid)
        except Unavailable as err:
            print(f"stopping on delete {aid}: {err}", file=sys.stderr)
            summary["capped"] = True
            break
        summary["deleted"] += 1
        summary["deleted_bytes"] += size

    return summary


def render(summary: dict, delete: bool) -> str:
    def gib(b: int) -> str:
        return f"{b / 1024 ** 3:.2f} GiB"

    verb = "deleted" if delete else "would delete"
    cnt = summary["deleted"] if delete else summary["candidates"]
    bts = summary["deleted_bytes"] if delete else summary["candidate_bytes"]
    tail = "; capped, remainder next run" if summary["capped"] else ""
    lines = [
        f"{verb} {cnt} scratch artifacts, {gib(bts)} "
        f"(candidates {summary['candidates']}, {gib(summary['candidate_bytes'])}; "
        f"kept {summary['kept_newest']} newest; skipped {summary['skipped_release']} release/tag runs){tail}"
    ]
    for prefix, row in summary["by_prefix"].items():
        if row["candidates"]:
            c, b = row["candidates"], row["bytes"]
            lines.append(f"  {prefix}*: {c} artifacts, {gib(b)}")
    return "\n".join(lines)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--repo", required=True)
    parser.add_argument("--delete", action="store_true")
    parser.add_argument("--max-deletes", type=int, default=400)
    parser.add_argument("--max-age-days", type=float, default=DEFAULT_MAX_AGE_DAYS)
    args = parser.parse_args(argv)
    token = os.environ.get("GITHUB_TOKEN", "")
    if not token:
        raise SystemExit("GITHUB_TOKEN is required")
    api = GitHub(args.repo, token)
    summary = prune_scratch(
        api,
        dt.datetime.now(dt.timezone.utc),
        delete=args.delete,
        max_deletes=args.max_deletes,
        max_age_days=args.max_age_days,
    )
    print(render(summary, args.delete))
    print(f"API calls: {api.calls}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
