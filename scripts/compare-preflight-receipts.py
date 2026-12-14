#!/usr/bin/env python3
"""Compare repeated local preflight timings; never a verification or merge gate."""
import argparse
import json
import math
from pathlib import Path
from statistics import median

STAGES = ("source_before", "selection", "preparation", "checks", "source_after", "assessment")
METRICS = ("total_seconds", "first_check_report_seconds", "first_actionable_report_seconds")


def seconds(value):
    if type(value) not in (int, float) or not math.isfinite(value) or value < 0:
        raise ValueError("timings must be finite nonnegative numbers")
    return value


def describe(receipt):
    if receipt["schema_version"] != "cmux-verification/v1" or receipt["recipe"]["id"] != "cmux-fast-static-checks/v1":
        raise ValueError("expected a local preflight receipt")
    evidence = receipt["evidence"]
    if evidence["kind"] != "local_static_preflight" or "timings" not in evidence:
        raise ValueError("receipt lacks local preflight timings")
    before, after = receipt["source"]["before"], receipt["source"]["after"]
    if (not isinstance(before, dict) or before != after or type(before.get("clean")) is not bool
            or not all(before.get(key) for key in ("commit", "tree", "tracked_diff_sha256", "status_sha256"))):
        raise ValueError("source observations are missing or changed during the run")
    if any("drift_observed" in reason for reason in receipt["assessment"]["qualifications"]):
        raise ValueError("source drift makes this timing unsuitable for comparison")
    affected = evidence.get("affected_selection")
    swift = evidence.get("swift_selection")
    swift_inputs = evidence.get("swift_inputs")
    if affected is not None and affected["inputs_before"] != affected["inputs_after"]:
        raise ValueError("affected inputs changed during the run")
    if swift_inputs is not None and swift_inputs["before"] != swift_inputs["after"]:
        raise ValueError("Swift inputs changed during the run")
    executions = evidence["executions"]
    if not executions or len({row["id"] for row in executions}) != len(executions):
        raise ValueError("expected a nonempty, unique check selection")
    scope = {
        "argv": receipt["recipe"]["argv"],
        "environment": receipt["environment"],
        "clean": before["clean"],
        "outcome": receipt["outcome"],
        "affected_paths": None if affected is None else affected["paths"],
        "swift_paths": None if swift is None else swift["paths"],
        "executions": [{key: row.get(key) for key in ("id", "phase", "argv", "status", "executed", "tests", "reason")}
                       for row in executions],
    }
    identity = {
        "source": before,
        "recipe_revision": receipt["recipe"]["revision"],
        "script_hashes": [row.get("script_sha256") for row in executions],
        "affected_inputs": None if affected is None else affected["inputs_before"],
        "swift_inputs": None if swift_inputs is None else swift_inputs["before"],
    }
    if not identity["recipe_revision"]:
        raise ValueError("missing preflight recipe revision")
    timing = evidence["timings"]
    total = seconds(timing["total_seconds"])
    stages = timing["stage_seconds"]
    if set(stages) != set(STAGES):
        raise ValueError("receipt lacks the expected six timing stages")
    values = {f"stage.{key}": seconds(stages[key]) for key in STAGES}
    if not math.isclose(sum(values.values()), total, rel_tol=0, abs_tol=0.000004):
        raise ValueError("stage durations do not partition total wall time")
    for key in METRICS:
        value = timing[key]
        values[key] = None if value is None else seconds(value)
        if values[key] is not None and values[key] > total:
            raise ValueError("report offset exceeds total wall time")
    return scope, identity, values


def cohort(receipts):
    if not receipts:
        raise ValueError("each cohort needs at least one receipt")
    scope, identity, first = describe(receipts[0])
    values = {key: [value] for key, value in first.items()}
    for receipt in receipts[1:]:
        other_scope, other_identity, sample = describe(receipt)
        if scope != other_scope or identity != other_identity:
            raise ValueError("mixed workloads or source revisions within a cohort")
        for key, value in sample.items():
            values[key].append(value)
    return scope, identity, values


def compare(baseline, candidate, across_revisions=False):
    old_scope, old_identity, old = cohort(baseline)
    new_scope, new_identity, new = cohort(candidate)
    if old_scope != new_scope:
        raise ValueError("workload, environment, outcome, or check evidence differs between cohorts")
    changed = old_identity != new_identity
    if changed and not across_revisions:
        raise ValueError("source or recipe differs; use --across-revisions only for a controlled workload")
    metrics = {}
    for key in old:
        a, b = old[key], new[key]
        if any(value is None for value in a + b):
            metrics[key] = None
            continue
        left, right = median(a), median(b)
        metrics[key] = {
            "baseline_median_seconds": left,
            "candidate_median_seconds": right,
            "delta_seconds": right - left,
            "speedup": None if right == 0 else left / right,
            "baseline_range_seconds": [min(a), max(a)],
            "candidate_range_seconds": [min(b), max(b)],
        }
    return {
        "authority": "evidence_only",
        "comparison": "caller_controlled_revision_change" if changed else "matched_observations",
        "baseline_samples": len(baseline),
        "candidate_samples": len(candidate),
        "outcome": old_scope["outcome"]["status"],
        "metrics": metrics,
        "limitations": ["hardware, load and cache state are not established by these receipts",
                        "matching observations do not establish an immutable source snapshot",
                        "medians and ranges are descriptive, not significance or merge decisions"],
    }


def profile_group(samples):
    """Attribute accumulated run wall time; independent runs may overlap."""
    totals = {stage: math.fsum(sample[f"stage.{stage}"] for sample in samples) for stage in STAGES}
    accounted = math.fsum(totals.values())
    ranks = []
    for stage in sorted(STAGES, key=totals.get, reverse=True):
        elapsed = totals[stage]
        ranks.append({
            "stage": stage,
            "accumulated_seconds": elapsed,
            "share_of_accounted_wall_time": elapsed / accounted if accounted else None,
            "median_seconds": median(sample[f"stage.{stage}"] for sample in samples),
            "illustrative_savings_if_halved_seconds": elapsed / 2,
        })
    feedback = {}
    for metric in METRICS[1:]:
        values = [sample[metric] for sample in samples if sample[metric] is not None]
        feedback[metric] = {"observed_samples": len(values),
                            "median_seconds": median(values) if values else None}
    return {
        "samples": len(samples),
        "accumulated_run_seconds": math.fsum(sample["total_seconds"] for sample in samples),
        "accounted_stage_seconds": accounted,
        "stages": ranks,
        "feedback": feedback,
    }


def profile(receipts):
    if not receipts:
        raise ValueError("profile needs at least one receipt")
    all_samples = []
    by_outcome = {}
    for index, receipt in enumerate(receipts, 1):
        try:
            scope, _, values = describe(receipt)
            outcome = scope["outcome"]["status"]
            if outcome not in ("passed", "failed", "skipped", "unsupported", "interrupted"):
                raise ValueError("unknown preflight outcome")
            if values["total_seconds"] is None:
                raise ValueError("missing total wall time")
        except (KeyError, TypeError, ValueError, OverflowError, AttributeError) as error:
            raise ValueError(f"profile receipt {index}: {error}") from error
        all_samples.append(values)
        by_outcome.setdefault(outcome, []).append(values)
    return {
        "authority": "evidence_only",
        "profile": "observed_wall_time_attribution",
        "all": profile_group(all_samples),
        "by_outcome": {status: profile_group(samples) for status, samples in sorted(by_outcome.items())},
        "limitations": ["mixed workloads and machines are allowed; the sample mix determines the ranking",
                        "each supplied receipt represents one observation; do not resubmit the same run",
                        "accumulated run wall time is not calendar time or CPU time",
                        "halving one stage is illustrative, not a predicted speedup"],
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--baseline", type=Path, nargs="+")
    mode.add_argument("--profile", type=Path, nargs="+", help="rank accumulated wall time by stage")
    parser.add_argument("--candidate", type=Path, nargs="+")
    parser.add_argument("--across-revisions", action="store_true",
                        help="allow source/recipe changes for a caller-controlled workload")
    args = parser.parse_args()
    if args.profile is not None and (args.candidate is not None or args.across_revisions):
        parser.error("--profile cannot be combined with --candidate or --across-revisions")
    if args.baseline is not None and args.candidate is None:
        parser.error("--baseline requires --candidate")
    try:
        if args.profile is not None:
            if len({path.resolve() for path in args.profile}) != len(args.profile):
                raise ValueError("duplicate profile receipt path")
            result = profile([json.loads(path.read_text()) for path in args.profile])
        else:
            baseline = [json.loads(path.read_text()) for path in args.baseline]
            candidate = [json.loads(path.read_text()) for path in args.candidate]
            result = compare(baseline, candidate, args.across_revisions)
        output = json.dumps(result, indent=2, sort_keys=True, allow_nan=False)
    except (OSError, KeyError, TypeError, ValueError, OverflowError) as error:
        parser.error(str(error))
    print(output)


if __name__ == "__main__":
    main()
