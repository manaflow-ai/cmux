#!/usr/bin/env python3
"""Prune CI scratch artifacts (`app-host-products-v1-*`, `cmux-continuation-tools-*`) older than 1 day.

    prune_ci_scratch_artifacts.py --repo OWNER/NAME [--delete] [--max-deletes N] [--max-age-days D]

Walks recent repository artifact pages (stopping once pages pass the lookback horizon), keeps the
newest live artifact per workflow and per name/prefix, and skips any artifact from a release or tag
run. Uses GITHUB_TOKEN (`actions: write`) so it spends none of the fleet login quota.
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
DEFAULT_MAX_AGE_DAYS = 1.0
LOOKBACK_DAYS = 4.0
MAX_SCAN_PAGES = 350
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
                "User-Agent": "cmux-ci-scratch-artifact-prune",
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

    def artifact_page(self, page: int) -> list[dict]:
        data = self.request("GET", "/actions/artifacts", {"per_page": 100, "page": page})
        return (data or {}).get("artifacts", [])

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


def is_release_or_tag_artifact(artifact: dict) -> bool:
    wr = artifact.get("workflow_run") or {}
    branch = str(wr.get("head_branch") or "")
    return bool(TAG_BRANCH_RE.match(branch))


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
    lookback_days: float = LOOKBACK_DAYS,
    max_scan_pages: int = MAX_SCAN_PAGES,
) -> dict:
    cutoff = now - dt.timedelta(days=max_age_days)
    horizon = now - dt.timedelta(days=lookback_days)
    summary = {
        "pages_scanned": 0,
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

    for page_num in range(1, max_scan_pages + 1):
        if low_quota(api):
            summary["capped"] = True
            break
        try:
            page = api.artifact_page(page_num)
        except Unavailable as err:
            print(f"stopping on page {page_num}: {err}", file=sys.stderr)
            summary["capped"] = True
            break
        if not page:
            break
        summary["pages_scanned"] += 1
        oldest_on_page: dt.datetime | None = None
        for art in page:
            ts = parse_ts(art["created_at"])
            if oldest_on_page is None or ts < oldest_on_page:
                oldest_on_page = ts
            if art.get("expired") or expiring(art, now):
                continue
            name = str(art.get("name") or "")
            prefix = matching_prefix(name)
            if prefix is None:
                continue
            if is_release_or_tag_artifact(art):
                summary["skipped_release"] += 1
                continue
            aid = int(art["id"])
            wr = art.get("workflow_run") or {}
            wf_key = str(wr.get("workflow_id") or prefix)
            prev_wf = newest_by_wf.get(wf_key)
            if prev_wf is None or ts > prev_wf[0]:
                newest_by_wf[wf_key] = (ts, aid)
            prev_nm = newest_by_name.get(name)
            if prev_nm is None or ts > prev_nm[0]:
                newest_by_name[name] = (ts, aid)
            prev_px = newest_by_prefix.get(prefix)
            if prev_px is None or ts > prev_px[0]:
                newest_by_prefix[prefix] = (ts, aid)
            name_counts[name] = name_counts.get(name, 0) + 1
            if ts < cutoff:
                seen_artifacts[aid] = (prefix, art)
        if oldest_on_page is not None and oldest_on_page < horizon:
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
        f"(scanned {summary['pages_scanned']} pages; candidates {summary['candidates']}, {gib(summary['candidate_bytes'])}; "
        f"kept {summary['kept_newest']} newest; skipped {summary['skipped_release']} release/tag){tail}"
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
