# SPDX-License-Identifier: MIT
"""Compare complete owned-window concurrency receipts, without native access."""
from __future__ import annotations

import argparse
import json
import math
import statistics
from pathlib import Path

COUNTS = (1, 2, 4, 8, 16, 32)
WORKLOAD = "owned_fixture_full_tree"


def require(condition, message):
    if not condition:
        raise ValueError(message)


def positive_number(value):
    return type(value) in (int, float) and math.isfinite(value) and value > 0


def latency(value):
    return type(value) in (int, float) and math.isfinite(value) and value >= 0


def summarize(rounds):
    samples = [sample for row in rounds for sample in row["samples"]]
    times = sorted(sample["ms"] for sample in samples if sample["ok"])
    seconds = sum(row["wall_ms"] for row in rounds) / 1000
    return {
        "attempted": len(samples),
        "completed": len(times),
        "failed": len(samples) - len(times),
        "operations_per_second": len(times) / seconds,
        "p50_ms": statistics.median(times) if times else None,
        "p95_ms": times[math.ceil(len(times) * 0.95) - 1] if times else None,
        "p99_ms": times[math.ceil(len(times) * 0.99) - 1] if times else None,
    }


def matrix(rows):
    cells = {}
    identity = None
    for row in rows:
        require(isinstance(row, dict), "expected an object per matrix cell")
        count = row.get("sessions")
        rounds = row.get("rounds")
        require(type(count) is int and count in COUNTS, "unexpected session count")
        require(count not in cells, f"duplicate cell: {count}")
        require(type(rounds) is int and rounds >= 2, "invalid round count")
        require(row.get("workload") == WORKLOAD, "unexpected workload")
        require(all(isinstance(row.get(k), str) and row[k].strip()
                    for k in ("revision", "platform")), "missing run identity")
        key = (row["revision"], row["platform"], row["workload"], rounds)
        if identity is None:
            identity = key
        require(key == identity, "mixed run identity or round count")
        cleanup = {}
        if "cleanup_error" in row:
            require(isinstance(row["cleanup_error"], str) and bool(row["cleanup_error"]),
                    "invalid cleanup failure")
            cleanup = {"cleanup_failed": True, "cleanup_error": row["cleanup_error"]}
        if "setup_error" in row:
            require(isinstance(row["setup_error"], str) and bool(row["setup_error"]),
                    "invalid setup failure")
            require("observations" not in row, "setup failure includes observations")
            cells[count] = {"setup_failed": True, **cleanup}
            continue
        observations = row.get("observations")
        require(isinstance(observations, list) and len(observations) == rounds,
                f"incomplete rounds at {count} sessions")
        for i, observation in enumerate(observations):
            require(isinstance(observation, dict), "invalid observation")
            require(type(observation.get("round")) is int and observation["round"] == i,
                    "missing, duplicate or reordered round")
            require(positive_number(observation.get("wall_ms")), "invalid wall time")
            samples = observation.get("samples")
            require(isinstance(samples, list) and len(samples) == count,
                    "incomplete session samples")
            seen = set()
            for sample in samples:
                require(isinstance(sample, dict), "invalid session sample")
                session = sample.get("session")
                require(type(session) is int and 0 <= session < count and session not in seen,
                        "missing or duplicate session sample")
                seen.add(session)
                require(type(sample.get("ok")) is bool, "missing sample outcome")
                if sample["ok"]:
                    require(latency(sample.get("ms")) and sample["ms"] <= observation["wall_ms"],
                            "invalid successful sample latency")
                else:
                    require(isinstance(sample.get("error"), str) and bool(sample["error"]),
                            "missing failure classification")
        cells[count] = {"first": summarize(observations[:1]),
                        "steady": summarize(observations[1:]), **cleanup}
    require(set(cells) == set(COUNTS), "incomplete concurrency matrix")
    return identity, cells


def compare(base_rows, candidate_rows):
    base_identity, base = matrix(base_rows)
    candidate_identity, candidate = matrix(candidate_rows)
    require(base_identity[1:] == candidate_identity[1:], "incomparable platform, workload or rounds")
    output = {"base_revision": base_identity[0], "candidate_revision": candidate_identity[0],
              "platform": base_identity[1], "workload": base_identity[2],
              "rounds": base_identity[3], "comparable": True, "cells": []}
    for count in COUNTS:
        before, after = base[count], candidate[count]
        cell = {"sessions": count, "base": before, "candidate": after}
        clean = all(not side.get("setup_failed") and not side.get("cleanup_failed")
                    and not side["first"]["failed"]
                    and not side["steady"]["failed"] for side in (before, after))
        cell["comparable"] = clean
        output["comparable"] &= clean
        if clean:
            cell["steady_throughput_ratio"] = (after["steady"]["operations_per_second"]
                                               / before["steady"]["operations_per_second"])
            p95 = before["steady"]["p95_ms"]
            cell["steady_p95_ratio"] = after["steady"]["p95_ms"] / p95 if p95 else None
        output["cells"].append(cell)
    return output


def read_rows(path):
    with path.open(encoding="utf-8") as stream:
        return [json.loads(line) for line in stream if line.strip()]


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("base", type=Path)
    parser.add_argument("candidate", type=Path)
    parser.add_argument("--same-run-conditions", action="store_true", required=True,
                        help="confirm same machine, fixtures, helper configuration and timeout")
    args = parser.parse_args(argv)
    try:
        report = compare(read_rows(args.base), read_rows(args.candidate))
    except (OSError, ValueError, TypeError, OverflowError) as exc:
        parser.exit(2, f"invalid comparison: {exc}\n")
    print(json.dumps(report, indent=2, allow_nan=False))
    return 0 if report["comparable"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
