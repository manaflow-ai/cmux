#!/usr/bin/env python3
"""A gate's GitHub read: retried with backoff for a bounded time, and an "unknown" verdict when it still fails.

A gate that cannot read GitHub has no verdict. Before this, some gates turned a failed read into a red: the
merged-before-compile check let the read's error end the job red (and a compile with no verdict paged the lane and
opened a revert), and the proof gates posted `error` or failed the job. A rate limit, a 5xx or a dropped connection
is not the pull request's fault.

    value = gate_read.read(lambda: client.statuses(sha), what="the compile statuses")

retries READ while it raises one of RETRY (every Exception by default), sleeping 5, 10, 20, 40 s ... between
tries, and starts no try after BUDGET_S (120 s by default, GATE_READ_BUDGET_S overrides it). When the last try fails
it raises Unread, which names what was read, how many tries were made and the last error. The gate then reports an
unknown verdict (`unknown_annotation`): never a pass, never a page, never a revert, and never a red of its own.

Gates that guard security (secrets, privacy, merge freezes) do not use this: they stay closed on an unread input.
"""

from __future__ import annotations

import os
import sys
import time
from typing import Callable, TypeVar

T = TypeVar("T")

BUDGET_S = 120.0
FIRST_WAIT_S = 5.0
MAX_WAIT_S = 40.0
UNKNOWN = "unknown"


class Unread(RuntimeError):
    """A read that still failed after its retries: no verdict can be drawn from it."""

    def __init__(self, what: str, error: BaseException, tries: int,
                 describe: Callable[[BaseException], str] | None = None):
        self.what, self.error, self.tries = what, error, tries
        super().__init__(f"could not read {what} after {tries} {'try' if tries == 1 else 'tries'}: "
                         f"{(describe or _one_line)(error)}")


def kind(error: BaseException) -> str:
    """The error's type and HTTP status only: for a read whose error text may carry a response body or a URL."""
    code = getattr(error, "code", None)
    return type(error).__name__ + (f" {code}" if isinstance(code, int) else "")


def _one_line(error: BaseException) -> str:
    text = " ".join(str(error).split()) or type(error).__name__
    return text[:300]


def budget_s(default: float = BUDGET_S) -> float:
    """GATE_READ_BUDGET_S when it is a number, else DEFAULT."""
    try:
        return max(0.0, float(os.environ.get("GATE_READ_BUDGET_S", "")))
    except ValueError:
        return default


def read(fn: Callable[[], T], *, what: str, budget: float | None = None, retry: tuple = (Exception,),
         first_wait_s: float = FIRST_WAIT_S, max_wait_s: float = MAX_WAIT_S,
         now: Callable[[], float] | None = None, sleep: Callable[[float], None] | None = None,
         log: Callable[[str], None] | None = None, describe: Callable[[BaseException], str] | None = None) -> T:
    """FN(), retried with doubling waits while it raises RETRY and BUDGET seconds have not passed since the first
    try; Unread when the last try fails. An exception outside RETRY is raised at once. DESCRIBE renders an error for
    the log and Unread (its first line by default; `kind` keeps response bodies out)."""
    describe, now, sleep = describe or _one_line, now or time.monotonic, sleep or time.sleep
    limit = budget_s() if budget is None else budget
    log = log or (lambda line: print(line, file=sys.stderr, flush=True))
    start, wait, tries = now(), first_wait_s, 0
    while True:
        tries += 1
        try:
            return fn()
        except Unread:
            raise
        except retry as error:  # noqa: PERF203 - the retry loop is the point
            left = limit - (now() - start)
            if left <= 0:
                raise Unread(what, error, tries, describe) from error
            pause = min(wait, max_wait_s, left)
            log(f"gate read: {what} failed (try {tries}: {describe(error)}); retrying in {pause:g} s")
            sleep(pause)
            wait *= 2


def unknown_annotation(gate: str, error: BaseException, consequence: str = "") -> str:
    """The workflow annotation for an unknown verdict: a warning that names the read error, never an error."""
    why = str(error) if isinstance(error, Unread) else f"could not read GitHub: {_one_line(error)}"
    tail = consequence or "no verdict (neither pass nor fail); re-run this job once GitHub answers"
    return f"::warning title={gate}: unknown (GitHub read failed)::{why}; {tail}"
