#!/usr/bin/env python3
"""A cold fast-tier seed fits its job's limit, and a kept workspace's Go caches cannot fail its checkout.

From 2026-11-30 15Z to 2026-12-01 06Z, 20 seed rounds saved no seed. Most were cancelled at the pools' 30 minute
limit while the fast tier was still building: a due pool has nothing to restore, so it builds CmuxNext and its tests
cold, and job 142337338824 was 130 steps from the end after 26.5 minutes. A cancelled seed saves nothing, so the
pool stayed due and the next window built it cold again. Each pool received 50 minutes.

On December 21 jobs 156761833638 and 156796490878 were still compiling CmuxNext at the
50-minute job limit; both lost all publishing work. Successful sibling job 156761833545 took
34 minutes for the CmuxNext build and another 7 minutes for publishing and cleanup; job
156796490823 finished within a minute of the 50-minute deadline. Reserve 75 minutes for
checkout, cold compilation and publication, with exactly one running seed per pool.

Job 142213794751 failed in actions/checkout on an earlier job's read-only Go module cache (EACCES unlink
.build/go-path/...). The seed job now makes it writable before the checkout, as punch-pair-staging.yml does.
"""
from __future__ import annotations

import json
import shlex
import sys
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github" / "workflows" / "cmux-next-fast-tier-seed.yml"
# Cold compilation can still be active after 50 minutes; preserve room for publication,
# but keep the writer's total run bounded.
SEED_TIMEOUT_MINUTES = 75
FAILURES: list[str] = []


def check(ok: bool, message: str) -> None:
    if not ok:
        FAILURES.append(message)


def main() -> int:
    doc = yaml.safe_load(WORKFLOW.read_text())
    jobs = doc["jobs"]
    pools = json.loads(jobs["due"]["env"]["SEED_POOLS"])
    check(len(pools) >= 3, f"expected the three seed pools, got {[p.get('pool') for p in pools]}")
    for pool in pools:
        check(int(pool["timeout"]) == SEED_TIMEOUT_MINUTES,
              f"pool {pool['pool']} has {pool['timeout']} min; cold compile and publication need "
              f"a bounded {SEED_TIMEOUT_MINUTES}-minute job")

    seed = next((j for j in jobs.values() if str(j.get("timeout-minutes", "")) == "${{ matrix.timeout }}"), None)
    check(seed is not None, "no job takes its timeout from matrix.timeout")
    if seed is not None:
        check(seed.get("concurrency", {}).get("cancel-in-progress") is False,
              "a started producer must finish; new pushes may only supersede pending producers")
        check("matrix.pool" in seed.get("concurrency", {}).get("group", ""),
              "each seed pool must retain its own exclusive lane")
        steps = seed["steps"]
        tier = next((s for s in steps if s.get("id") == "tier"), {})
        check("--build-only" in shlex.split(tier.get("run", "")),
              "the seed writer must compile the Swift test products without running the suites")
        checkout = next((i for i, s in enumerate(steps) if str(s.get("uses", "")).startswith("actions/checkout@")), None)
        chmod = next((i for i, s in enumerate(steps) if ".build/go-path" in str(s.get("run", ""))
                      and "chmod -R u+w" in str(s.get("run", ""))), None)
        check(checkout is not None, "the seed job has no checkout")
        check(chmod is not None and checkout is not None and chmod < checkout,
              "the seed job must make .build/go-path writable before actions/checkout")
        if chmod is not None:
            check("|| true" in steps[chmod]["run"], "the Go cache chmod must not fail a workspace without one")

    for failure in FAILURES:
        print(f"FAIL: {failure}", file=sys.stderr)
    if not FAILURES:
        print("PASS: seed pools fit a cold seed; Go caches are writable before checkout")
    return 1 if FAILURES else 0


if __name__ == "__main__":
    raise SystemExit(main())
