#!/usr/bin/env python3
"""Pick the runner label for the NEXT nightly cmux-tui tree's compiler legs.

cmux#72659 (Leo: "make sure you get the new nightly on a 64vcpu sized big boy") sends the
three compiler legs of every feat-cmux-next and nightly-next tree (aarch64-apple-darwin and both
musl targets) to BIG_LABEL. That label is one small pool, and GitHub never moves a queued job off
its label. On 2026-12-04 the pool had no runner from 06:48 to 08:20Z, then from about 13:00 to
15:30Z, while its owned hosts were refused runner tokens; afterwards its 7 to 10 runners built
the queued trees oldest first. Legs of cmux-tui-artifacts run 47340309404 queued from 13:09 to
15:31Z, every tree past 96bddf1045e6 stayed unpublished, the nightly-next tick refused all 44
newer commits ("cannot resolve a published cmux-tui tree"), and the NIGHTLY feed fell 8 h behind
feat-cmux-next with 49 idle runners on FALLBACK_LABEL.

So the legs ask for BIG_LABEL while the runner census (vars.CI_RUNNER_STATE) shows an idle
runner carrying it, and for FALLBACK_LABEL (our own boxes' 24G build slots, the route before
#72659) when every BIG_LABEL runner is busy or none is online and FALLBACK_LABEL has an idle one.
A census that is missing, stale or unreadable keeps BIG_LABEL: the pick only moves a leg
off the big class when it can see that the big class has no free runner.

Writes `runner` and `reason` to $GITHUB_OUTPUT and prints them.
"""

from __future__ import annotations

import base64
import datetime as dt
import gzip
import io
import json
import os
import sys
from collections.abc import Mapping, Sequence
from typing import Any

BIG_LABEL = "cmux-owned-build-x64-64vcpu"
FALLBACK_LABEL = "cmux-owned-build-x64"
REPOSITORY = "manaflow-ai/cmux"
SCHEMA = "runner-state/v1"
# Idle and busy change by the job, so an old census says little about now. The publisher writes
# it every few minutes (15:55:15Z read at 15:56Z on 2026-12-04).
CENSUS_MAX_AGE_SECONDS = 15 * 60
MAX_RAW_BYTES = 48 * 1024
MAX_BODY_BYTES = 2 * 1024 * 1024


def _time(value: str) -> dt.datetime | None:
    try:
        stamp = dt.datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError:
        return None
    return stamp if stamp.tzinfo else None


def census(raw: str, repository: str, *, now: dt.datetime | None = None) -> list[Mapping[str, Any]] | None:
    """The runner rows of a complete CI_RUNNER_STATE census at most CENSUS_MAX_AGE_SECONDS old, else None.

    Same envelope as pr_runner_pool.runner_state() and census_runners(), read here without that
    module's GitHub client so the tree preflight's sparse checkout needs one file."""
    if not raw or len(raw) > MAX_RAW_BYTES or repository != REPOSITORY:
        return None
    try:
        with gzip.GzipFile(fileobj=io.BytesIO(base64.b64decode(raw, validate=True))) as source:
            body = source.read(MAX_BODY_BYTES + 1)
        if len(body) > MAX_BODY_BYTES:
            return None
        doc = json.loads(body)
    except (ValueError, OSError, EOFError):
        return None
    if (not isinstance(doc, dict) or doc.get("schema") != SCHEMA or doc.get("repository") != repository
            or doc.get("complete") is not True):
        return None
    generated = _time(str(doc.get("generated_at") or ""))
    clock = now or dt.datetime.now(dt.timezone.utc)
    if generated is None or not -5 <= (clock - generated).total_seconds() <= CENSUS_MAX_AGE_SECONDS:
        return None
    groups = doc.get("runner_groups")
    tallies = doc.get("runner_group_tallies") or {}
    if not isinstance(groups, dict) or not isinstance(tallies, dict):
        return None
    rows: list[Mapping[str, Any]] = [r for r in doc.get("repository_runners") or [] if isinstance(r, dict)]
    for group, runners in groups.items():
        if group not in tallies and isinstance(runners, list):
            rows.extend(r for r in runners if isinstance(r, dict))
    for sets in tallies.values():
        for entry in sets if isinstance(sets, list) else []:
            if not isinstance(entry, dict):
                continue
            labels = [{"name": str(label)} for label in entry.get("labels") or []]
            for status, busy, key in (("online", False, "idle"), ("online", True, "busy")):
                rows.extend({"status": status, "busy": busy, "labels": labels}
                            for _ in range(int(entry.get(key) or 0)))
    return rows


def _counts(runners: Sequence[Mapping[str, Any]], label: str) -> tuple[int, int]:
    """(online, idle) runners carrying `label`."""
    online = idle = 0
    for runner in runners:
        if runner.get("status") != "online":
            continue
        names = {str(item.get("name")) for item in runner.get("labels") or [] if isinstance(item, Mapping)}
        if label in names:
            online += 1
            idle += not runner.get("busy")
    return online, idle


def pick(runners: Sequence[Mapping[str, Any]] | None) -> tuple[str, str]:
    """(label, reason) for the tree's compiler legs."""
    if runners is None:
        return BIG_LABEL, f"runner census missing, stale or unreadable; keeping `{BIG_LABEL}`"
    big_online, big_idle = _counts(runners, BIG_LABEL)
    if big_idle:
        return BIG_LABEL, f"`{BIG_LABEL}` has {big_idle} idle of {big_online} online"
    fallback_online, fallback_idle = _counts(runners, FALLBACK_LABEL)
    if fallback_idle:
        return FALLBACK_LABEL, (f"`{BIG_LABEL}` has no idle runner ({big_online} online, all busy) and "
                                f"`{FALLBACK_LABEL}` has {fallback_idle} idle of {fallback_online}: a queued job "
                                "never moves off its label")
    return BIG_LABEL, (f"neither label has an idle runner (`{BIG_LABEL}` {big_online} online, "
                       f"`{FALLBACK_LABEL}` {fallback_online} online); keeping `{BIG_LABEL}`")


def main(env: Mapping[str, str] = os.environ) -> int:
    label, reason = pick(census(env.get("CI_RUNNER_STATE", ""), env.get("GITHUB_REPOSITORY", "")))
    print(f"compiler runner: {label} ({reason})")
    output = env.get("GITHUB_OUTPUT")
    if output:
        with open(output, "a", encoding="utf-8") as handle:
            handle.write(f"runner={label}\nreason={reason}\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
