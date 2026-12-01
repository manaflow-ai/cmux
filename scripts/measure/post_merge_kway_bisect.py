#!/usr/bin/env python3
"""What a k-way post-merge bisect would cost and save, replayed on the probe runs of cmux-next-post-merge.yml.

scripts/ci/post_merge_batch.py bisects a red one probe at a time: each probe's judge dispatches the next, so a range of
n commits takes about log2(n) rounds of one probe each. With POST_MERGE_BISECT_WAYS=k the judge probes k-1 evenly
spaced commits per round, so the range shrinks k-fold a round: about log_k(n) rounds, k-1 probes each.

This groups the window's probe runs into bisect chains (one suite job; a chain ends at its confirm runs or a gap of
CHAIN_GAP_MIN), reads each chain's range from the first-parent history (its oldest to newest probed commit), and for
each k replays:

  rounds_k  = 2 (the probe on the batch's own commit, then the good anchor) + bisect rounds of the range at k ways
  wall_k    = rounds_k x (round time), a round being the slowest of its k-1 probes (resampled from the chain's own
              probe durations) plus the chain's own measured hand-off gap between probes
  runner_k  = probes_k x the chain's mean probe minutes (run start to last update: an upper bound on runner time)

    gh api --paginate 'repos/manaflow-ai/cmux/actions/workflows/cmux-next-post-merge.yml/runs?branch=feat-cmux-next&per_page=100' \\
      --jq '.workflow_runs[] | {id, display_title, status, conclusion, created_at, run_started_at, updated_at}' > runs.jsonl
    git rev-list --first-parent origin/feat-cmux-next --since=2026-11-15 > fp.txt
    python3 scripts/measure/post_merge_kway_bisect.py --runs runs.jsonl --first-parent fp.txt [--ways 2,3,4,8] [--json]
"""

from __future__ import annotations

import argparse
import json
import math
import random
import statistics
from datetime import datetime

CHAIN_GAP_MIN = 90
PREFIX = "probe "


def ts(value: str) -> datetime:
    return datetime.fromisoformat(value.replace("Z", "+00:00"))


def minutes(run: dict) -> float:
    return (ts(run["updated_at"]) - ts(run.get("run_started_at") or run["created_at"])).total_seconds() / 60


def parse_title(title: str) -> tuple[str, str, str, bool] | None:
    """('suite', 'only', 'sha', is_confirm) from a probe run's title (post_merge_batch.probe_title)."""
    if not title.startswith(PREFIX):
        return None
    words = title[len(PREFIX):].split(" ")
    if len(words) < 4 or words[2] != "at":
        return None
    return words[0], words[1], words[3], "confirm" in words[4:]


def chains(runs: list[dict]) -> list[list[dict]]:
    """Each bisect chain's non-confirm probe runs, oldest first. A chain ends at a confirm run of its job or a gap."""
    by_job: dict[tuple[str, str], list[dict]] = {}
    for run in sorted(runs, key=lambda r: r["created_at"]):
        parsed = parse_title(run.get("display_title") or "")
        if parsed and run.get("status") == "completed":
            by_job.setdefault(parsed[:2], []).append({**run, "_sha": parsed[2], "_confirm": parsed[3]})
    out: list[list[dict]] = []
    for seq in by_job.values():
        cur: list[dict] = []
        last = None
        for run in seq:
            gap = (ts(run["created_at"]) - last).total_seconds() / 60 if last else 0
            if run["_confirm"] or gap > CHAIN_GAP_MIN:
                if cur:
                    out.append(cur)
                cur = []
            if not run["_confirm"] and run.get("conclusion") in ("success", "failure"):
                cur.append(run)
            last = ts(run["updated_at"])
        if cur:
            out.append(cur)
    return out


def bisect_rounds(n: int, ways: int) -> int:
    """Rounds to narrow a range of n commits (good excluded, bad included) to one, probing ways-1 commits a round."""
    rounds = 0
    while n > 1:
        n = math.ceil(n / ways)
        rounds += 1
    return rounds


def chain_range(chain: list[dict], index: dict[str, int]) -> int | None:
    pos = [index[r["_sha"]] for r in chain if r["_sha"] in index]
    if len(pos) < 2:
        return None
    return max(pos) - min(pos)


def hand_off_gap(chain: list[dict]) -> float:
    gaps = [(ts(b.get("run_started_at") or b["created_at"]) - ts(a["updated_at"])).total_seconds() / 60
            for a, b in zip(chain, chain[1:])]
    gaps = [g for g in gaps if g >= 0]
    return statistics.median(gaps) if gaps else 0.0


def round_minutes(durations: list[float], probes: int, rng: random.Random, draws: int = 200) -> float:
    """The expected slowest of `probes` probe durations, resampled from the chain's own."""
    if probes <= 1:
        return statistics.mean(durations)
    return statistics.mean(max(rng.choice(durations) for _ in range(probes)) for _ in range(draws))


def replay(runs: list[dict], first_parent: list[str], ways: list[int], seed: int = 1) -> dict:
    index = {sha: i for i, sha in enumerate(reversed(first_parent))}  # oldest first
    rng = random.Random(seed)
    span_days = 0.0
    stamps = [ts(r["created_at"]) for r in runs]
    if stamps:
        span_days = max((max(stamps) - min(stamps)).total_seconds() / 86400, 1 / 24)
    rows = []
    for chain in chains(runs):
        n = chain_range(chain, index)
        if not n or n < 2:
            continue
        durations = [minutes(r) for r in chain]
        gap = hand_off_gap(chain)
        row = {"job": " ".join(parse_title(chain[0]["display_title"])[:2]), "range": n, "probes_run": len(chain),
               "actual_hours": (ts(chain[-1]["updated_at"]) - ts(chain[0]["created_at"])).total_seconds() / 3600}
        for k in ways:
            rounds = 2 + bisect_rounds(n, k)
            probes = 2 + (k - 1) * bisect_rounds(n, k)
            row[f"k{k}"] = {"rounds": rounds, "probes": probes,
                            "wall_hours": (2 * (statistics.mean(durations) + gap)
                                           + bisect_rounds(n, k) * (round_minutes(durations, k - 1, rng) + gap)) / 60,
                            "runner_min": probes * statistics.mean(durations)}
        rows.append(row)
    summary = {"chains": len(rows), "window_days": round(span_days, 2), "ways": {}}
    for k in ways:
        if not rows:
            break
        summary["ways"][k] = {
            "median_rounds": statistics.median(r[f"k{k}"]["rounds"] for r in rows),
            "median_wall_hours": round(statistics.median(r[f"k{k}"]["wall_hours"] for r in rows), 2),
            "probes": sum(r[f"k{k}"]["probes"] for r in rows),
            "runner_min_per_day": round(sum(r[f"k{k}"]["runner_min"] for r in rows) / span_days),
        }
    if rows:
        summary["median_range"] = statistics.median(r["range"] for r in rows)
        summary["median_actual_hours"] = round(statistics.median(r["actual_hours"] for r in rows), 2)
    return {"summary": summary, "rows": rows}


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--runs", required=True, help="the workflow's runs, one JSON object a line")
    ap.add_argument("--first-parent", required=True, help="git rev-list --first-parent of the branch, newest first")
    ap.add_argument("--ways", default="2,3,4,8")
    ap.add_argument("--json", action="store_true")
    args = ap.parse_args(argv)
    runs = [json.loads(line) for line in open(args.runs) if line.strip()]
    first_parent = [line.strip() for line in open(args.first_parent) if line.strip()]
    ways = [int(w) for w in args.ways.split(",")]
    out = replay(runs, first_parent, ways)
    if args.json:
        print(json.dumps(out, indent=1))
        return 0
    s = out["summary"]
    print(f"{s['chains']} bisect chains over {s['window_days']} days; median range {s.get('median_range')} commits; "
          f"median measured chain {s.get('median_actual_hours')} h")
    print("| k | median rounds | median bisect h | probes | runner-min/day |")
    print("|---|---|---|---|---|")
    for k, v in s["ways"].items():
        print(f"| {k} | {v['median_rounds']} | {v['median_wall_hours']} | {v['probes']} | {v['runner_min_per_day']} |")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
