#!/usr/bin/env python3
"""The Linux runner label pr-router.yml hands the fast gates' heavy jobs: the overflow label, or none.

    fast_gates_runner.py pick     writes `linux=<label>` (or `linux=`) to $GITHUB_OUTPUT and says why

The overflow switch (vars.CI_OVERFLOW_LINUX, docs/design/ci-v2.md "Blacksmith is a switch, not a route") is set by a
watchdog when our own Linux pool cannot serve; every job that reads it moves while it is on. The fast gates are the
pool's biggest filler (several Linux jobs a head, on every head), so they read the switch too, but per head and
only while it pays: the router asks once per head, never per job, and never GitHub. It reads the controller's
summary of its own webhook feed (GET /v1/github/actions/summary, a few KB the controller already holds), and moves
the head's gates only when

- the switch is on (OVERFLOW_LABEL is set; it names the label to move to),
- the owned label's queue is past QUEUE_FLOOR jobs (it moves nothing for a short queue the pool drains),
- the overflow label holds fewer than CAP of this repository's jobs (queued and running): the overflow is shared
  and free to us, so it takes the spill, not the load,
- and the summary is fresh (source_age_s within MAX_AGE_S).

Anything else, a controller that does not answer in TIMEOUT_S included, answers no label, and the jobs keep the
owned label (`inputs.linux_runner || 'cmux-linux'`). Nothing here can fail the route: every error is a no.
"""
from __future__ import annotations

import json
import os
import sys
import urllib.request
from collections.abc import Mapping
from typing import Any

OWNED_LABEL = "cmux-linux"
QUEUE_FLOOR = 200
CAP = 40
MAX_AGE_S = 600
TIMEOUT_S = 5
MAX_BYTES = 4 * 1024 * 1024
SUMMARY_PATH = "/v1/github/actions/summary"


def _count(row: Mapping[str, Any], key: str) -> int:
    try:
        return max(0, int(row.get(key) or 0))
    except (TypeError, ValueError):
        return 0


def decide(summary: Mapping[str, Any] | None, overflow: str, repo: str, *, queue_floor: int = QUEUE_FLOOR,
           cap: int = CAP, max_age_s: int = MAX_AGE_S) -> tuple[str, str]:
    """(label, why): the overflow label when every rule holds, else '' and the rule that did not."""
    overflow = (overflow or "").strip()
    if not overflow:
        return "", "the overflow switch is off"
    if not isinstance(summary, Mapping):
        return "", "no controller summary"
    age = summary.get("source_age_s")
    if not isinstance(age, (int, float)) or isinstance(age, bool) or age > max_age_s:
        return "", f"the controller summary is stale or undated (source_age_s={age!r})"
    rows = [r for r in summary.get("rows") or () if isinstance(r, Mapping)]
    owned = sum(_count(r, "queued") for r in rows if list(r.get("labels") or ()) == [OWNED_LABEL])
    load = sum(_count(r, "queued") + _count(r, "in_progress") for r in rows
               if r.get("repo") == repo and list(r.get("labels") or ()) == [overflow])
    numbers = f"{owned} queued on {OWNED_LABEL}, {load} of {repo}'s jobs on {overflow}"
    if owned <= queue_floor:
        return "", f"{numbers}: the queue is within {queue_floor}"
    if load >= cap:
        return "", f"{numbers}: the overflow holds its cap of {cap}"
    return overflow, f"{numbers}: past {queue_floor} queued and under the cap of {cap}"


def read_summary(controller: str) -> Mapping[str, Any] | None:
    controller = (controller or "").strip().rstrip("/")
    if not controller.startswith(("http://", "https://")):
        return None
    try:
        with urllib.request.urlopen(controller + SUMMARY_PATH, timeout=TIMEOUT_S) as resp:  # noqa: S310 (a URL we set)
            body = resp.read(MAX_BYTES + 1)
        if len(body) > MAX_BYTES:
            return None
        data = json.loads(body)
    except Exception:  # noqa: BLE001 (any failure is no reading)
        return None
    return data if isinstance(data, Mapping) else None


def main(argv: list[str]) -> int:
    if argv[1:] != ["pick"]:
        print(__doc__.strip().splitlines()[2], file=sys.stderr)
        return 2
    overflow = os.environ.get("OVERFLOW_LABEL", "")
    summary = read_summary(os.environ.get("CONTROLLER", "")) if overflow.strip() else None
    label, why = decide(summary, overflow, os.environ.get("GITHUB_REPOSITORY", ""))
    print(f"fast gates' Linux runner: {label or OWNED_LABEL} ({why})")
    out = os.environ.get("GITHUB_OUTPUT")
    if out:
        with open(out, "a", encoding="utf-8") as fh:
            fh.write(f"linux={label}\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
