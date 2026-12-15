# SPDX-License-Identifier: MIT
"""Compare resource costs from matched owned-window benchmark receipts offline."""
from __future__ import annotations

import argparse
import json
import math
from pathlib import Path

from .concurrency_compare import COUNTS, matrix, read_rows, require


def nonnegative(value):
    return type(value) in (int, float) and math.isfinite(value) and value >= 0


def resource_index(rows, revision):
    cells = {}
    for row in rows:
        require(isinstance(row, dict), "expected a resource entry")
        count = row.get("sessions")
        require(type(count) is int and count in COUNTS and count not in cells,
                "unexpected or repeated resource cell")
        require(row.get("revision") == revision, "resource revision mismatch")
        roles = row.get("roles")
        require(isinstance(roles, list) and bool(roles)
                and all(isinstance(role, str) and role.strip() for role in roles)
                and len(set(roles)) == len(roles), "expected distinct process roles")
        receipt = row.get("receipt")
        require(isinstance(receipt, dict) and type(receipt.get("accounting_valid")) is bool,
                "invalid resource receipt")
        interval = receipt.get("sampling_interval_seconds")
        if receipt["accounting_valid"]:
            require(nonnegative(interval) and interval > 0, "invalid sampling interval")
        cells[count] = (sorted(roles), interval, receipt)
    require(set(cells) == set(COUNTS), "incomplete resource matrix")
    return cells


def cell_cost(bench, resource, observation_seconds):
    roles, interval, receipt = resource
    if (bench.get("setup_failed") or bench.get("cleanup_failed")
            or any(bench[phase]["failed"] for phase in ("first", "steady"))):
        return {"valid": False, "reason": "benchmark failed"}
    if (not receipt["accounting_valid"] or receipt.get("timed_out") is not False
            or type(receipt.get("benchmark_exit_code")) is not int
            or receipt["benchmark_exit_code"] != 0 or receipt.get("sample_errors") != []):
        return {"valid": False, "reason": "resource measurement failed"}
    metrics = receipt.get("metrics")
    require(isinstance(metrics, dict), "missing resource metrics")
    cpu, rss, elapsed = (metrics.get(key) for key in (
        "cpu_seconds", "peak_sampled_sum_rss_bytes", "elapsed_seconds"))
    require(all(nonnegative(v) for v in (cpu, rss, elapsed)) and elapsed > 0,
            "invalid resource counters")
    require(elapsed + 1e-9 >= observation_seconds, "resource interval shorter than observations")
    processes = metrics.get("processes")
    require(isinstance(processes, list) and len(processes) == len(roles),
            "resource process count differs from roles")
    require(all(isinstance(p, dict) and type(p.get("pid")) is int and p["pid"] > 0
                and nonnegative(p.get("cpu_seconds"))
                and nonnegative(p.get("peak_sampled_rss_bytes")) for p in processes),
            "invalid process counters")
    require(len({p["pid"] for p in processes}) == len(processes), "repeated worker PID")
    require(math.isclose(sum(p["cpu_seconds"] for p in processes), cpu, rel_tol=1e-9, abs_tol=1e-9),
            "CPU total differs from per-process counters")
    peaks = [p["peak_sampled_rss_bytes"] for p in processes]
    require(max(peaks) <= rss <= sum(peaks), "inconsistent simultaneous RSS peak")
    completed = sum(bench[phase]["completed"] for phase in ("first", "steady"))
    require(completed > 0, "no completed observations")
    return {"valid": True, "completed": completed, "cpu_seconds": cpu,
            "cpu_ms_per_completed_observation": 1000 * cpu / completed,
            "peak_sampled_sum_rss_bytes": rss, "resource_elapsed_seconds": elapsed,
            "sampling_interval_seconds": interval}


def compare_costs(base_rows, candidate_rows, base_resources, candidate_resources):
    base_id, base = matrix(base_rows)
    head_id, head = matrix(candidate_rows)
    require(base_id[1:] == head_id[1:], "incomparable benchmark conditions")
    resources = (resource_index(base_resources, base_id[0]),
                 resource_index(candidate_resources, head_id[0]))
    # The older matrix reader ignores cleanup_error on otherwise successful cells.
    for rows, cells in ((base_rows, base), (candidate_rows, head)):
        for row in rows:
            if "cleanup_error" in row:
                require(isinstance(row["cleanup_error"], str) and bool(row["cleanup_error"]),
                        "invalid cleanup failure")
                cells[row["sessions"]]["cleanup_failed"] = True
    def observed_seconds(rows):
        return {r["sessions"]: sum(o["wall_ms"] for o in r.get("observations", [])) / 1000
                for r in rows}
    wall = (observed_seconds(base_rows), observed_seconds(candidate_rows))
    output = []
    for count in COUNTS:
        left, right = resources[0][count], resources[1][count]
        require(left[0] == right[0], "worker role mismatch")
        before = cell_cost(base[count], left, wall[0][count])
        after = cell_cost(head[count], right, wall[1][count])
        valid = before["valid"] and after["valid"]
        cell = {"sessions": count, "roles": left[0], "base": before, "candidate": after,
                "observations": {"base": base[count], "candidate": head[count]},
                "comparable": valid}
        if valid:
            require(left[1] == right[1], "sampling interval mismatch")
            for metric in ("cpu_ms_per_completed_observation", "peak_sampled_sum_rss_bytes"):
                cell[metric + "_ratio"] = after[metric] / before[metric] if before[metric] else None
        output.append(cell)
    return {"base_revision": base_id[0], "candidate_revision": head_id[0],
            "platform": base_id[1], "workload": base_id[2], "rounds": base_id[3],
            "scope": "whole_cell_including_setup_and_teardown",
            "comparable": all(c["comparable"] for c in output), "cells": output}


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("base", type=Path)
    parser.add_argument("candidate", type=Path)
    parser.add_argument("base_resources", type=Path)
    parser.add_argument("candidate_resources", type=Path)
    parser.add_argument("--same-run-conditions", action="store_true", required=True,
                        help="confirm receipts correspond to the same cells and matched owned runs")
    args = parser.parse_args(argv)
    try:
        report = compare_costs(read_rows(args.base), read_rows(args.candidate),
                               read_rows(args.base_resources), read_rows(args.candidate_resources))
        encoded = json.dumps(report, indent=2, allow_nan=False)
    except (OSError, ValueError, TypeError, OverflowError) as exc:
        parser.exit(2, f"invalid resource comparison: {exc}\n")
    print(encoded)
    return 0 if report["comparable"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
