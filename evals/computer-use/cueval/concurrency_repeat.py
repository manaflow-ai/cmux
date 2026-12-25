# SPDX-License-Identifier: MIT
"""Summarize repeated, matched owned-window benchmark comparisons offline."""
from __future__ import annotations

import argparse
import json
import math
import statistics
from pathlib import Path

from .concurrency_compare import COUNTS, compare, read_rows, require


def ratio_summary(values, *, higher_is_better):
    if any(value is None for value in values):
        return None
    require(all(math.isfinite(value) and value >= 0 for value in values), "invalid ratio")
    improves = sum(value > 1 if higher_is_better else value < 1 for value in values)
    ties = values.count(1)
    return {"median": statistics.median(values), "min": min(values), "max": max(values),
            "improved_pairs": improves, "tied_pairs": ties,
            "regressed_pairs": len(values) - improves - ties}


def compare_pair(before, after):
    report = compare(before, after)
    # Also recognize cleanup receipts from the runner when an older single-pair
    # comparator is installed. Keep measured counts, but invalidate its ratios.
    cells = {cell["sessions"]: cell for cell in report["cells"]}
    for side, rows in (("base", before), ("candidate", after)):
        for row in rows:
            if "cleanup_error" not in row:
                continue
            error = row["cleanup_error"]
            require(isinstance(error, str) and bool(error), "invalid cleanup failure")
            cell = cells[row["sessions"]]
            cell[side].update(cleanup_failed=True, cleanup_error=error)
            cell["comparable"] = False
            cell.pop("steady_throughput_ratio", None)
            cell.pop("steady_p95_ratio", None)
            report["comparable"] = False
    return report


def summarize_pairs(pairs):
    require(len(pairs) >= 3, "provide at least three matched pairs")
    identity = None
    reports = []
    identity_fields = ("base_revision", "candidate_revision", "platform", "workload", "rounds")
    for before, after in pairs:
        report = compare_pair(before, after)
        current = {field: report[field] for field in identity_fields}
        if identity is None:
            identity = current
        require(current == identity, "inconsistent revision or workload between pairs")
        reports.append(report)
    cells = []
    for count in COUNTS:
        observations = [next(cell for cell in report["cells"] if cell["sessions"] == count)
                        for report in reports]
        failed = [i + 1 for i, cell in enumerate(observations) if not cell["comparable"]]
        cell = {"sessions": count, "pairs": len(observations), "failed_pairs": failed,
                "comparable": not failed}
        # Report each paired ratio; never pool latency samples across trials.
        # Any failed trial suppresses the aggregate for that concurrency level.
        if not failed:
            cell["steady_throughput_ratio"] = ratio_summary(
                [c["steady_throughput_ratio"] for c in observations], higher_is_better=True)
            cell["steady_p95_ratio"] = ratio_summary(
                [c["steady_p95_ratio"] for c in observations], higher_is_better=False)
        cells.append(cell)
    return {**identity, "pair_count": len(reports), "comparable": all(c["comparable"] for c in cells),
            "cells": cells, "pairs": reports}


def load_pairs(paths):
    seen = set()
    files = set()
    pairs = []
    for left, right in paths:
        resolved = (left.resolve(), right.resolve())
        require(resolved[0] != resolved[1] and not any(path in seen for path in resolved),
                "receipt path reused across pairs")
        for path in resolved:
            info = path.stat()
            identity = (info.st_dev, info.st_ino)
            require(identity not in files, "receipt file reused across pairs")
            files.add(identity)
        seen.update(resolved)
        pairs.append((read_rows(resolved[0]), read_rows(resolved[1])))
    return pairs


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pair", type=Path, nargs=2, action="append", required=True,
                        metavar=("BASE", "CANDIDATE"))
    parser.add_argument("--same-run-conditions", action="store_true", required=True,
                        help="confirm matched machine, fixtures, helper configuration and run conditions")
    args = parser.parse_args(argv)
    try:
        report = summarize_pairs(load_pairs(args.pair))
    except (OSError, ValueError, TypeError, OverflowError) as exc:
        parser.exit(2, f"invalid repeated comparison: {exc}\n")
    print(json.dumps(report, indent=2, allow_nan=False))
    return 0 if report["comparable"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
