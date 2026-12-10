#!/usr/bin/env python3
"""Warn when a bug-fix PR body has no Observed / Not run proof section, and
when a performance PR does not say so in its title and numbers.

Run via scripts/gh-merge-green with the PR metadata JSON (title, body,
labels) on stdin. A bug-fix PR states the focused command that failed on the
base and passes on the head, then splits what was run and seen ("Observed")
from what was only read or left unrun ("Not run"). This prints one warning
line when a bug-fix PR lacks that section and nothing otherwise. It never
blocks a merge: it always exits 0, including on unreadable input.

A PR is a bug fix when its title starts with a `fix` conventional-commit
type (`fix:`, `fix(scope):`, `fix!:`), "Fix"/"Fixes"/"Fixing", "Bug fix", or
it carries the `bug` label; "fix-ups" is not. The section is a Markdown
heading, bold line or bold bullet that starts with "Observed" (not "Observed
behavior"), outside code fences and HTML comments.

A PR is a performance change when its body cites a bench (`*.bench.ts`, a
"bench" or "Duress" line) or a percentile (p50, p90, p95, p99), unless its
title starts with `bench`, `measure` or `wip` (a harness or a measurement, not a
change). Such a PR should start its title with `perf:` or `perf(scope):` and
carry a before -> after number (`46.6 -> 7.4 ms`, `85% → 56%`) in the first
lines of its body, so a win is attributed to the PR that made it (Leo: "some
of these need to be more obviously performance-related so that we know what
numbers to attribute where").
"""
from __future__ import annotations

import json
import re
import sys

FIX_TITLE = re.compile(
    r"^\s*(?:(?:bug|hot)?fix(?:\([^)]*\))?!?:|bug ?fix\b|fix(?:es|ed|ing)?\b(?!-?ups?\b))", re.IGNORECASE
)
# A heading, bold line or bold bullet that starts with "Observed", optionally
# quoted. "Observed behavior" is a bug report's heading, not proof.
OBSERVED = re.compile(
    r"^\s{0,3}(?:>\s*)?(?:#{1,6}\s*|(?:[-*]\s+)?\*\*\s*)Observed\b(?!\s+behaviou?r)", re.IGNORECASE | re.MULTILINE
)
COMMENT = re.compile(r"<!--.*?-->", re.DOTALL)
PERF_TITLE = re.compile(r"^\s*perf(?:\([^)]*\))?!?:", re.IGNORECASE)
# Harness and measurement PRs carry a bench but change nothing to attribute.
NOT_A_CHANGE_TITLE = re.compile(r"^\s*(?:bench|measure|wip)\b", re.IGNORECASE)
PERF_BODY = re.compile(r"\.bench\.(?:ts|js|rs)\b|\bbench(?:es|mark)?\b|\bduress\b|\bp(?:50|90|95|99)\b", re.IGNORECASE)
# A before -> after number: "46.6 -> 7.4 ms", "85% → 56%", "1,100 → 0".
BEFORE_AFTER = re.compile(r"\d[\d.,]*\s*(?:[a-zA-Z%µ]+)?\s*(?:→|->)\s*~?-?\d")
# How far into the body the numbers line may sit: before the reader reaches the mechanism.
NUMBERS_WITHIN_LINES = 12
FENCE = re.compile(r"^\s{0,3}(```|~~~).*?^\s{0,3}\1", re.DOTALL | re.MULTILINE)


def is_bug_fix(pr: dict) -> bool:
    if FIX_TITLE.match(pr.get("title") or ""):
        return True
    return any((label.get("name") or "").lower() == "bug" for label in pr.get("labels") or [])


def has_proof_section(body: str) -> bool:
    return bool(OBSERVED.search(FENCE.sub("", COMMENT.sub("", body or ""))))


def _prose(body: str) -> str:
    return FENCE.sub("", COMMENT.sub("", body or ""))


def is_perf_change(pr: dict) -> bool:
    if NOT_A_CHANGE_TITLE.match(pr.get("title") or ""):
        return False
    return bool(PERF_BODY.search(_prose(pr.get("body") or "")))


def numbers_first(body: str) -> bool:
    lines = [line for line in _prose(body).splitlines() if line.strip()][:NUMBERS_WITHIN_LINES]
    return any(BEFORE_AFTER.search(line) for line in lines)


def perf_warnings(pr: dict) -> list[str]:
    if "body" not in pr or not is_perf_change(pr):
        return []
    found = []
    if not PERF_TITLE.match(pr.get("title") or ""):
        found.append(
            "warning: this PR cites a bench or a percentile but its title does not start with "
            "`perf:` or `perf(scope):`; name it a performance change and its measured win, e.g. "
            "\"perf(agent chat): revisit an older page from memory, p50 46.6 → 7.4 ms\". Not blocking."
        )
    if not numbers_first(pr.get("body") or ""):
        found.append(
            "warning: this perf PR has no before → after number in the first "
            f"{NUMBERS_WITHIN_LINES} lines of its body; lead with a numbers line and the bench "
            "command (e.g. \"**Measured:** p50 46.6 → 7.4 ms\" then \"**Bench:** `...`\"). Not blocking."
        )
    return found


def warnings(pr: dict) -> list[str]:
    found = []
    message = warning(pr)
    if message:
        found.append(message)
    return found + perf_warnings(pr)


def warning(pr: dict) -> str | None:
    if "body" not in pr or not is_bug_fix(pr) or has_proof_section(pr.get("body") or ""):
        return None
    return (
        "warning: bug-fix PR body has no \"Observed / Not run\" section; state the focused "
        "command that failed on the base and passes on the head, then what ran and what did not "
        "(CLAUDE.md, CI, review and merge). Not blocking."
    )


def main() -> int:
    try:
        pr = json.load(sys.stdin)
    except (ValueError, OSError):
        return 0
    if isinstance(pr, dict):
        for message in warnings(pr):
            print(message, file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
