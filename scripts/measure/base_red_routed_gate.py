#!/usr/bin/env python3
"""Would a PR-time gate that ran only the routed post-merge batch suites have caught the base-red culprits, per land tier?

base_red_land_tier.py (cmux#69231) splits the base-red culprits on feat-cmux-next by land tier: full (`pr pipeline /
linux` ran on the landed head) or affected (it did not). This prices a different lever: at PR time, run the post-merge
batch suites (.github/post-merge-batch.json, scripts/ci/post_merge_batch.py) that the PR's own changed files route to.

For each culprit PR in NOW's base-red rows since --since it reads the culprit commit's changed files (`git show`, no
GitHub read), routes them through the batch manifest (Suite.reached, the batch's own rule), and asks whether a suite that
went red in that row is among the routed ones. Two counts, because five suites (web, rust-workspaces, cmux-tui-spec,
tooling-tests, pr-pipeline-linux) list no paths and so route every change; their inner job routing is not modelled:
  caught_by_paths  a red suite with paths of its own was routed by the PR's files (a real routing hit);
  caught           any red suite was routed, every-change suites included (the upper bound).
A row naming no batch check (no check named, or a non-batch workflow such as `cmux-next guards`) is `unjudged`.

Cost: per suite, the median runner-minutes one batch run spent on its jobs (non-skipped job durations, from cached
`actions/runs/RUN/jobs` dumps in --batch-jobs); per landing, the sum over its routed suites; per tier, the mean over a
sample of landings of that tier x landings/day x the tier's share of the sample.

Measurement only: it changes no routing (a routing change is its own pull request).

    tools/now json > now.json
    for r in $(gh run list -w cmux-next-post-merge.yml -b feat-cmux-next -L 30 --json databaseId --jq '.[].databaseId'); do
      gh api "repos/manaflow-ai/cmux/actions/runs/$r/jobs?per_page=100" --jq '[.jobs[]|{name,conclusion,started_at,completed_at}]' > jobs/$r.json
    done
    python3 scripts/measure/base_red_routed_gate.py --now now.json --batch-jobs jobs --since 2026-11-25 [--cache tiers.json] [--json]

GitHub reads: base_red_land_tier's tier query, one per 2 PRs (culprits plus the sample); --cache keeps them.
"""

from __future__ import annotations

import argparse
import importlib.util
import json
import random
import statistics
import subprocess
import sys
from collections import Counter, defaultdict
from datetime import datetime, timedelta, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
BATCH_PREFIX = "cmux-next post-merge batch / "


def _load(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod  # post_merge_batch's dataclasses look their module up there
    spec.loader.exec_module(mod)
    return mod


brlt = _load("base_red_land_tier", ROOT / "scripts/measure/base_red_land_tier.py")
pmb = _load("post_merge_batch", ROOT / "scripts/ci/post_merge_batch.py")


def red_suites(checks: list[str], suites: dict) -> list[str]:
    """The batch suites a row's red checks name: 'cmux-next post-merge batch / web / Web tests › x' -> 'web'."""
    out = []
    for c in checks or []:
        if not c.startswith(BATCH_PREFIX):
            continue
        key = c[len(BATCH_PREFIX):].split(" / ")[0].strip()
        if key in suites and key not in out:
            out.append(key)
    return out


def routed(files: list[str], suites: dict) -> dict[str, str]:
    """suite -> 'paths' (its own paths matched) or 'every' (it lists no paths, so every change routes it)."""
    return {k: ("paths" if s.paths else "every") for k, s in suites.items() if s.reached(files)}


def verdict(reds: list[str], route: dict[str, str]) -> str:
    """'unjudged' (no batch suite named), 'paths' (a red suite with paths was routed), 'every' (only an every-change
    suite was), or 'missed'."""
    if not reds:
        return "unjudged"
    hit = [route[k] for k in reds if k in route]
    if "paths" in hit:
        return "paths"
    return "every" if hit else "missed"


def job_minutes(job: dict) -> float:
    if job.get("conclusion") in (None, "skipped") or not job.get("started_at") or not job.get("completed_at"):
        return 0.0
    a, b = (datetime.fromisoformat(job[k].replace("Z", "+00:00")) for k in ("started_at", "completed_at"))
    return max((b - a).total_seconds() / 60, 0.0)


def suite_minutes(runs: list[list[dict]], suites: dict) -> dict[str, float]:
    """Median runner-minutes per batch run each suite spent, over the runs where it ran at all."""
    per: dict[str, list[float]] = defaultdict(list)
    for jobs in runs:
        tot: Counter[str] = Counter()
        for j in jobs:
            key = j["name"].split(" / ")[0].strip()
            if key in suites:
                tot[key] += job_minutes(j)
        for k, m in tot.items():
            if m > 0:
                per[k].append(m)
    return {k: statistics.median(v) for k, v in per.items()}


def changed_files(sha: str) -> list[str]:
    out = subprocess.run(["git", "show", "--no-renames", "--name-only", "--format=", sha],
                         capture_output=True, text=True, cwd=ROOT).stdout
    return [line for line in out.splitlines() if line.strip()]


def landings(since: str) -> list[tuple[int, str]]:
    log = subprocess.run(["git", "log", "--first-parent", f"--since={since}", "--format=%H %s", "origin/feat-cmux-next"],
                         check=True, capture_output=True, text=True, cwd=ROOT).stdout
    out = {}
    for line in log.splitlines():
        sha, _, subj = line.partition(" ")
        if subj.endswith(")") and "(#" in subj:
            num = subj.rsplit("(#", 1)[1][:-1]
            if num.isdigit():
                out.setdefault(int(num), sha)
    return sorted(out.items())


def read_tiers(prs: list[int], cache: Path | None) -> dict[int, tuple[str, float | None]]:
    got: dict[int, tuple[str, float | None]] = {}
    if cache and cache.exists():
        got = {int(k): tuple(v) for k, v in json.loads(cache.read_text()).items()}
    want = [n for n in prs if n not in got]
    for i in range(0, len(want), brlt.CHUNK):
        part = want[i:i + brlt.CHUNK]
        data = brlt.gql(part)
        for n in part:
            if n in data:
                got[n] = brlt.tier(data[n])
        if cache:
            cache.write_text(json.dumps({str(k): list(v) for k, v in got.items()}))
    return got


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--now", required=True, help="`tools/now json` output")
    ap.add_argument("--batch-jobs", required=True, help="dir of RUN.json job lists from post-merge batch runs")
    ap.add_argument("--since", default="2026-11-25")
    ap.add_argument("--sample", type=int, default=60)
    ap.add_argument("--seed", type=int, default=7)
    ap.add_argument("--cache", type=Path, help="JSON of PR -> tier, read and written")
    ap.add_argument("--json", action="store_true")
    args = ap.parse_args(argv)

    suites = {k: s for k, s in pmb.load_manifest().items() if k != "drill"}
    rows = [r for r in json.load(open(args.now))["base_red_rate"]["rows"]
            if r.get("date", "") >= args.since and r.get("culprit_pr")]
    land = landings(args.since)
    sample = land[:]
    random.Random(args.seed).shuffle(sample)
    sample = sample[:args.sample]
    culprits = sorted({int(r["culprit_pr"]) for r in rows})
    tiers = read_tiers(sorted(set(culprits) | {n for n, _ in sample}), args.cache)

    # One verdict per culprit PR: its best row (paths > every > missed > unjudged).
    rank = {"paths": 3, "every": 2, "missed": 1, "unjudged": 0}
    per_pr: dict[int, str] = {}
    files_cache: dict[str, list[str]] = {}
    for r in rows:
        n, sha = int(r["culprit_pr"]), r.get("culprit") or ""
        files = files_cache.setdefault(sha, changed_files(sha) if sha else [])
        v = verdict(red_suites(r.get("checks") or [], suites), routed(files, suites)) if files else "unjudged"
        if rank[v] >= rank.get(per_pr.get(n, "unjudged"), 0):
            per_pr[n] = v

    mins = suite_minutes([json.loads(p.read_text()) for p in sorted(Path(args.batch_jobs).glob("*.json"))], suites)
    days = max((datetime.now(timezone.utc) - datetime.fromisoformat(args.since).replace(tzinfo=timezone.utc))
               / timedelta(days=1), 1)
    per_day = len(land) / days
    s_by_tier: dict[str, list[float]] = defaultdict(list)
    for n, sha in sample:
        t = tiers.get(n, ("unknown", None))[0]
        s_by_tier[t].append(sum(mins.get(k, 0.0) for k in routed(changed_files(sha), suites)))
    known = sum(len(v) for t, v in s_by_tier.items() if t != "unknown")

    out = {"since": args.since, "culprit_rows": len(rows), "culprit_prs": len(culprits),
           "landings_per_day": round(per_day, 1), "suite_median_min_per_batch_run": {k: round(v, 1) for k, v in sorted(mins.items())},
           "tiers": {}}
    for t in ("affected", "full"):
        prs = [n for n in culprits if tiers.get(n, ("unknown",))[0] == t]
        c = Counter(per_pr.get(n, "unjudged") for n in prs)
        judged = len(prs) - c["unjudged"]
        routed_mean = statistics.mean(s_by_tier[t]) if s_by_tier[t] else None
        share = len(s_by_tier[t]) / known if known else 0.0
        out["tiers"][t] = {
            "culprit_prs": len(prs), "judged": judged, "unjudged": c["unjudged"],
            "caught_by_paths": c["paths"], "caught": c["paths"] + c["every"], "missed": c["missed"],
            "sample_landings": len(s_by_tier[t]), "share": round(share, 3),
            "routed_batch_min_per_landing": round(routed_mean, 1) if routed_mean is not None else None,
            "runner_min_per_day": round(routed_mean * per_day * share) if routed_mean is not None else None,
        }
    if args.json:
        json.dump(out, sys.stdout, indent=2)
        print()
        return 0
    print(f"base-red culprits since {args.since}: {len(rows)} rows, {len(culprits)} PRs; {per_day:.0f} landings/day")
    for t, o in out["tiers"].items():
        print(f"{t}: {o['culprit_prs']} culprit PRs, {o['judged']} name a batch suite; caught {o['caught']}/{o['judged']} "
              f"(by a suite's own paths {o['caught_by_paths']}), missed {o['missed']}")
        if o["runner_min_per_day"] is not None:
            print(f"  routed batch suites: {o['routed_batch_min_per_landing']} min/landing x {per_day:.0f}/day x "
                  f"{o['share']:.0%} share = ~{o['runner_min_per_day']} runner-min/day")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
