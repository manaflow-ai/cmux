#!/usr/bin/env python3
"""Why GitHub refused a REST call: its message and the headers that tell the causes of a 403 apart.

A bare "HTTP 403" says nothing about why. On a job's github.token the usual cause is the repository installation's
shared REST bucket being spent ("API rate limit exceeded for installation"), not a missing `actions: read`; a
secondary limit, an SSO or an IP allow-list refusal answer 403 too. Every CI script that reads the Actions REST API
and fails open on a refusal names it with `refusal()` (or `describe()` for a urllib HTTPError), so the log says which
one it was. tests/test_ci_no_github_token_own_run_reads.py checks that each own-run reader does.

Handbook: cmuxterm-hq docs/handbook/own-run-state-read-over-the-shared-rest-bucket.md.
"""

from __future__ import annotations

import json
import urllib.error

HEADERS = ("X-RateLimit-Limit", "X-RateLimit-Remaining", "X-RateLimit-Used", "X-RateLimit-Reset",
           "X-RateLimit-Resource", "Retry-After", "X-GitHub-SSO", "X-GitHub-Request-Id")


def refusal(body: bytes, headers) -> str:
    """GitHub's message and the rate-limit, SSO and request-id headers it sent, as one log line."""
    try:
        message = str(json.loads(body).get("message") or "")
    except (ValueError, AttributeError, TypeError):
        message = (body or b"")[:200].decode("utf-8", "replace")
    seen = [f"{name}={headers.get(name)}" for name in HEADERS if headers and headers.get(name) is not None]
    return "; ".join([f"message={message!r}", *seen])


def gh_reason(stderr: str) -> str:
    """What `gh api` printed when GitHub refused: its message line (gh puts GitHub's message and "(HTTP N)" on
    stderr), else the tail."""
    lines = [line.strip() for line in (stderr or "").splitlines() if line.strip()]
    said = [line for line in lines if "HTTP " in line or line.startswith("gh:")]
    return " ".join(said or lines)[-500:]


def describe(error: BaseException) -> str:
    """An exception from a REST read, with GitHub's reason when it is an HTTP refusal."""
    if isinstance(error, urllib.error.HTTPError):
        try:
            body = error.read()
        except Exception:  # noqa: BLE001 - an unreadable body still names the status and headers
            body = b""
        return f"HTTP {error.code} ({refusal(body, error.headers)})"
    return str(error) or type(error).__name__
