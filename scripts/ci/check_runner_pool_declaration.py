#!/usr/bin/env python3
"""Decide whether a changed runner-pool declaration is still awaiting publication."""

from __future__ import annotations

import argparse
import json
import subprocess
import time
from collections.abc import Mapping
from typing import Any


DEFAULT_GRACE_SECONDS = 20 * 60


def _git_json(revision: str, *, repo: str = ".") -> Mapping[str, Any]:
    result = subprocess.run(
        ["git", "show", f"{revision}:.github/runners.json"],
        cwd=repo,
        check=True,
        capture_output=True,
        text=True,
    )
    value = json.loads(result.stdout)
    if not isinstance(value, Mapping):
        raise ValueError(f"{revision}:.github/runners.json is not a JSON object")
    return value


def _git_timestamp(revision: str, *, repo: str = ".") -> float:
    result = subprocess.run(
        ["git", "show", "-s", "--format=%ct", revision],
        cwd=repo,
        check=True,
        capture_output=True,
        text=True,
    )
    return float(result.stdout.strip())


def changed_pool_names(before: str, sha: str, *, repo: str = ".") -> set[str]:
    """Return pool names whose declarations changed between two revisions."""
    before_pools = _git_json(before, repo=repo).get("pools")
    after_pools = _git_json(sha, repo=repo).get("pools")
    if not isinstance(before_pools, Mapping) or not isinstance(after_pools, Mapping):
        raise ValueError(".github/runners.json must contain a pools object")
    return {
        str(name)
        for name in set(before_pools) | set(after_pools)
        if before_pools.get(name) != after_pools.get(name)
    }


def _member_key(value: object) -> str | None:
    if isinstance(value, str) and value:
        return value
    if isinstance(value, list) and value and all(isinstance(word, str) and word for word in value):
        return "+".join(value)
    return None


def stale_pool_names(
    changed: set[str], declared: Mapping[str, Any], live: Mapping[str, Any]
) -> set[str]:
    """Return changed pools whose live member is absent or no longer declared."""
    stale: set[str] = set()
    for name in changed:
        spec = declared.get(name)
        if not isinstance(spec, Mapping):
            # A removed pool is no longer checked by runner_pools.py.
            continue
        members = spec.get("members")
        if not isinstance(members, list):
            # Let runner_pools.py report malformed declarations instead of hiding them.
            continue
        allowed = {_member_key(member) for member in members} - {None}
        if _member_key(live.get(name)) not in allowed:
            stale.add(name)
    return stale


def should_defer(
    *,
    changed: set[str],
    declared: Mapping[str, Any],
    live: Mapping[str, Any],
    declaration_time: float,
    now: float | None = None,
    grace_seconds: float = DEFAULT_GRACE_SECONDS,
) -> bool:
    """Whether the writer may still be publishing a changed declaration."""
    if not stale_pool_names(changed, declared, live):
        return False
    observed_now = time.time() if now is None else now
    age = max(0.0, observed_now - declaration_time)
    return age <= max(0.0, grace_seconds)


def _live_value(raw: str) -> Mapping[str, Any] | None:
    try:
        value = json.loads(raw)
    except (TypeError, json.JSONDecodeError):
        return None
    return value if isinstance(value, Mapping) else None


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--before", required=True)
    parser.add_argument("--sha", required=True)
    parser.add_argument("--runner-pools", required=True)
    parser.add_argument("--repo", default=".")
    parser.add_argument("--now", type=float, default=None)
    parser.add_argument("--grace-seconds", type=float, default=DEFAULT_GRACE_SECONDS)
    args = parser.parse_args(argv)

    after = _git_json(args.sha, repo=args.repo)
    changed = changed_pool_names(args.before, args.sha, repo=args.repo)
    live = _live_value(args.runner_pools)
    if live is None:
        print("pending=false")
        return 0

    pending = should_defer(
        changed=changed,
        declared=after["pools"],
        live=live,
        declaration_time=_git_timestamp(args.sha, repo=args.repo),
        now=args.now,
        grace_seconds=args.grace_seconds,
    )
    print(f"pending={'true' if pending else 'false'}")
    if pending:
        stale = sorted(stale_pool_names(changed, after["pools"], live))
        print(
            "::notice title=Runner pools::declaration changed but live RUNNER_POOLS "
            f"has not reconciled {', '.join(stale)}; the next scheduled pass will validate it"
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
