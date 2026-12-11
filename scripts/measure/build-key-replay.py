#!/usr/bin/env python3
"""Replay a build-key-determinism JSONL trace without running a compiler.

This is an advisory impact estimate, never an artifact admission check. It
assumes the same compiler, settings and captured unit graph. New units, build
script execution, dynamic reads and changed toolchain inputs need real builds.
Pass normalized paths (e.g. $ROOT/cmux-tui/src/main.rs), including deletions.
Only counts and timings are emitted by default; raw trace environment values
are never printed. See --help for explicit uncertainty controls.
"""
from __future__ import annotations

import argparse
from collections import deque
import json
import math
import sys
from pathlib import Path


def replay(records, changes, *, graph_changed=False, toolchain_changed=False):
    units = {}
    producers = {}
    consumers = {}
    for row in records:
        unit = row["unit"]
        if unit in units:
            raise ValueError("duplicate unit identity; capture is ambiguous")
        parts = row["parts"]
        sources, externs = parts["srcs"], parts["externs"]
        if not isinstance(sources, dict) or not isinstance(externs, dict):
            raise ValueError("invalid capture dependencies")
        secs = float(row["secs"])
        if not math.isfinite(secs) or secs < 0:
            raise ValueError("invalid capture duration")
        units[unit] = (sources, externs, secs)
        consumers[unit] = set()
        for path in row["out_paths"]:
            if path in producers and producers[path] != unit:
                raise ValueError("ambiguous output producer")
            producers[path] = unit
    if not units:
        raise ValueError("empty capture")
    paths = set()
    pending = {}
    affected, uncertain = set(), set()
    for unit, (sources, externs, _) in units.items():
        paths.update(sources)
        paths.update(externs)
        parents = set()
        for path in externs:
            if path in producers:
                parents.add(producers[path])
            else:
                uncertain.add(unit)
        for parent in parents:
            consumers[parent].add(unit)
        pending[unit] = len(parents)
        if changes.intersection(sources) or changes.intersection(externs) or toolchain_changed:
            affected.add(unit)
        if not sources or "missing" in sources.values():
            uncertain.add(unit)
        # Generated inputs and build-script executables omit the script's
        # runtime reads from the rustc trace. Do not promise reuse after edits.
        if changes and (any(p.startswith("$TARGET/") for p in sources) or unit.endswith(":build-script")):
            uncertain.add(unit)
    unmapped = changes - paths
    if graph_changed or unmapped:
        uncertain.update(units)
    ready = deque(unit for unit in units if pending[unit] == 0)
    completed = 0
    while ready:
        unit = ready.popleft()
        completed += 1
        for child in consumers[unit]:
            if unit in affected:
                affected.add(child)
            if unit in uncertain:
                uncertain.add(child)
            pending[child] -= 1
            if pending[child] == 0:
                ready.append(child)
    if completed != len(units):
        raise ValueError("cyclic or self-referential capture")
    uncertain -= affected
    candidates = units.keys() - affected - uncertain

    def totals(group):
        return {"units": len(group), "prior_compile_seconds": round(sum(units[u][2] for u in group), 3)}

    return {"advisory_only": True, "captured_units": len(units), "unmapped_changes": len(unmapped),
            "affected": totals(affected), "unproven": totals(uncertain),
            "candidate_reuse": totals(candidates)}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("trace", type=Path, help="prior build-key-determinism JSONL")
    parser.add_argument("--changed", action="append", default=[], help="normalized changed path; repeatable")
    parser.add_argument("--changes-json", type=Path, help="JSON array of normalized changed paths")
    parser.add_argument("--graph-changed", action="store_true", help="manifest, features, or unknown graph changes")
    parser.add_argument("--toolchain-changed", action="store_true", help="invalidate all captured units")
    args = parser.parse_args()
    try:
        changes = set(args.changed)
        if args.changes_json:
            extra = json.loads(args.changes_json.read_text())
            if not isinstance(extra, list) or not all(isinstance(p, str) for p in extra):
                raise ValueError("changes JSON must contain a list of paths")
            changes.update(extra)
        with args.trace.open() as f:
            result = replay((json.loads(line) for line in f if line.strip()), changes,
                            graph_changed=args.graph_changed, toolchain_changed=args.toolchain_changed)
        print(json.dumps(result, indent=2))
    except (OSError, ValueError, KeyError, TypeError):
        # Inputs can contain environment values. Avoid echoing malformed rows.
        print("build-key-replay: incomplete or invalid capture/changes", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
