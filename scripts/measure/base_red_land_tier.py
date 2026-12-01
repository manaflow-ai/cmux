#!/usr/bin/env python3
"""Which land tier the base-red culprits on feat-cmux-next landed on, and what gating them would cost.

The affected land tier (scripts/ci/head_tier.py, since 2026-11-26) lands a head without pr-pipeline.yml's `linux`
and `web-browser` jobs; the post-merge batch and the hourly full tier on the branch head catch what they would have.
A base red whose culprit landed that way broke a step its PR never ran. This reads, for each culprit PR in the base-red
rows NOW records (cmuxterm-hq tools/fleet-reconcilers/now_base_reds_per_100.py), whether `pr pipeline / linux` ran on
its head, groups the affected-tier culprits by the batch check that went red, and prices running the linux job on every
affected-tier landing from a sample of recent landings (median linux job minutes x affected-tier landings per day).

Measurement only: it changes no routing (pr_router.py's landing_gates / NIGHTLY_GATE_JOBS stay as they are).

    tools/now json > now.json
    python3 scripts/measure/base_red_land_tier.py --now now.json --since 2026-11-25 [--sample 60] [--json]

GitHub reads: one GraphQL query per 2 PRs (culprits plus the sample), about 4 points each.
"""

from __future__ import annotations

import argparse
import json
import random
import re
import statistics
import subprocess
import sys
from collections import Counter
from datetime import datetime, timedelta, timezone

REPO = ("manaflow-ai", "cmux")
LINUX = "pr pipeline / linux"
ROUTER = "pr router"
BATCH_PREFIX = "cmux-next post-merge batch / "
CHUNK = 2  # more PRs per query hit GraphQL's resource limit (100 suites x 2 filtered check-run lists each)

_FIELDS = """number mergedAt commits(last:1){nodes{commit{checkSuites(first:100){nodes{
  l:checkRuns(first:2,filterBy:{checkName:"%s"}){nodes{conclusion startedAt completedAt}}
  r:checkRuns(first:2,filterBy:{checkName:"%s"}){nodes{conclusion}}}}}}}""" % (LINUX, ROUTER)


def gql(prs: list[int]) -> dict[int, dict]:
    parts = " ".join(f"p{n}:pullRequest(number:{n}){{{_FIELDS}}}" for n in prs)
    query = "query($owner:String!,$name:String!){repository(owner:$owner,name:$name){%s}}" % parts
    out = subprocess.run(["gh", "api", "graphql", "-f", f"owner={REPO[0]}", "-f", f"name={REPO[1]}",
                          "-f", f"query={query}"], capture_output=True, text=True).stdout
    # A resource-limit error still returns the rest of the data; a PR whose suites came back null reads as unknown.
    repo = ((json.loads(out) if out.strip() else {}).get("data") or {}).get("repository") or {}
    return {int(k[1:]): v for k, v in repo.items() if v}


def tier(pr: dict) -> tuple[str, float | None]:
    """('full' | 'affected' | 'unknown', linux job minutes when it ran). Full: the linux job ran (not skipped) on the
    landed head. Affected: the router passed and no linux job ran. Unknown: no router verdict on the head."""
    nodes = (pr.get("commits") or {}).get("nodes") or []
    suites = nodes[0]["commit"]["checkSuites"]["nodes"] if nodes else []
    linux = [r for s in suites if s and s.get("l") for r in s["l"]["nodes"] or []
             if r["conclusion"] not in (None, "SKIPPED")]
    router = [r for s in suites if s and s.get("r") for r in s["r"]["nodes"] or [] if r["conclusion"] == "SUCCESS"]
    if linux:
        run = linux[-1]
        mins = None
        if run.get("startedAt") and run.get("completedAt"):
            a, b = (datetime.fromisoformat(run[k].replace("Z", "+00:00")) for k in ("startedAt", "completedAt"))
            mins = (b - a).total_seconds() / 60
        return "full", mins
    return ("affected" if router else "unknown"), None


def read_all(prs: list[int]) -> dict[int, dict]:
    got: dict[int, dict] = {}
    for i in range(0, len(prs), CHUNK):
        got.update(gql(prs[i:i + CHUNK]))
    return got


def sample_landings(now_rows_since: str, n: int, seed: int) -> list[int]:
    """N PR numbers squash-merged to feat-cmux-next since the window start, from `git log` (no GitHub read)."""
    log = subprocess.run(["git", "log", "--first-parent", f"--since={now_rows_since}", "--format=%s",
                          "origin/feat-cmux-next"], check=True, capture_output=True, text=True).stdout
    prs = sorted({int(m.group(1)) for line in log.splitlines() if (m := re.search(r"\(#(\d+)\)$", line))})
    random.Random(seed).shuffle(prs)
    return prs[:n], len(prs)


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--now", required=True, help="`tools/now json` output")
    ap.add_argument("--since", default="2026-11-25")
    ap.add_argument("--sample", type=int, default=60, help="recent landings sampled for the tier share and linux minutes")
    ap.add_argument("--seed", type=int, default=7)
    ap.add_argument("--json", action="store_true")
    args = ap.parse_args(argv)

    rows = [r for r in json.load(open(args.now))["base_red_rate"]["rows"]
            if r.get("date", "") >= args.since and r.get("culprit_pr")]
    culprits = sorted({int(r["culprit_pr"]) for r in rows})
    sample, landed = sample_landings(args.since, args.sample, args.seed)
    data = read_all(sorted(set(culprits) | set(sample)))

    tiers = {n: tier(data[n]) for n in data}
    by_tier = Counter(tiers.get(n, ("unknown", None))[0] for n in culprits)
    groups: Counter[str] = Counter()
    for r in rows:
        if tiers.get(int(r["culprit_pr"]), ("unknown",))[0] != "affected":
            continue
        check = (r.get("checks") or ["(no check named)"])[0]
        groups[check.removeprefix(BATCH_PREFIX)] += 1

    st = [tiers[n] for n in sample if n in tiers]
    s_aff = sum(1 for t, _ in st if t == "affected")
    s_known = sum(1 for t, _ in st if t != "unknown")
    linux_mins = [m for t, m in st if t == "full" and m is not None]
    days = max((datetime.now(timezone.utc) - datetime.fromisoformat(args.since).replace(tzinfo=timezone.utc))
               / timedelta(days=1), 1)
    per_day = landed / days
    aff_share = s_aff / s_known if s_known else 0.0
    med = statistics.median(linux_mins) if linux_mins else None
    cost = med * per_day * aff_share if med is not None else None

    out = {
        "since": args.since, "culprit_rows": len(rows), "culprit_prs": len(culprits),
        "culprits_by_tier": dict(by_tier),
        "affected_tier_rows_by_check": groups.most_common(),
        "sample": {"prs": len(st), "affected": s_aff, "known": s_known, "affected_share": round(aff_share, 3)},
        "landings_per_day": round(per_day, 1),
        "linux_job_median_min": round(med, 1) if med is not None else None,
        "linux_on_every_affected_landing_runner_min_per_day": round(cost) if cost is not None else None,
    }
    if args.json:
        json.dump(out, sys.stdout, indent=2)
        print()
        return 0
    print(f"base-red culprits since {args.since}: {len(rows)} rows, {len(culprits)} PRs")
    print("  by land tier: " + ", ".join(f"{k} {v}" for k, v in by_tier.most_common()))
    print("affected-tier culprit rows by the batch check that went red:")
    for check, n in groups.most_common(12):
        print(f"  {n:4d}  {check}")
    print(f"sample of {len(st)} landings: {s_aff} affected of {s_known} known ({aff_share:.0%}); "
          f"{per_day:.0f} landings/day")
    if cost is not None:
        print(f"linux job median {med:.1f} min -> running it on every affected-tier landing: ~{cost:.0f} runner-min/day")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
