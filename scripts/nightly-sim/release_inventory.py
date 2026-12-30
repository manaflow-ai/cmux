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
import math
import re
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts/ci"))
import gh_expressions  # noqa: E402  (finds each ${{ }}: a regex cuts at a }} in a string)
CLASSES = ("precomputable", "reusable", "simulatable", "irreducible")
NIGHTLY = ".github/workflows/nightly.yml"


def digest(value: object) -> str:
    return hashlib.sha256(json.dumps(value, sort_keys=True, separators=(",", ":")).encode()).hexdigest()


_YAML_MOD = None
_YAML_BASE_LOADER = None
_PAREN_SUFFIX_RE = re.compile(r"\s*\(.*\)$")
_SHA256_HEX_RE = re.compile(r"[0-9a-f]{64}")


def load_workflow(path: Path) -> dict:
    # BaseLoader preserves GitHub's `on` key and treats YAML scalars as strings.
    # It resolves anchors/aliases without executing workflows or reading secrets.
    global _YAML_MOD, _YAML_BASE_LOADER
    if _YAML_MOD is None:
        vendor = str(ROOT / "scripts/ci/_vendor")
        if vendor not in sys.path:
            sys.path.insert(0, vendor)
        import yaml  # noqa: PLC0415
        _YAML_MOD = yaml
        _YAML_BASE_LOADER = getattr(yaml, "CBaseLoader", yaml.BaseLoader)
    return _YAML_MOD.load(path.read_text(), Loader=_YAML_BASE_LOADER)


def inventory(workflow: str, definition: dict, jobs: set[str] | None = None) -> list[dict]:
    rows = []
    context = {k: v for k, v in definition.items() if k != "jobs"}
    # Pre-serialize workflow context once; per-job sha256 state is cloned for each operation so we never
    # re-serialize context or job_context O(steps) times.
    context_prefix = "[" + json.dumps(context, sort_keys=True, separators=(",", ":")) + ","
    # Mirror nightly_timing.py's historical job-name normalization for collision detection.
    def historical_name(name: str) -> str:
        cleaned = gh_expressions.EXPRESSION.sub("", name) if "${{" in name else name
        return _PAREN_SUFFIX_RE.sub("", cleaned).strip()

    job_names = Counter(historical_name(j.get("name") or k) for k, j in definition["jobs"].items())
    for job_id, job in definition["jobs"].items():
        if jobs and job_id not in jobs:
            continue
        job_context = {k: v for k, v in job.items() if k != "steps"}
        base_hash = hashlib.sha256(
            (context_prefix + json.dumps(job_context, sort_keys=True, separators=(",", ":")) + ",").encode()
        )
        # Job-level reusable workflow calls are explicit opaque operations.
        # Include a job even if it has no declared steps.
        operations = [("step", s) for s in job.get("steps", [])]
        if not operations:
            operations = [("job", job_context)]
        display_job = job.get("name") or job_id
        job_timing_ok = (
            historical_name(display_job) == display_job
            and job_names[display_job] == 1
            and "${{" not in display_job
            and "matrix" not in (job.get("strategy") or {})
        )
        step_names = Counter(s.get("name") for kind, s in operations if kind == "step")
        occurrences: Counter = Counter()
        for kind, operation in operations:
            label = operation.get("id") or operation.get("name") or operation.get("uses") or "unnamed"
            occurrences[(kind, label)] += 1
            key = f"{workflow}:{job_id}:{kind}:{label}#{occurrences[(kind, label)]}"
            step_name = operation.get("name") if kind == "step" else None
            # Historical timing is keyed by display names, not source or matrix identity.
            # A normalized matrix job or duplicate display name can misattribute time.
            timing_eligible = (
                job_timing_ok
                and kind == "step" and bool(step_name) and step_names[step_name] == 1
                and "${{" not in step_name
            )
            op_hash = base_hash.copy()
            op_hash.update(json.dumps(operation, sort_keys=True, separators=(",", ":")).encode())
            op_hash.update(b"]")
            rows.append({
                "key": key,
                "workflow": workflow,
                "job": job_id,
                "kind": kind,
                "name": operation.get("name", label),
                "job_name": display_job,
                "timing_eligible": timing_eligible,
                "fingerprint": op_hash.hexdigest(),
            })
    return rows


def report(rows: list[dict], reviews: dict) -> dict:
    if not isinstance(reviews, dict):
        raise ValueError("reviews must be an object keyed by operation key")
    for key, review in reviews.items():
        if (not isinstance(review, dict) or review.get("classification") not in CLASSES
                or not isinstance(review.get("fingerprint"), str)
                or not _SHA256_HEX_RE.fullmatch(review["fingerprint"])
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


def attach_timing(result: dict, history: dict) -> None:
    """Join nightly_timing.py history as name-only evidence, never as release proof.

    Rank medians for review; they overlap and cannot be summed into wall time.
    Missing/ambiguous names and matrix legs remain visibly unmeasured.
    """
    if not isinstance(history, dict) or not isinstance(history.get("jobs"), dict):
        raise ValueError("timing history must contain a jobs object")
    jobs = history["jobs"]
    measured = []
    coverage: Counter = Counter()
    for row in result["operations"]:
        row["historical_median_seconds"] = None
        if row["workflow"] != NIGHTLY:
            status = "different_workflow"
        elif not row["timing_eligible"]:
            status = "ambiguous_or_opaque"
        else:
            h = jobs.get(row["job_name"], {})
            if not isinstance(h, dict) or not isinstance(h.get("steps", {}), dict):
                raise ValueError(f"invalid timing history for job: {row['job_name']}")
            value = h.get("steps", {}).get(row["name"])
            if value is None:
                status = "missing_history"
            else:
                if type(value) not in (int, float) or not math.isfinite(value) or value < 0:
                    raise ValueError(f"invalid timing duration: {row['key']}")
                status = "historical_name_match"
                row["historical_median_seconds"] = value
                measured.append(row)
        row["timing_status"] = status
        coverage[status] += 1
    ranked = sorted(measured, key=lambda r: (-r["historical_median_seconds"], r["key"]))
    result["timing"] = {
        "source": "nightly_timing.py history (display-name match; no source identity)",
        "coverage": dict(sorted(coverage.items())),
        "review_priority": [r["key"] for r in ranked if r["classification"] != "irreducible"],
        "warning": "Overlapping historical step medians are not critical-path contributions or savings.",
    }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--workflow", action="append", help="repo-relative workflow path; repeatable")
    parser.add_argument("--job", action="append", help="job ID filter; repeatable")
    parser.add_argument("--reviews", type=Path, help="optional JSON review ledger")
    parser.add_argument("--timing-history", type=Path, help="optional nightly_timing.py history JSON")
    parser.add_argument("--strict", action="store_true", help="fail on unreviewed/stale operations or unmatched reviews")
    args = parser.parse_args()
    rows = []
    for workflow in args.workflow or [NIGHTLY]:
        path = (ROOT / workflow).resolve()
        relative = path.relative_to(ROOT).as_posix()
        rows.extend(inventory(relative, load_workflow(path), set(args.job) if args.job else None))
    if not rows:
        parser.error("no operations matched")
    reviews = json.loads(args.reviews.read_text()) if args.reviews else {}
    result = report(rows, reviews)
    if args.timing_history:
        attach_timing(result, json.loads(args.timing_history.read_text()))
    print(json.dumps(result, indent=2))
    incomplete = result["unmatched_reviews"] or any(
        row["status"] != "reviewed" for row in result["operations"]
    )
    return int(bool(args.strict and incomplete))


if __name__ == "__main__":
    sys.exit(main())
