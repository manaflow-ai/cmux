#!/usr/bin/env python3
"""Small, deadline-aware GitHub JSON client for CI scripts.

GitHub's installation budget is shared by every workflow.  A 403 or 429 can
therefore be temporary even when the token and permissions are correct.  This
client waits through the server-provided reset (within a bounded job wait) and
includes the refusal details when the reset cannot fit.
"""

from __future__ import annotations

import json
import os
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path
from typing import Callable

sys.path.insert(0, str(Path(__file__).resolve().parent))
import job_deadline  # noqa: E402


DEFAULT_MAX_WAIT_S = 3600.0
DEFAULT_RETRIES = 6
MIN_WAIT_S = 1.0


class ApiError(OSError):
    """A GitHub request failed, including a rate limit that could not fit."""


def _number(value: object) -> float | None:
    try:
        number = float(str(value or "").strip())
    except (TypeError, ValueError):
        return None
    return number if number >= 0 else None


def http_error_detail(exc: urllib.error.HTTPError) -> tuple[str, float | None, float | None]:
    """Return ``(detail, wait_seconds, reset_epoch)`` for an HTTP refusal."""
    headers = exc.headers or {}
    try:
        body = exc.read().decode("utf-8", "replace")
    except Exception:  # noqa: BLE001
        body = ""
    try:
        message = str(json.loads(body).get("message") or "")
    except (ValueError, AttributeError, TypeError):
        message = body.strip()[:300]
    remaining = headers.get("x-ratelimit-remaining")
    reset = _number(headers.get("x-ratelimit-reset"))
    retry_after = _number(headers.get("retry-after"))
    detail = f"{exc}: {message or 'no message'}"
    if remaining is not None:
        detail += f" (x-ratelimit-remaining {remaining}, resource {headers.get('x-ratelimit-resource') or '?'})"

    now = time.time()
    wait: float | None = None
    reset_at: float | None = None
    if exc.code in (403, 429):
        if retry_after is not None:
            wait = max(MIN_WAIT_S, retry_after)
            reset_at = now + wait
        elif remaining == "0" and reset is not None:
            wait = max(MIN_WAIT_S, reset - now + MIN_WAIT_S)
            reset_at = reset
        elif exc.code == 429 or "rate limit" in message.lower() or "abuse detection" in message.lower():
            wait = 60.0
            reset_at = now + wait
    return detail, wait, reset_at


def _wait(seconds: float, *, what: str, reset_at: float | None,
          sleep: Callable[[float], None]) -> None:
    # A test or caller can provide a recorder; only a real sleep needs the
    # deadline module's SystemExit guard.  Both paths still check the deadline
    # so a fake waiter cannot hide a workflow that would be killed mid-wait.
    if not job_deadline.fits(seconds, what, reset_at=reset_at):
        raise ApiError(f"{what}: rate-limit wait of {seconds:.0f}s does not fit this job")
    if sleep is time.sleep:
        try:
            job_deadline.sleep(seconds, what, reset_at=reset_at)
        except SystemExit as exc:
            raise ApiError(f"{what}: rate-limit wait of {seconds:.0f}s does not fit this job") from exc
    else:
        sleep(seconds)


def request_json(url: str, token: str | None, *, method: str = "GET",
                 accept: str = "application/vnd.github+json", timeout: float = 30,
                 sleep: Callable[[float], None] = time.sleep, body: object = None,
                 user_agent: str = "cmux-ci-github-api", max_wait_s: float = DEFAULT_MAX_WAIT_S,
                 retries: int = DEFAULT_RETRIES) -> object:
    """Make one JSON request, waiting through temporary GitHub rate limits."""
    headers = {"Accept": accept, "User-Agent": user_agent}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    if body is not None:
        headers["Content-Type"] = "application/json"
        data = json.dumps(body).encode()
    else:
        data = None

    waited, attempts = 0.0, 0
    while True:
        request = urllib.request.Request(url, method=method, headers=headers, data=data)
        try:
            with urllib.request.urlopen(request, timeout=timeout) as response:
                return json.loads(response.read() or b"null")
        except urllib.error.HTTPError as exc:
            detail, wait, reset_at = http_error_detail(exc)
            if wait is not None and attempts < retries and waited + wait <= max_wait_s:
                print(f"::notice::{method} {url.split('?')[0]}: rate limited ({detail}); retrying in {wait:.0f} s")
                _wait(wait, what=f"{method} {url.split('?')[0]}", reset_at=reset_at, sleep=sleep)
                waited += wait
                attempts += 1
                continue
            raise ApiError(f"{method} {url.split('?')[0]}: {detail}") from exc
        except (urllib.error.URLError, TimeoutError, ValueError) as exc:
            raise ApiError(f"{method} {url.split('?')[0]}: {exc}") from exc

