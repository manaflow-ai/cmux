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
import hashlib
import json
import math
import sys
from pathlib import Path


def replay(records, changes, *, graph_changed=False, toolchain_changed=False, verdicts=None):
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
    # Historical-duration weighted paths in the captured graph. Treat edges
    # as finish-to-start and reused units as zero cost. Rust pipelining,
    # worker capacity, transfer, linking and uncaptured work are outside this
    # model; these numbers are ranking signals, not wall-clock predictions.
    arrivals = {unit: (0.0, 0.0, 0.0) for unit in units}
    longest = (0.0, 0.0, 0.0)
    while ready:
        unit = ready.popleft()
        completed += 1
        a, b, c = arrivals[unit]
        secs = units[unit][2]
        dirty = unit in affected
        finish = (a + secs, b + (secs if dirty else 0.0),
                  c + (secs if dirty or unit in uncertain else 0.0))
        longest = tuple(max(x, y) for x, y in zip(longest, finish))
        for child in consumers[unit]:
            arrivals[child] = tuple(max(x, y) for x, y in zip(arrivals[child], finish))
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

    result = {"advisory_only": True, "captured_units": len(units), "unmapped_changes": len(unmapped),
              "affected": totals(affected), "unproven": totals(uncertain),
              "candidate_reuse": totals(candidates),
              "dependency_path_seconds": dict(zip(
                  ("all_captured", "affected_only", "affected_or_unproven"),
                  (round(x, 3) for x in longest)))}
    if verdicts is not None:
        if not isinstance(verdicts, dict) or any(v not in ("hit", "miss", "unknown") for v in verdicts.values()):
            raise ValueError("invalid observed cache verdicts")
        known = units.keys() & {u for u, v in verdicts.items() if v != "unknown"}
        hits = {u for u in known if verdicts[u] == "hit"}
        misses = known - hits
        correct = (candidates & hits) | (affected & misses)
        scored = known - uncertain
        # Sum previous compile durations for comparable units. These are work
        # estimates, not wall-clock savings or actual cache retrieval latency.
        result["calibration"] = {
            "observed_captured_units": len(known),
            "unobserved_captured_units": len(units.keys() - known),
            "new_observed_units": len(verdicts.keys() - units.keys()),
            "scored_units": len(scored),
            "agreement_fraction": len(correct) / len(scored) if scored else None,
            "candidate_hit": totals(candidates & hits),
            "candidate_miss": totals(candidates & misses),
            "affected_hit": totals(affected & hits),
            "affected_miss": totals(affected & misses),
            "unproven_hit": totals(uncertain & hits),
            "unproven_miss": totals(uncertain & misses),
        }
    return result


def observed_verdicts(path, changes, graph_changed, toolchain_changed):
    """Accept explicit hit/miss observations for the same replay scenario.

    The collector supplies actual cache outcomes, not a second modeled key.
    Scope checks prevent accidental comparison against a different experiment.
    """
    data = json.loads(path.read_text())
    if (not isinstance(data, dict) or not isinstance(data.get("trace_sha256"), str)
            or data.get("changes") != sorted(changes)
            or data.get("graph_changed") is not graph_changed
            or data.get("toolchain_changed") is not toolchain_changed
            or not isinstance(data.get("verdicts"), dict)):
        raise ValueError("observation scope does not match replay")
    return data["trace_sha256"], data["verdicts"]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("trace", type=Path, help="prior build-key-determinism JSONL")
    parser.add_argument("--changed", action="append", default=[], help="normalized changed path; repeatable")
    parser.add_argument("--changes-json", type=Path, help="JSON array of normalized changed paths")
    parser.add_argument("--graph-changed", action="store_true", help="manifest, features, or unknown graph changes")
    parser.add_argument("--toolchain-changed", action="store_true", help="invalidate all captured units")
    parser.add_argument("--observations", type=Path, help="scope-bound JSON of actual per-unit hit/miss/unknown verdicts")
    args = parser.parse_args()
    try:
        changes = set(args.changed)
        if args.changes_json:
            extra = json.loads(args.changes_json.read_text())
            if not isinstance(extra, list) or not all(isinstance(p, str) for p in extra):
                raise ValueError("changes JSON must contain a list of paths")
            changes.update(extra)
        expected_digest, verdicts = (observed_verdicts(args.observations, changes, args.graph_changed,
                                                        args.toolchain_changed) if args.observations else (None, None))
        digest = hashlib.sha256()
        with args.trace.open("rb") as f:
            def records():
                for line in f:
                    digest.update(line)
                    if line.strip():
                        yield json.loads(line)

            result = replay(records(), changes, graph_changed=args.graph_changed,
                            toolchain_changed=args.toolchain_changed, verdicts=verdicts)
        trace_digest = digest.hexdigest()
        if expected_digest is not None and expected_digest != trace_digest:
            raise ValueError("observation trace digest does not match")
        result["trace_sha256"] = trace_digest
        print(json.dumps(result, indent=2))
    except (OSError, ValueError, KeyError, TypeError):
        # Inputs can contain environment values. Avoid echoing malformed rows.
        print("build-key-replay: incomplete or invalid capture/changes", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
