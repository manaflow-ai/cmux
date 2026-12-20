#!/usr/bin/env python3
"""Replays finished post-merge batch runs with and without judge-early (cmux-next-post-merge.yml), and prices it.

cmux#71098 found a post-merge red's range narrowed a median 7.1 h after its culprit landed: 1.5 h to the next
batch, 2.1 h of batch (the judge needs every suite, so it waits on pr-pipeline-linux, ~105 min), then 2.6 h of
bisect probes. judge-early needs only the fast suites (the workflow's env POST_MERGE_EARLY_SUITES) and starts their
bisects as soon as they end. For each batch run this reads its jobs and reports, per red suite job, when its bisect
starts today (the final judge's start) and with judge-early (the last early suite job's end), and what judge-early
costs: one more judge-sized job per batch.

  base_red_early_judge.py --runs 8                 # reads the last 8 finished batch runs (2 + 8 gh calls)
  base_red_early_judge.py --jobs-dir DIR           # replays saved jobs: DIR/<run id>.tsv, name<TAB>conclusion<TAB>start<TAB>end
  base_red_early_judge.py --jobs-dir DIR --batches-per-day 12 --json
"""
from __future__ import annotations

import argparse
import json
import statistics
import subprocess
import sys
from datetime import datetime, timezone
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[2]
WORKFLOW = ROOT / ".github" / "workflows" / "cmux-next-post-merge.yml"


def early_suites(workflow: Path = WORKFLOW) -> list[str]:
    return [s for s in yaml.load(workflow.read_text(), Loader=getattr(yaml, "CSafeLoader", yaml.SafeLoader))["env"]["POST_MERGE_EARLY_SUITES"].split(",") if s]


def ts(value: str) -> datetime:
    return datetime.strptime(value, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)


def replay(jobs: list[tuple[str, str, str, str]], early: list[str]) -> dict | None:
    """One batch run's jobs (name, conclusion, started, completed) -> minutes after plan's start that the reds'
    bisects start, today and with judge-early. None for a run with no plan or no final judge (cancelled, unjudged)."""
    plan = next((j for j in jobs if j[0] == "plan" and j[2]), None)
    judge = next((j for j in jobs if j[0] == "judge" and j[2] and j[3]), None)
    if not plan or not judge:
        return None
    t0 = ts(plan[2])
    minutes = lambda v: round((ts(v) - t0).total_seconds() / 60, 1)  # noqa: E731
    suite_jobs = [(name.partition(" / ")[0], name, c, s, e) for name, c, s, e in jobs if " / " in name and e]
    early_end = max((minutes(e) for suite, _, _, _, e in suite_jobs if suite in early), default=minutes(plan[3]))
    final = minutes(judge[2])
    reds = [(suite, name) for suite, name, c, _, _ in suite_jobs if c == "failure"]
    return {"early_judge_start": early_end, "final_judge_start": final, "judge_minutes": round(minutes(judge[3]) - final, 1),
            "reds": len(reds), "early_reds": sum(1 for suite, _ in reds if suite in early)}


def summarize(runs: dict[str, dict], batches_per_day: float) -> dict:
    rows = [r for r in runs.values() if r]
    reds = sum(r["reds"] for r in rows)
    early_reds = sum(r["early_reds"] for r in rows)
    saved = [r["final_judge_start"] - r["early_judge_start"] for r in rows for _ in range(r["early_reds"])]
    judge_minutes = statistics.median(r["judge_minutes"] for r in rows) if rows else 0.0
    return {
        "runs": len(rows),
        "reds": reds,
        "early_reds": early_reds,
        "early_share": round(early_reds / reds, 3) if reds else 0.0,
        "bisect_start_before_min": statistics.median(r["final_judge_start"] for r in rows) if rows else 0.0,
        "bisect_start_after_min_early_reds": statistics.median(r["early_judge_start"] for r in rows) if rows else 0.0,
        "saved_min_per_early_red_median": round(statistics.median(saved), 1) if saved else 0.0,
        "judge_minutes_median": judge_minutes,
        "batches_per_day": batches_per_day,
        "cost_runner_min_per_day": round(judge_minutes * batches_per_day, 1),
    }


def read_tsv(path: Path) -> list[tuple[str, str, str, str]]:
    out = []
    for line in path.read_text().splitlines():
        parts = (line.split("\t") + ["", "", "", ""])[:4]
        out.append(tuple(parts))
    return out


def gh_json(*args: str):
    return json.loads(subprocess.run(["gh", *args], check=True, capture_output=True, text=True).stdout)


def fetch(n: int) -> tuple[dict[str, list], float]:
    runs = gh_json("run", "list", "-w", "cmux-next-post-merge.yml", "-b", "feat-cmux-next", "-L", "300",
                   "--json", "databaseId,displayTitle,createdAt,status")
    batches = [r for r in runs if str(r.get("displayTitle", "")).startswith("batch")]
    span = (ts(batches[0]["createdAt"]) - ts(batches[-1]["createdAt"])).total_seconds() / 86400 if len(batches) > 1 else 0
    per_day = round((len(batches) - 1) / span, 1) if span else 0.0
    out = {}
    for r in [b for b in batches if b.get("status") == "completed"][:n]:
        jobs = gh_json("run", "view", str(r["databaseId"]), "--json", "jobs")["jobs"]
        out[str(r["databaseId"])] = [(j.get("name") or "", j.get("conclusion") or "", j.get("startedAt") or "",
                                      j.get("completedAt") or "") for j in jobs]
    return out, per_day


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--jobs-dir", type=Path, help="saved jobs, one <run id>.tsv per batch run")
    ap.add_argument("--runs", type=int, default=8, help="without --jobs-dir: how many finished batch runs to read")
    ap.add_argument("--batches-per-day", type=float, default=0.0, help="default: measured from the run list (or 12)")
    ap.add_argument("--json", action="store_true")
    args = ap.parse_args(argv)
    early = early_suites()
    if args.jobs_dir:
        jobs = {p.stem: read_tsv(p) for p in sorted(args.jobs_dir.glob("*.tsv"))}
        per_day = args.batches_per_day or 12.0
    else:
        jobs, measured = fetch(args.runs)
        per_day = args.batches_per_day or measured or 12.0
    runs = {rid: replay(js, early) for rid, js in jobs.items()}
    total = summarize(runs, per_day)
    if args.json:
        print(json.dumps({"runs": runs, "summary": total}, indent=2))
        return 0
    print("| batch run | reds | early-suite reds | bisect start now (min) | with judge-early (min) |")
    print("|---|---|---|---|---|")
    for rid, r in runs.items():
        if r:
            print(f"| {rid} | {r['reds']} | {r['early_reds']} | {r['final_judge_start']} | {r['early_judge_start']} |")
    print()
    for k, v in total.items():
        print(f"{k}: {v}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
