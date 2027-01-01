#!/usr/bin/env python3
"""Shadow of a route-built PR job matrix: what each PR head creates today and what it would create.

    pr_context_shadow.py heads --repo OWNER/REPO SHA [SHA...]      # one JSON line per head, then a total
    pr_context_shadow.py prs --repo OWNER/REPO --last 20            # the heads of the last N merged PRs

A PR head carries 200-760 check contexts and about 90% are skipped jobs (2026-11-30). Leo, 2026-11-30: "then
this needs to be faster". Changes nothing: it reads each head's workflow runs (one call) and check runs
(a few pages) and sorts every skipped job into:

  - whole_run_skipped: a workflow run whose every job skipped. A trigger or caller gate drops these to 0 or 1.
  - inner_skipped: a skipped job inside a reusable-workflow call that ran (`caller / job`). A matrix the route
    builds would not create these cells.
  - other_skipped: any other skipped job (a sibling `if:` in a workflow that ran other jobs).

`would_create` is today's count less the first two, plus one per whole-run-skipped workflow run (a caller gate
still shows one skipped context). It only ever drops contexts of jobs that skipped on that head, so it never
counts a job a diff can affect as removable; the route-built matrix it measures must keep that property.
Test: tests/test_ci_pr_context_shadow.py.
"""
from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import subprocess
import sys
from collections import Counter, defaultdict
from typing import Iterable
import os  # noqa: E402
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
from ci_process_tree import run_bounded  # noqa: E402

SKIPPED = "skipped"


def gh_json(args: list[str]) -> object:
    out = run_bounded(["gh", "api", *args], check=True, capture_output=True, text=True, timeout=120).stdout
    return json.loads(out) if out.strip() else None


def classify(runs: list[dict], check_runs: list[dict]) -> dict:
    """runs: {check_suite_id, path}; check_runs: {name, conclusion, check_suite: {id}}. Pure: the test drives it."""
    path_of = {r["check_suite_id"]: r["path"] for r in runs}
    by_suite: dict[object, list[dict]] = defaultdict(list)
    for cr in check_runs:
        by_suite[(cr.get("check_suite") or {}).get("id")].append(cr)
    created = len(check_runs)
    skipped = sum(1 for cr in check_runs if cr.get("conclusion") == SKIPPED)
    whole = inner = other = whole_runs = 0
    callers_ran: dict[object, set[str]] = defaultdict(set)
    for suite, crs in by_suite.items():
        for cr in crs:
            if cr.get("conclusion") != SKIPPED and " / " in cr["name"]:
                callers_ran[suite].add(cr["name"].split(" / ", 1)[0])
    skipped_by_path: Counter = Counter()
    for suite, crs in by_suite.items():
        path = path_of.get(suite, "?")
        n_skip = sum(1 for cr in crs if cr.get("conclusion") == SKIPPED)
        skipped_by_path[path] += n_skip
        if crs and n_skip == len(crs):
            whole += n_skip
            whole_runs += 1
            continue
        for cr in crs:
            if cr.get("conclusion") != SKIPPED:
                continue
            caller = cr["name"].split(" / ", 1)[0] if " / " in cr["name"] else None
            if caller and caller in callers_ran[suite]:
                inner += 1
            else:
                other += 1
    return {
        "created": created,
        "skipped": skipped,
        "ran": created - skipped,
        "whole_run_skipped": whole,
        "whole_runs": whole_runs,
        "inner_skipped": inner,
        "other_skipped": other,
        "would_create": created - whole - inner + whole_runs,
        "skipped_by_workflow": dict(skipped_by_path.most_common()),
    }


def head(repo: str, sha: str) -> dict:
    def _read_runs() -> list[dict]:
        runs: list[dict] = []
        for page in range(1, 4):
            data = gh_json([f"repos/{repo}/actions/runs?head_sha={sha}&per_page=100&page={page}"]) or {}
            batch = data.get("workflow_runs") or []
            runs += [{"check_suite_id": r["check_suite_id"], "path": r["path"]} for r in batch]
            if len(batch) < 100:
                break
        return runs

    def _read_check_runs() -> list[dict]:
        check_runs: list[dict] = []
        for page in range(1, 11):
            data = gh_json([f"repos/{repo}/commits/{sha}/check-runs?per_page=100&filter=latest&page={page}"]) or {}
            batch = data.get("check_runs") or []
            check_runs += [{"name": c["name"], "conclusion": c.get("conclusion"),
                            "check_suite": {"id": (c.get("check_suite") or {}).get("id")}} for c in batch]
            if len(batch) < 100:
                break
        return check_runs

    with ThreadPoolExecutor(max_workers=2) as pool:
        runs_fut = pool.submit(_read_runs)
        checks_fut = pool.submit(_read_check_runs)
        runs = runs_fut.result()
        check_runs = checks_fut.result()
    return {"sha": sha, **classify(runs, check_runs)}


def total(rows: Iterable[dict]) -> dict:
    keys = ("created", "skipped", "ran", "whole_run_skipped", "inner_skipped", "other_skipped", "would_create")
    out = {k: 0 for k in keys}
    n = 0
    for row in rows:
        n += 1
        for k in keys:
            out[k] += row[k]
    return {"heads": n, **out}


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    h = sub.add_parser("heads")
    h.add_argument("--repo", required=True)
    h.add_argument("shas", nargs="+")
    p = sub.add_parser("prs")
    p.add_argument("--repo", required=True)
    p.add_argument("--last", type=int, default=20)
    p.add_argument("--base", default="feat-cmux-next")
    args = ap.parse_args(argv)
    if args.cmd == "heads":
        shas = args.shas
    else:
        out = run_bounded(["gh", "pr", "list", "-R", args.repo, "--state", "merged", "--base", args.base,
                              "--limit", str(args.last), "--json", "headRefOid", "--jq", ".[].headRefOid"],
                             check=True, capture_output=True, text=True, timeout=120).stdout
        shas = out.split()
    if len(shas) <= 1:
        rows = [head(args.repo, sha) for sha in shas]
    else:
        with ThreadPoolExecutor(max_workers=min(4, len(shas))) as pool:
            rows = list(pool.map(lambda sha: head(args.repo, sha), shas))
    for row in rows:
        print(json.dumps(row), flush=True)
    print(json.dumps({"total": total(rows)}))
    return 0


if __name__ == "__main__":
    sys.exit(main())
