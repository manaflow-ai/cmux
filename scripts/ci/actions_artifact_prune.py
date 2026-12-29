#!/usr/bin/env python3
"""Delete GitHub Actions artifacts that only fed a job in their own run, once that run is old.

    actions_artifact_prune.py --repo OWNER/NAME [--delete] [--max-deletes N]
    actions_artifact_prune.py --repo OWNER/NAME --run-id ID [--delete]

Until cmux#19180 (feat-cmux-next, 2026-10-11), cmux-tui-build-package.yml set no retention-days, so
every push's binaries, relay binaries, npm-packages and pypi-wheels kept the repository's 90-day
default, and gallery evidence stages kept 14 days. feat-cmux-next uploads now expire on their own (3
days, 1 for gallery stages); this deletes the backlog, main's copies, and anything a later caller
forgets to cap.

Rules, by exact artifact name (the repository-wide artifact list returns HTTP 500 at this size, so
each name is listed on its own):

  cmux-tui-<target>, cmux-relay-<target>, chatmux-relay-<target>,
  cmux-agent-screen-detection-<target>, npm-packages, pypi-wheels      older than 3 days

An artifact from a run of cmux-tui-release.yml, cmux-tui-nightly.yml or relay-publish-npm.yml is kept
for 30 days, because tui-publish-npm.yml and tui-publish-pypi.yml download those by run id. If
cmux-tui-release.yml cannot be found the run stops: a rename must not quietly drop that protection.

Without --delete this is a dry run: it lists and reports, and sends no DELETE. One run sends at most
--max-deletes deletes, paced under GitHub's secondary limit (a DELETE costs 5 of 900 points a minute),
and stops cleanly when fewer than 50 API calls remain in the hour or GitHub asks it to slow down, so
a backlog drains over several hourly runs. Each name is read from its oldest page forward and stops
at the first page entirely inside its window. An artifact already gone (GitHub expired it between
the list and the delete) counts as done. The token comes from GITHUB_TOKEN.

With --run-id it deletes one finished run's own build outputs (run_drop_names(): the per-target
cmux-tui packages, the machine channel's thin copies and the dSYMs, 112 to 330 MB each).
cmux-tui-artifacts.yml's drop-build-artifacts job calls it as the run's last job, once every job
that reads them has ended green. GitHub keeps an artifact at least a day; about 56 builds an hour
uploaded these, and at 1-day retention they held about 2.2 TB of the org's Actions storage on
2026-11-14. The relay binaries (1 to 4 MB) are left to their retention. One list call per 100
artifacts and one DELETE per dropped artifact (about 6 a run).
"""
from __future__ import annotations

import argparse
import concurrent.futures
import datetime as dt
import json
import os
import sys
import threading
import time
import urllib.error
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
            _HTTP_POOL = deadline_http.ConnectionPool(max_per_host=8)
        except ImportError:
            return None
    return _HTTP_POOL

API = "https://api.github.com"
TARGETS = ("x86_64-unknown-linux-musl", "aarch64-unknown-linux-musl", "x86_64-apple-darwin", "aarch64-apple-darwin")
BUILD_DAYS = 3
RELEASE_DAYS = 30
QUOTA_FLOOR = 50  # API calls left in the hour when a run stops deleting
RELEASE_WORKFLOWS = ("cmux-tui-release.yml", "cmux-tui-nightly.yml", "relay-publish-npm.yml")
REQUIRED_WORKFLOW = "cmux-tui-release.yml"  # the publish workflows accept only its runs
DELETE_INTERVAL = 0.4  # seconds between deletes: at most 150 a minute, 750 of the 900 points


class SlowDown(Exception):
    """GitHub's secondary rate limit: stop this run; the next one continues."""


def rules() -> dict[str, int]:
    """Artifact name -> days it may live."""
    names = {f"cmux-tui-{t}": BUILD_DAYS for t in TARGETS + ("x86_64-pc-windows-gnu",)}
    for family in ("cmux-relay", "chatmux-relay", "cmux-agent-screen-detection"):
        names.update({f"{family}-{t}": BUILD_DAYS for t in TARGETS})
    names.update({"npm-packages": BUILD_DAYS, "pypi-wheels": BUILD_DAYS})
    # Every name a finished run drops of its own (run_drop_names) has a rule too: a drop stopped on the API limit
    # leaves the rest to this scheduled pass, which reclaims only names it has a rule for (cmux#45526).
    names.update({name: BUILD_DAYS for name in run_drop_names()})
    return names


def run_drop_names() -> set[str]:
    """What a finished cmux-tui-artifacts run drops of its own: the large build outputs only."""
    linux = ("x86_64-unknown-linux-musl", "aarch64-unknown-linux-musl")
    darwin = ("x86_64-apple-darwin", "aarch64-apple-darwin")
    names = {f"cmux-tui-{t}" for t in TARGETS + ("x86_64-pc-windows-gnu",)}
    names |= {f"machine-channel-cmux-tui-{t}" for t in linux}
    names |= {f"cmux-tui-dsyms-{t}" for t in darwin}
    names.add("cmux-tui-acpmux-x86_64-pc-windows-gnu")
    return names


class GitHub:
    def __init__(self, repo: str, token: str):
        self.repo, self.token = repo, token
        self.calls = 0
        self.remaining: int | None = None
        self._lock = threading.Lock()

    def request(self, method: str, path: str, query: dict | None = None):
        url = f"{API}/repos/{self.repo}{path}" + (f"?{urllib.parse.urlencode(query)}" if query else "")
        request = urllib.request.Request(url, method=method, headers={
            "Authorization": f"Bearer {self.token}", "Accept": "application/vnd.github+json",
            "X-GitHub-Api-Version": "2022-11-28"})
        with self._lock:
            self.calls += 1
        try:
            opener = urllib.request.urlopen
            pool = _http_pool() if opener is _STDLIB_URLOPEN else None
            if pool is not None:
                _, body, headers = pool.request(request, 60, raise_errors=True)
                remaining = headers.get("X-RateLimit-Remaining")
            else:
                with opener(request, timeout=60) as response:
                    body = response.read()
                    remaining = response.headers.get("X-RateLimit-Remaining")
        except urllib.error.HTTPError as error:
            if error.code == 429 or (error.code == 403 and (
                    error.headers.get("Retry-After") or error.headers.get("X-RateLimit-Remaining") == "0")):
                raise SlowDown(f"{method} {path}: HTTP {error.code}") from error
            raise
        if remaining is not None and remaining.isdigit():
            with self._lock:
                self.remaining = int(remaining)
        return json.loads(body) if body else None

    def artifact_pages(self, name: str):
        """Pages of one name's artifacts, oldest page first. The API lists newest first, so walking
        from the last page back means a delete never shifts a page still to be read."""
        first = self.request("GET", "/actions/artifacts", {"name": name, "per_page": 100, "page": 1})
        pages = max(1, -(-int(first.get("total_count", 0)) // 100))
        for page in range(pages, 0, -1):
            data = first if page == 1 else self.request(
                "GET", "/actions/artifacts", {"name": name, "per_page": 100, "page": page})
            yield data.get("artifacts", [])

    def run_artifacts(self, run_id: int) -> list[dict]:
        """Every artifact of one run (a run has a few dozen; pages of 100)."""
        first = self.request("GET", f"/actions/runs/{run_id}/artifacts", {"per_page": 100, "page": 1})
        found = list(first.get("artifacts", []))
        if len(found) < 100:
            return found
        total = int(first.get("total_count") or 0)
        if total > 100:
            pages = range(2, -(-total // 100) + 1)
            with concurrent.futures.ThreadPoolExecutor(max_workers=min(6, len(pages))) as pool:
                rest = list(pool.map(
                    lambda p: self.request("GET", f"/actions/runs/{run_id}/artifacts", {"per_page": 100, "page": p}),
                    pages,
                ))
            for data in rest:
                found.extend(data.get("artifacts", []))
            return found
        page = 2
        while True:
            data = self.request("GET", f"/actions/runs/{run_id}/artifacts", {"per_page": 100, "page": page})
            batch = data.get("artifacts", [])
            found += batch
            if len(batch) < 100:
                return found
            page += 1

    def runs_since(self, workflow: str, since: dt.datetime) -> list[int]:
        created_q = f">={since.strftime('%Y-%m-%d')}"
        try:
            first = self.request("GET", f"/actions/workflows/{workflow}/runs",
                                 {"created": created_q, "per_page": 100, "page": 1})
        except urllib.error.HTTPError as error:
            # A workflow not on the default branch has no runs to keep, except the one that must exist.
            if error.code == 404 and workflow != REQUIRED_WORKFLOW:
                return []
            raise
        batch = first.get("workflow_runs", [])
        ids = [run["id"] for run in batch]
        if len(batch) < 100:
            return ids
        total = int(first.get("total_count") or 0)
        if total > 100:
            pages = range(2, -(-total // 100) + 1)
            with concurrent.futures.ThreadPoolExecutor(max_workers=min(6, len(pages))) as pool:
                rest = list(pool.map(
                    lambda p: self.request("GET", f"/actions/workflows/{workflow}/runs",
                                           {"created": created_q, "per_page": 100, "page": p}),
                    pages,
                ))
            for data in rest:
                ids.extend(run["id"] for run in data.get("workflow_runs", []))
            return ids
        page = 2
        while True:
            data = self.request("GET", f"/actions/workflows/{workflow}/runs",
                                {"created": created_q, "per_page": 100, "page": page})
            batch = data.get("workflow_runs", [])
            ids += [run["id"] for run in batch]
            if len(batch) < 100:
                return ids
            page += 1

    def delete(self, artifact_id: int) -> None:
        try:
            self.request("DELETE", f"/actions/artifacts/{artifact_id}")
        except urllib.error.HTTPError as error:
            if error.code not in (404, 410):  # already gone is done
                raise
        time.sleep(DELETE_INTERVAL)  # sleep-ok: rate pacing between artifact DELETE calls


def created(artifact: dict) -> dt.datetime:
    return dt.datetime.fromisoformat(artifact["created_at"].replace("Z", "+00:00"))


def expiring(artifact: dict, now: dt.datetime) -> bool:
    stamp = artifact.get("expires_at")
    return bool(stamp) and dt.datetime.fromisoformat(stamp.replace("Z", "+00:00")) <= now


def prune(api, now: dt.datetime, *, delete: bool, max_deletes: int) -> dict:
    since = now - dt.timedelta(days=RELEASE_DAYS)
    # Read every protected run id before the first delete: a failure here must stop the run, not
    # leave release artifacts unprotected.
    with concurrent.futures.ThreadPoolExecutor(max_workers=len(RELEASE_WORKFLOWS)) as pool:
        per_wf = list(pool.map(lambda wf: api.runs_since(wf, since), RELEASE_WORKFLOWS))
    protected = {run for runs in per_wf for run in runs}
    summary = {"protected_runs": len(protected), "candidates": 0, "candidate_bytes": 0,
               "deleted": 0, "deleted_bytes": 0, "kept_release": 0, "capped": False, "by_name": {}}
    for name, days in rules().items():
        cutoff = now - dt.timedelta(days=days)
        row = summary["by_name"].setdefault(name, {"candidates": 0, "bytes": 0})
        if summary["capped"] or low_quota(api):
            summary["capped"] = True
            break
        try:
            capped = prune_name(api, name, cutoff, now, since, protected, row, summary,
                                delete=delete, max_deletes=max_deletes)
        except SlowDown as error:
            print(f"stopping: {error}", file=sys.stderr)
            capped = True
        summary["capped"] = summary["capped"] or capped
    return summary


def prune_name(api, name, cutoff, now, since, protected, row, summary, *, delete, max_deletes) -> bool:
    """True when this run must stop here (delete cap or API quota)."""
    for page in api.artifact_pages(name):
        fresh = 0
        for artifact in sorted(page, key=created):
            if artifact.get("expired") or expiring(artifact, now) or artifact.get("name") != name:
                continue
            if created(artifact) >= cutoff:
                fresh += 1
                continue
            run = (artifact.get("workflow_run") or {}).get("id")
            if run in protected and created(artifact) >= since:
                summary["kept_release"] += 1
                continue
            size = int(artifact.get("size_in_bytes") or 0)
            row["candidates"] += 1
            row["bytes"] += size
            summary["candidates"] += 1
            summary["candidate_bytes"] += size
            if not delete:
                continue
            if summary["deleted"] >= max_deletes or low_quota(api):
                return True
            api.delete(artifact["id"])
            summary["deleted"] += 1
            summary["deleted_bytes"] += size
        # Pages run oldest to newest: once a whole page is inside its window, the rest are too.
        if page and fresh == len(page):
            return False
        if low_quota(api):
            return True
    return False


def drop_run(api, run_id: int, *, delete: bool) -> dict:
    """Delete one run's own large build outputs, largest first; every other name stays."""
    names = run_drop_names()
    try:
        listed, capped = api.run_artifacts(run_id), False
    except SlowDown as error:
        # The token's hour is spent (the cmux-bot App's is shared): the artifacts keep their retention.
        print(f"stopping: {error}", file=sys.stderr)
        listed, capped = [], True
    mine = [a for a in listed
            if a.get("name") in names and not a.get("expired")
            and (a.get("workflow_run") or {}).get("id", run_id) == run_id]
    summary = {"run": run_id, "candidates": len(mine), "deleted": 0, "deleted_bytes": 0,
               "candidate_bytes": sum(int(a.get("size_in_bytes") or 0) for a in mine), "capped": capped}
    for artifact in sorted(mine, key=lambda a: -int(a.get("size_in_bytes") or 0)):
        if not delete:
            continue
        if low_quota(api):
            summary["capped"] = True
            break
        try:
            api.delete(artifact["id"])
        except SlowDown as error:
            print(f"stopping: {error}", file=sys.stderr)
            summary["capped"] = True
            break
        summary["deleted"] += 1
        summary["deleted_bytes"] += int(artifact.get("size_in_bytes") or 0)
    return summary


def stopped_line(summary: dict) -> str:
    """What a run drop stopped on the API limit says it did: nothing, or how many it deleted first (cmux#45526)."""
    if not summary["capped"]:
        return ""
    if not summary["deleted"]:
        return "; stopped on the API limit; nothing was deleted"
    return f"; stopped on the API limit after deleting {summary['deleted']} artifacts"


def low_quota(api) -> bool:
    remaining = getattr(api, "remaining", None)
    return remaining is not None and remaining < QUOTA_FLOOR


def render(summary: dict, delete: bool) -> str:
    gib = lambda b: f"{b / 1024 ** 3:.1f} GiB"
    lines = [f"{'deleted' if delete else 'would delete'} "
             f"{summary['deleted'] if delete else summary['candidates']} artifacts, "
             f"{gib(summary['deleted_bytes'] if delete else summary['candidate_bytes'])} "
             f"(candidates {summary['candidates']}, {gib(summary['candidate_bytes'])}); "
             f"kept {summary['kept_release']} from {summary['protected_runs']} release runs"
             + ("; capped, the rest go next run" if summary["capped"] else "")]
    for name, row in sorted(summary["by_name"].items(), key=lambda kv: -kv[1]["bytes"]):
        if row["candidates"]:
            lines.append(f"  {name}: {row['candidates']} artifacts, {gib(row['bytes'])}")
    return "\n".join(lines)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--repo", required=True)
    parser.add_argument("--delete", action="store_true")
    parser.add_argument("--max-deletes", type=int, default=850)
    parser.add_argument("--run-id", type=int, help="drop this finished run's own large build outputs")
    args = parser.parse_args(argv)
    token = os.environ.get("GITHUB_TOKEN", "")
    if not token:
        raise SystemExit("GITHUB_TOKEN is required")
    api = GitHub(args.repo, token)
    if args.run_id:
        summary = drop_run(api, args.run_id, delete=args.delete)
        if summary["capped"] and not summary["candidates"]:
            print(f"run {args.run_id}: its artifact list was not read (the API hour is spent); they keep their retention")
            print(f"API calls: {api.calls}")
            return 0
        gib = summary["deleted_bytes" if args.delete else "candidate_bytes"] / 1024 ** 3
        print(f"run {args.run_id}: {'deleted' if args.delete else 'would delete'} "
              f"{summary['deleted'] if args.delete else summary['candidates']} of {summary['candidates']} "
              f"build artifacts, {gib:.2f} GiB" + stopped_line(summary))
        print(f"API calls: {api.calls}")
        return 0
    summary = prune(api, dt.datetime.now(dt.timezone.utc), delete=args.delete, max_deletes=args.max_deletes)
    print(render(summary, args.delete))
    print(f"API calls: {api.calls}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
