#!/usr/bin/env python3
"""Post one commit status, waiting out a spent rate limit within a bound: the shared poster for scripts/ci.

A raw `gh api -X POST repos/R/statuses/SHA` exits 1 on GitHub's rate-limit refusal, so a step that only reports a
verdict turns its job red. cmux run 48441054371 (2026-12-10 01:20Z): every web bundle built at d11cdd48, the
report's success post got "API rate limit exceeded for installation", and feat-cmux-next read a base red.

A 429, or a 403 naming a rate limit, is GitHub refusing before it runs the write, so asking again cannot post it
twice: gh_http.request_through_rate_limit waits for Retry-After or x-ratelimit-reset, within --budget-s
(POST_STATUS_BUDGET_S, default 240 s) and the job's GH_HTTP_DEADLINE_S. Still refused past that:

- --soft-on-rate-limit (for a status whose absence is read as unknown, such as a success the reader promotes
  anyway): a ::warning:: naming when the limit ends, exit 0;
- otherwise: an ::error:: naming when the limit ends, exit 1, since the status carries something a reader needs.

Every other refusal (a permission 403, 404, 422, a 5xx gh_http gave up on) exits 1 at once.

Usage: post_commit_status.py --sha SHA --state STATE --context CTX [--description D] [--target-url U]
       [--repo OWNER/NAME] [--budget-s S] [--soft-on-rate-limit]
Env: GH_TOKEN (statuses: write), GITHUB_REPOSITORY, GITHUB_API_URL.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
import time
import urllib.request
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import gh_http  # noqa: E402

STATES = ("error", "failure", "pending", "success")


def rate_limited(status: int, headers, body: bytes) -> bool:
    return status in (403, 429) and gh_http.refusal_wait(status, headers, body, 0, time.time()) is not None


def post(repo: str, sha: str, fields: dict[str, str], token: str, *, api: str, budget_s: float, soft: bool,
         log=lambda line: print(line, flush=True)) -> int:
    req = urllib.request.Request(
        f"{api.rstrip('/')}/repos/{repo}/statuses/{sha}", method="POST",
        data=json.dumps(fields).encode(),
        headers={"Authorization": f"Bearer {token}", "Accept": "application/vnd.github+json",
                 "Content-Type": "application/json", "X-GitHub-Api-Version": "2022-11-28"})
    status, body, headers = gh_http.request_through_rate_limit(req, budget_s=budget_s)
    what = f"{fields['context']}={fields['state']} on {sha[:12]}"
    if 200 <= status < 300:
        log(f"posted {what}")
        return 0
    said = body[:200].decode("utf-8", "replace").replace("\n", " ")
    if rate_limited(status, headers, body):
        until = gh_http.limited_until(headers) or "an unnamed time"
        if soft:
            log(f"::warning title=Status not posted::{what} not posted: GitHub's rate limit (HTTP {status}), "
                f"rate-limited until {until}; this status blocks nothing when absent")
            return 0
        log(f"::error title=Status not posted::{what} not posted: GitHub's rate limit (HTTP {status}), "
            f"rate-limited until {until}; rerun the failed job after then")
        return 1
    log(f"::error title=Status not posted::{what}: HTTP {status}: {said}")
    return 1


def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    p.add_argument("--repo", default=os.environ.get("GITHUB_REPOSITORY", ""))
    p.add_argument("--sha", required=True)
    p.add_argument("--state", required=True, choices=STATES)
    p.add_argument("--context", required=True)
    p.add_argument("--description", default="")
    p.add_argument("--target-url", default="")
    p.add_argument("--budget-s", type=float, default=float(os.environ.get("POST_STATUS_BUDGET_S") or 240))
    p.add_argument("--soft-on-rate-limit", action="store_true")
    a = p.parse_args(argv)
    if not re.fullmatch(r"[0-9a-f]{40}", a.sha):
        print(f"::error::bad sha '{a.sha}'")
        return 1
    if not re.fullmatch(r"[\w.-]+/[\w.-]+", a.repo):
        print(f"::error::bad repo '{a.repo}'")
        return 1
    token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN") or ""
    if not token:
        print("::error::no GH_TOKEN to post the status with")
        return 1
    fields = {"state": a.state, "context": a.context, "description": a.description[:140]}
    if a.target_url:
        fields["target_url"] = a.target_url
    return post(a.repo, a.sha, fields, token, api=os.environ.get("GITHUB_API_URL") or "https://api.github.com",
                budget_s=a.budget_s, soft=a.soft_on_rate_limit)


if __name__ == "__main__":
    sys.exit(main())
