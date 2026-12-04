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
import os
from pathlib import Path
import re
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
from actions_artifact_prune import (  # noqa: E402
    GitHub as BaseGitHub,
    Unavailable,
    created as parse_ts,
    expiring,
    low_quota,
)

SCRATCH_PREFIXES = ("app-host-products-v1-", "cmux-continuation-tools-")
DEFAULT_MAX_AGE_DAYS = 1.0
LOOKBACK_DAYS = 4.0
MAX_SCAN_PAGES = 350
TAG_BRANCH_RE = re.compile(r"^(v\d|release[-/]|nightly[-/]|tags/)", re.I)


class GitHub(BaseGitHub):
    def artifact_page(self, page: int) -> list[dict]:
        data = self.request("GET", "/actions/artifacts", {"per_page": 100, "page": page})
        return (data or {}).get("artifacts", [])


def is_release_or_tag_artifact(artifact: dict) -> bool:
    wr = artifact.get("workflow_run") or {}
    branch = str(wr.get("head_branch") or "")
    return bool(TAG_BRANCH_RE.match(branch))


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
            ts = parse_ts(art)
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

    eligible.sort(key=lambda item: (-int(item[1].get("size_in_bytes") or 0), parse_ts(item[1])))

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
        f"(scanned {summary['pages_scanned']} pages; candidates {summary['candidates']}, "
        f"{gib(summary['candidate_bytes'])}; kept {summary['kept_newest']} newest; "
        f"skipped {summary['skipped_release']} release/tag){tail}"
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
