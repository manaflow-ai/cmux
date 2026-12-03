#!/usr/bin/env python3
"""Time the fast gate's base export, merge guards, and speculative base guards on pinned trees.

Run on a full checkout with the base and its parent:
    python3 scripts/measure/fast_gate_static_seconds.py --changed Packages/macOS/CmuxNext/Package.swift
    cmux-ci run --os linux --class exclusive --measurement --label measure --ref SHA \
        --script scripts/measure/fast_gate_static_seconds.py \
        --arg=--changed --arg=Packages/macOS/CmuxNext/Package.swift

Without --changed, the benchmark selects guards from the diff against --base. The JSON marks
which base verdicts the gate read. Timings of overlapping guards are elapsed seconds.
"""
from __future__ import annotations

import argparse
import contextlib
import importlib.util
import io
import json
from pathlib import Path
import subprocess
import tempfile
import time


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--repo", type=Path, default=Path.cwd())
    parser.add_argument("--base", default="HEAD^1")
    parser.add_argument("--changed", action="append")
    parser.add_argument("--implementation", type=Path, help="alternate runner script to compare on the same trees")
    args = parser.parse_args()
    repo = args.repo.resolve()
    path = args.implementation or repo / "scripts/ci/fast_gate_static_checks.py"
    spec = importlib.util.spec_from_file_location("fast_gate_static_checks", path)
    static = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(static)
    head = static.git(repo, "rev-parse", "HEAD").strip()
    base = static.git(repo, "rev-parse", args.base).strip()
    changed = args.changed or static.changed_files(repo, base, head)
    guard_names = {tuple(command): name for name, command, _ in static.selected(changed)}
    implementation = static.git(repo, "hash-object", str(path.resolve())).strip()
    events = []
    used_base = set()
    new_failures = []
    export_base, run_guard, judge = static.export, static.run, static.judge

    def elapsed() -> float:
        return round(time.monotonic() - start, 3)

    def timed_export(*parameters):
        started = elapsed()
        try:
            return export_base(*parameters)
        finally:
            events.append({"name": "export", "start": started, "end": elapsed()})

    def timed_guard(command, root, **kwargs):
        started = elapsed()
        result = run_guard(command, root, **kwargs)
        events.append({"name": guard_names[tuple(command)], "tree": "merge" if root == repo else "base",
                       "start": started, "end": elapsed(), "exit": result[0]})
        return result

    def timed_judge(merge_results, base_results, roots):
        used_base.update(base_results)
        findings = judge(merge_results, base_results, roots)
        new_failures.extend(findings)
        return findings

    static.export = timed_export
    static.run = timed_guard
    static.judge = timed_judge
    with tempfile.TemporaryDirectory(prefix="static-seconds-") as temp, contextlib.redirect_stdout(io.StringIO()):
        changed_file = Path(temp) / "changed.txt"
        changed_file.write_text("\n".join(changed) + "\n")
        start = time.monotonic()
        exit_code = static.main(["--repo", str(repo), "--head", head, "--base", base, "--changed", str(changed_file)])
        wall_seconds = elapsed()
    for event in events:
        if event.get("tree") == "base":
            event["used"] = event["name"] in used_base
    print(json.dumps({"head": head, "base": base, "implementation_blob": implementation,
                      "changed": changed, "exit": exit_code, "wall_seconds": wall_seconds,
                      "new_failures": new_failures,
                      "events": sorted(events, key=lambda event: event["start"])}, indent=2))


if __name__ == "__main__":
    main()
