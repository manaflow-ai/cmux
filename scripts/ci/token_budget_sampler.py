#!/usr/bin/env python3
"""Sample this job's GITHUB_TOKEN core budget (ci-token-budget-sampler.yml).

`sample` reads GET /rate_limit, which does not count against the budget,
every SAMPLE_SECONDS until --minutes have passed, and writes one CSV row per
read: the UTC time, remaining, used, limit and the bucket's reset (epoch).
The reset tells the buckets apart: GitHub keeps more than one GITHUB_TOKEN
bucket for the repository and a job's token draws on one of them.

`summary` reads one or more of those CSVs and prints one `token-budget-hour:`
line per bucket hour (a bucket's window is the hour before its reset): the
peak `used`, how many minutes after the window opened the bucket first hit
0 remaining, how many sampled minutes it sat at 0, and how much was spent
in the window's first 5 minutes (the burst of waiters released at reset).
With GITHUB_STEP_SUMMARY set it also writes those rows as a Markdown table.

`consumers` names who spent it. It lists the Actions runs active in the
sampled window (GET /actions/runs?created>=..., at most CONSUMER_PAGES
pages of runs created from 10 minutes before the window to its end, in
5-minute created ranges: the only reads that cost budget here) and splits each read-to-read
rise of `used` evenly across the runs in progress over that gap. It prints
one `token-budget-consumer:` line per workflow, most spend first (estimated
units, run count, top run), and `token-budget-top-run:` lines for the
heaviest runs. An estimate: a run's share is its overlap with the spend, not
its own calls; the per-call gh-call lines in a run's log are the exact
figure for the run it names. A listing that fails (a dry pool answers 403)
prints a warning and no consumers.

Stop condition: the deadline (--minutes, at most MAX_MINUTES). A failed read
is logged and skipped; MAX_FAILURES failures in a row end the run, since the
endpoint is then unreachable and the series would be empty anyway.
"""

from __future__ import annotations

import argparse
import csv
import http.client
import datetime as dt
import json
import os
import sys
import time
import urllib.error
import urllib.request
from typing import Callable

API = os.environ.get("GITHUB_API_URL", "https://api.github.com").rstrip("/")
SAMPLE_SECONDS = 5
MAX_MINUTES = 120
MAX_FAILURES = 12
FIELDS = ("time", "remaining", "used", "limit", "reset")


def read_core(token: str) -> dict[str, int]:
    request = urllib.request.Request(f"{API}/rate_limit", headers={
        "Accept": "application/vnd.github+json",
        "Authorization": f"Bearer {token}",
        "X-GitHub-Api-Version": "2022-11-28",
        "User-Agent": "cmux-token-budget-sampler",
    })
    with urllib.request.urlopen(request, timeout=15) as response:
        core = json.load(response)["resources"]["core"]
    return {key: int(core[key]) for key in ("remaining", "used", "limit", "reset")}


def sample(token: str, minutes: float, out: str, *,
           read: Callable[[str], dict[str, int]] = read_core,
           now: Callable[[], float] = time.monotonic,
           wall: Callable[[], float] = time.time,
           sleep: Callable[[float], None] = time.sleep) -> int:
    # The deadline and pacing use the monotonic clock, so a clock change neither stretches nor cuts the window.
    deadline = now() + minutes * 60
    rows = failures = 0
    buckets: set[int] = set()
    with open(out, "w", newline="", encoding="utf-8") as handle:
        writer = csv.DictWriter(handle, fieldnames=FIELDS)
        writer.writeheader()
        while now() < deadline:
            started = now()
            try:
                core = read(token)
            except (urllib.error.URLError, OSError, KeyError, ValueError) as error:
                failures += 1
                print(f"read failed ({failures} in a row): {error}", file=sys.stderr)
                if failures >= MAX_FAILURES:
                    print("token-budget: too many failed reads; stopping", file=sys.stderr)
                    break
            else:
                failures = 0
                stamp = dt.datetime.fromtimestamp(wall(), dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
                writer.writerow({"time": stamp, **core})
                handle.flush()
                rows += 1
                if core["reset"] not in buckets:
                    buckets.add(core["reset"])
                    reset = dt.datetime.fromtimestamp(core["reset"], dt.timezone.utc).strftime("%H:%M:%SZ")
                    print(f"token-budget: {stamp} bucket resets {reset}: {core['remaining']} of {core['limit']} left")
            sleep(max(0.0, min(SAMPLE_SECONDS - (now() - started), deadline - now())))
    print(f"token-budget: {rows} reads written to {out}")
    return 0 if rows else 1


def hours(paths: list[str]) -> list[dict[str, object]]:
    """One row per (reset, limit) bucket window seen in the CSVs at `paths`."""
    windows: dict[tuple[int, int], list[tuple[float, int, int]]] = {}
    for path in paths:
        with open(path, newline="", encoding="utf-8") as handle:
            for row in csv.DictReader(handle):
                try:
                    stamp = dt.datetime.strptime(row["time"], "%Y-%m-%dT%H:%M:%SZ").replace(
                        tzinfo=dt.timezone.utc).timestamp()
                    key = (int(row["reset"]), int(row["limit"]))
                    windows.setdefault(key, []).append((stamp, int(row["used"]), int(row["remaining"])))
                except (KeyError, ValueError):
                    continue
    out: list[dict[str, object]] = []
    for (reset, limit), reads in sorted(windows.items()):
        reads.sort()
        opened = reset - 3600
        dry = [stamp for stamp, _, remaining in reads if remaining <= 0]
        early = [used for stamp, used, _ in reads if stamp - opened <= 300]
        # Minutes at 0: each read at 0 stands for the gap to the next read, capped at the sample interval's double.
        at_zero = 0.0
        for (stamp, _, remaining), (after, _, _) in zip(reads, reads[1:]):
            if remaining <= 0:
                at_zero += min(after - stamp, 2 * SAMPLE_SECONDS)
        out.append({
            "window": dt.datetime.fromtimestamp(opened, dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
            "limit": limit,
            "peak_used": max(used for _, used, _ in reads),
            "dry_after_min": round((dry[0] - opened) / 60, 1) if dry else None,
            "minutes_at_zero": round(at_zero / 60, 1),
            "first_5_min_used": max(early) if early else None,
            "reads": len(reads),
            "seen_from": dt.datetime.fromtimestamp(reads[0][0], dt.timezone.utc).strftime("%H:%M:%SZ"),
            "seen_to": dt.datetime.fromtimestamp(reads[-1][0], dt.timezone.utc).strftime("%H:%M:%SZ"),
        })
    return out


CONSUMER_PAGES = 50
SLICE = 300
SLICE_LEAD = 600
TOP = 10


def _epoch(value: object) -> float | None:
    if not isinstance(value, str) or not value:
        return None
    try:
        return dt.datetime.strptime(value, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=dt.timezone.utc).timestamp()
    except ValueError:
        return None


def series(paths: list[str]) -> list[tuple[float, int, int]]:
    """(time, used, reset) reads from the CSVs at `paths`, oldest first."""
    reads: list[tuple[float, int, int]] = []
    for path in paths:
        with open(path, newline="", encoding="utf-8") as handle:
            for row in csv.DictReader(handle):
                stamp = _epoch(row.get("time"))
                try:
                    if stamp is not None:
                        reads.append((stamp, int(row["used"]), int(row["reset"])))
                except (KeyError, ValueError):
                    continue
    return sorted(reads)


def list_runs(token: str, repository: str, since: float, until: float | None = None) -> list[dict[str, object]]:
    """Runs created from SLICE_LEAD before the window to its end, newest first, in SLICE-long created ranges.

    The listing answers at most 1000 runs per query, and this repository starts
    about 120 runs a minute (2026-12-09 17:00-17:25Z: 2960 runs), so one open
    range covered only the last 7 minutes and none of the spend.
    """
    stamp = lambda value: dt.datetime.fromtimestamp(value, dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    end = until if until is not None else time.time()
    runs: list[dict[str, object]] = []
    pages = 0
    start = since - SLICE_LEAD
    while start < end and pages < CONSUMER_PAGES:
        created = f"{stamp(start)}..{stamp(min(start + SLICE, end) - 1)}"
        for page in range(1, 11):
            pages += 1
            request = urllib.request.Request(
                f"{API}/repos/{repository}/actions/runs?per_page=100&page={page}&exclude_pull_requests=true&created={created}",
                headers={
                    "Accept": "application/vnd.github+json",
                    "Authorization": f"Bearer {token}",
                    "X-GitHub-Api-Version": "2022-11-28",
                    "User-Agent": "cmux-token-budget-sampler",
                })
            with urllib.request.urlopen(request, timeout=30) as response:
                batch = json.load(response).get("workflow_runs") or []
            runs.extend(batch)
            if len(batch) < 100 or pages >= CONSUMER_PAGES:
                break
        start += SLICE
    return runs


def attribute(reads: list[tuple[float, int, int]], runs: list[dict[str, object]],
              now: float) -> tuple[dict[str, dict[str, object]], dict[int, float]]:
    """Split each rise of `used` between two reads of one bucket across the runs in progress then."""
    spans: list[tuple[float, float, str, int]] = []
    for run in runs:
        start = _epoch(run.get("run_started_at")) or _epoch(run.get("created_at"))
        if start is None:
            continue
        end = now if run.get("status") != "completed" else (_epoch(run.get("updated_at")) or now)
        spans.append((start, end, str(run.get("name") or run.get("path") or "?"), int(run.get("id") or 0)))
    per_run: dict[int, float] = {}
    names: dict[int, str] = {}
    unattributed = 0.0
    for (stamp, used, reset), (after, used_after, reset_after) in zip(reads, reads[1:]):
        if reset != reset_after or used_after <= used:
            continue
        active = [(name, run_id) for start, end, name, run_id in spans if start < after and end > stamp]
        if not active:
            unattributed += used_after - used
            continue
        share = (used_after - used) / len(active)
        for name, run_id in active:
            per_run[run_id] = per_run.get(run_id, 0.0) + share
            names[run_id] = name
    workflows: dict[str, dict[str, object]] = {}
    for run_id, spent in per_run.items():
        entry = workflows.setdefault(names[run_id], {"units": 0.0, "runs": 0, "top_run": run_id, "top_units": 0.0})
        entry["units"] = float(entry["units"]) + spent
        entry["runs"] = int(entry["runs"]) + 1
        if spent > float(entry["top_units"]):
            entry["top_run"], entry["top_units"] = run_id, spent
    if unattributed:
        workflows["(no run in progress)"] = {"units": unattributed, "runs": 0, "top_run": 0, "top_units": 0.0}
    return workflows, {run_id: per_run[run_id] for run_id in per_run}


def consumers(paths: list[str], token: str, repository: str, step_summary: str | None, *,
              runs: Callable[..., list[dict[str, object]]] = list_runs,
              now: Callable[[], float] = time.time) -> int:
    reads = series(paths)
    if len(reads) < 2:
        print("token-budget-consumer: fewer than two reads; nothing to attribute")
        return 0
    try:
        listed = runs(token, repository, reads[0][0], reads[-1][0])
    except (urllib.error.URLError, OSError, KeyError, ValueError, http.client.HTTPException) as error:
        print(f"::warning title=GITHUB_TOKEN consumers unread::the Actions run listing failed ({error}); "
              "no consumers this window (the gh-call lines in each run's log still count its calls)")
        return 0
    workflows, per_run = attribute(reads, listed, now())
    total = sum(float(entry["units"]) for entry in workflows.values()) or 1.0
    start = dt.datetime.fromtimestamp(reads[0][0], dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    end = dt.datetime.fromtimestamp(reads[-1][0], dt.timezone.utc).strftime("%H:%M:%SZ")
    ranked = sorted(workflows.items(), key=lambda item: -float(item[1]["units"]))[:TOP]
    for name, entry in ranked:
        print(f"token-budget-consumer: window={start}..{end} est_units={float(entry['units']):.0f} "
              f"share={100 * float(entry['units']) / total:.0f}% runs={entry['runs']} top_run={entry['top_run']} "
              f"workflow={name}")
    for run_id, spent in sorted(per_run.items(), key=lambda item: -item[1])[:TOP]:
        print(f"token-budget-top-run: run={run_id} est_units={spent:.0f}")
    if step_summary and ranked:
        with open(step_summary, "a", encoding="utf-8") as handle:
            handle.write(f"### GITHUB_TOKEN spend by workflow, {start}..{end} (estimate: spend split across runs in progress)\n\n")
            handle.write("| workflow | est. units | share | runs | top run |\n|---|---|---|---|---|\n")
            for name, entry in ranked:
                handle.write(f"| {name} | {float(entry['units']):.0f} | {100 * float(entry['units']) / total:.0f}% | "
                             f"{entry['runs']} | {entry['top_run']} |\n")
    return 0


def summary(paths: list[str], step_summary: str | None) -> int:
    rows = hours(paths)
    for row in rows:
        print("token-budget-hour: " + " ".join(f"{key}={value}" for key, value in row.items()))
        if row["dry_after_min"] is not None:
            # The detector for the pace (github_token_pace.py): a paced hour never runs dry before its reset.
            print(f"::warning title=GITHUB_TOKEN pool dry::the hour from {row['window']} ran dry "
                  f"{row['dry_after_min']} min in ({row['minutes_at_zero']} min at zero); a paced hour does not")
    if step_summary and rows:
        keys = list(rows[0])
        with open(step_summary, "a", encoding="utf-8") as handle:
            handle.write("### GITHUB_TOKEN budget per bucket hour\n\n")
            handle.write("| " + " | ".join(keys) + " |\n|" + "---|" * len(keys) + "\n")
            for row in rows:
                handle.write("| " + " | ".join("-" if row[k] is None else str(row[k]) for k in keys) + " |\n")
    return 0 if rows else 1


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    run = sub.add_parser("sample")
    run.add_argument("--minutes", type=float, required=True)
    run.add_argument("--out", required=True)
    summarize = sub.add_parser("summary")
    summarize.add_argument("csv", nargs="+")
    who = sub.add_parser("consumers")
    who.add_argument("--repository", default=os.environ.get("GITHUB_REPOSITORY", "manaflow-ai/cmux"))
    who.add_argument("csv", nargs="+")
    args = parser.parse_args(argv)
    if args.command == "summary":
        return summary(args.csv, os.environ.get("GITHUB_STEP_SUMMARY"))
    token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN") or ""
    if not token:
        print("token-budget: GH_TOKEN is required", file=sys.stderr)
        return 2
    if args.command == "consumers":
        return consumers(args.csv, token, args.repository, os.environ.get("GITHUB_STEP_SUMMARY"))
    if not 0 < args.minutes <= MAX_MINUTES:
        print(f"token-budget: --minutes must be in (0, {MAX_MINUTES}]", file=sys.stderr)
        return 2
    return sample(token, args.minutes, args.out)


if __name__ == "__main__":
    raise SystemExit(main())
