#!/usr/bin/env python3
"""Offline release operation inventory. Review workflow definitions; execute no steps.

A review ledger is a JSON object keyed by the operation keys emitted here. Each
entry supplies fingerprint, classification, and a nonempty reason. Unknown or
changed definitions remain unreviewed. This is advisory, never release proof:
called scripts/actions, live inputs, and matrix instances need separate review.
"""
from __future__ import annotations

import argparse
from collections import Counter
import hashlib
import json
import re
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parents[2]
CLASSES = ("precomputable", "reusable", "simulatable", "irreducible")


def digest(value: object) -> str:
    return hashlib.sha256(json.dumps(value, sort_keys=True, separators=(",", ":")).encode()).hexdigest()


def load_workflow(path: Path) -> dict:
    # BaseLoader preserves GitHub's `on` key and treats YAML scalars as strings.
    # It resolves anchors/aliases without executing workflows or reading secrets.
    sys.path.insert(0, str(ROOT / "scripts/ci/_vendor"))
    import yaml
    return yaml.load(path.read_text(), Loader=yaml.BaseLoader)


def inventory(workflow: str, definition: dict, jobs: set[str] | None = None) -> list[dict]:
    rows = []
    context = {k: v for k, v in definition.items() if k != "jobs"}
    for job_id, job in definition["jobs"].items():
        if jobs and job_id not in jobs:
            continue
        job_context = {k: v for k, v in job.items() if k != "steps"}
        # Job-level reusable workflow calls are explicit opaque operations.
        # Include a job even if it has no declared steps.
        operations = [("step", s) for s in job.get("steps", [])]
        if not operations:
            operations = [("job", job_context)]
        occurrences: Counter = Counter()
        for kind, operation in operations:
            label = operation.get("id") or operation.get("name") or operation.get("uses") or "unnamed"
            occurrences[(kind, label)] += 1
            key = f"{workflow}:{job_id}:{kind}:{label}#{occurrences[(kind, label)]}"
            rows.append({
                "key": key,
                "workflow": workflow,
                "job": job_id,
                "kind": kind,
                "name": operation.get("name", label),
                "fingerprint": digest([context, job_context, operation]),
            })
    return rows


def report(rows: list[dict], reviews: dict) -> dict:
    if not isinstance(reviews, dict):
        raise ValueError("reviews must be an object keyed by operation key")
    for key, review in reviews.items():
        if (not isinstance(review, dict) or review.get("classification") not in CLASSES
                or not isinstance(review.get("fingerprint"), str)
                or not re.fullmatch(r"[0-9a-f]{64}", review["fingerprint"])
                or not isinstance(review.get("reason"), str) or not review["reason"].strip()):
            raise ValueError(f"invalid review: {key}")
    rows = [dict(row) for row in rows]
    keys = set()
    for row in rows:
        key = row["key"]
        if key in keys:
            raise ValueError(f"duplicate operation: {key}")
        keys.add(key)
        review = reviews.get(key)
        row["classification"] = None
        row["status"] = "unreviewed"
        if review:
            if review["fingerprint"] == row["fingerprint"]:
                row.update(classification=review["classification"], reason=review["reason"], status="reviewed")
            else:
                row["status"] = "stale"
    summary = Counter(row["classification"] or row["status"] for row in rows)
    return {"total": len(rows), "summary": dict(sorted(summary.items())),
            "unmatched_reviews": sorted(set(reviews) - keys), "operations": rows}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--workflow", action="append", help="repo-relative workflow path; repeatable")
    parser.add_argument("--job", action="append", help="job ID filter; repeatable")
    parser.add_argument("--reviews", type=Path, help="optional JSON review ledger")
    parser.add_argument("--strict", action="store_true", help="fail on unreviewed/stale operations or unmatched reviews")
    args = parser.parse_args()
    rows = []
    for workflow in args.workflow or [".github/workflows/nightly.yml"]:
        path = (ROOT / workflow).resolve()
        relative = path.relative_to(ROOT).as_posix()
        rows.extend(inventory(relative, load_workflow(path), set(args.job) if args.job else None))
    if not rows:
        parser.error("no operations matched")
    reviews = json.loads(args.reviews.read_text()) if args.reviews else {}
    result = report(rows, reviews)
    print(json.dumps(result, indent=2))
    incomplete = result["unmatched_reviews"] or any(
        row["status"] != "reviewed" for row in result["operations"]
    )
    return int(bool(args.strict and incomplete))


if __name__ == "__main__":
    sys.exit(main())
