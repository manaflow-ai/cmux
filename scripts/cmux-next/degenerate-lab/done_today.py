#!/usr/bin/env python3
"""Has the degenerate lab already run tonight? `done_today.py KEY` reads stdin: the GitHub artifacts
list (`GET /repos/OWNER/REPO/actions/artifacts?name=KEY`) and prints `true` when an unexpired artifact
named KEY came from a nightly-next run, else `false`.

The day marker used to live only in the Actions cache. The cmux repo's cache sits at its 10 GB cap
(per-commit Rust caches turn it over within hours), so the marker was evicted within the hour and the
whole ~2 h-per-job matrix ran again on the next push the same day: 3 full nightly runs on 2026-11-28
(46105117340, 46116717122, 46128617287), about 1.3k runner-min each. An artifact is kept for its
retention period, not on a cache's LRU, so the marker holds for the day.

`done_today.py KEY --run-id` prints the id of the run that left the marker instead (empty when none):
the plan reads that run's conclusion, so a push after a failed night carries the failure rather than
reading green. Before, a red night's marker made every later push that day a plan-only success
(46214298316 at b9665b95, 02:07Z on 2026-11-29, after 46207768846 failed 12 of 12 legs), and NOW dropped
the family's red row while nightly-next was still red.
"""
from __future__ import annotations

import json
import sys


def marking_run(listing: dict, key: str, branch: str = "nightly-next") -> int | None:
    """The run id behind tonight's newest unexpired marker, else None."""
    best: tuple[str, int] | None = None
    for a in listing.get("artifacts") or []:
        if a.get("name") != key or a.get("expired"):
            continue
        run = a.get("workflow_run") or {}
        if run.get("head_branch") != branch or not isinstance(run.get("id"), int):
            continue
        at = str(a.get("created_at") or "")
        if best is None or at > best[0]:
            best = (at, run["id"])
    return best[1] if best else None


def done(listing: dict, key: str, branch: str = "nightly-next") -> bool:
    for a in listing.get("artifacts") or []:
        if a.get("name") != key or a.get("expired"):
            continue
        if (a.get("workflow_run") or {}).get("head_branch") == branch:
            return True
    return False


def main() -> int:
    args = sys.argv[1:]
    want_run = "--run-id" in args
    args = [a for a in args if a != "--run-id"]
    if len(args) != 1:
        print("usage: done_today.py KEY [--run-id] < artifacts.json", file=sys.stderr)
        return 2
    try:
        listing = json.load(sys.stdin)
    except ValueError:
        listing = {}
    if want_run:
        run = marking_run(listing, args[0])
        print("" if run is None else run)
    else:
        print("true" if done(listing, args[0]) else "false")
    return 0


if __name__ == "__main__":
    sys.exit(main())
