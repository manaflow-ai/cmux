#!/usr/bin/env python3
"""Produce a compact, non-authoritative receipt from Xcode build logs."""

from __future__ import annotations

import argparse
from collections import Counter, defaultdict
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import platform
import re
import subprocess
from typing import Iterable


TARGET_RE = re.compile(r"\(in target '([^']+)' from project '[^']+'\)")
SWIFT_COMPILE_RE = re.compile(r"^SwiftCompile\s+.*\bCompiling(?:\\ |\s)")
SWIFT_EMIT_RE = re.compile(r"^(?:SwiftEmitModule|SwiftDriverJobDiscovery\s+.*\bEmitting module)")
CACHE_SUMMARY_RE = re.compile(
    r"(?:note:\s*)?(\d+)\s*(?:hits?\s*)?/\s*(\d+)\s+cacheable tasks?",
    re.IGNORECASE,
)
CACHE_REMARK_HIT_RE = re.compile(
    r"^note:\s*(?:cache key query hit|cache hit|local cache found for key|replayed? cache hit)\b",
    re.IGNORECASE,
)
CACHE_REMARK_MISS_RE = re.compile(
    r"^note:.*(?:\bcache\b.*\bmiss(?:ed|es)?\b|\bmiss(?:ed|es)?\b.*\bcache\b)",
    re.IGNORECASE,
)
TIMING_RE = re.compile(
    r"^\s*(.+?)(?:\s+\(\d+\s+tasks?\)\s+\|)?\s+"
    r"([0-9]+(?:\.[0-9]+)?) seconds\s*$"
)
CACHE_PLUGIN_SETTING_RE = re.compile(
    r"\bCOMPILATION_CACHE_ENABLE_PLUGIN\s*=\s*YES\b",
    re.IGNORECASE,
)
CACHE_REMOTE_SETTING_RE = re.compile(
    r"\bCOMPILATION_CACHE_REMOTE_SERVICE_PATH\s*=\s*\S+",
    re.IGNORECASE,
)
CACHE_VALUES = {"Cache hit": "hit", "Cache miss": "miss"}


def command_output(*argv: str) -> str | None:
    try:
        return subprocess.check_output(argv, text=True, stderr=subprocess.DEVNULL).strip()
    except (OSError, subprocess.SubprocessError):
        return None


def nearest_target(lines: list[str], index: int, radius: int = 4) -> str | None:
    # Cache remarks may appear immediately before or after the Xcode action line.
    # Choose the nearest action; when both sides are equally close, prefer the
    # preceding action. This avoids attaching a leading cache remark to an older
    # target when the action it describes follows on the next line.
    for distance in range(1, radius + 1):
        for direction in (-1, 1):
            candidate = index + direction * distance
            if candidate < 0 or candidate >= len(lines):
                continue
            line = lines[candidate].strip()
            if not line:
                continue
            match = TARGET_RE.search(line)
            if match:
                return match.group(1)
    return None


def timing_summary(lines: Iterable[str]) -> dict[str, float]:
    in_summary = False
    values: dict[str, float] = {}
    for raw in lines:
        line = raw.rstrip()
        if line.strip() == "Build Timing Summary":
            in_summary = True
            continue
        if not in_summary:
            continue
        if line.startswith("** ") or line.startswith("Build settings from"):
            in_summary = False
            continue
        match = TIMING_RE.match(line)
        if match:
            values[match.group(1).strip()] = float(match.group(2))
    return values


def parse_log(path: Path) -> dict[str, object]:
    raw_text = path.read_text(encoding="utf-8", errors="replace")
    lines = raw_text.splitlines()
    cache = Counter()
    cache_by_target: dict[str, Counter[str]] = defaultdict(Counter)
    swift_compile_by_target = Counter()
    swift_emit_by_target = Counter()
    summary_hits = 0
    summary_tasks = 0

    for index, raw in enumerate(lines):
        line = raw.strip()
        if not line:
            continue
        if "cacheable" in line or "Cacheable" in line or "CACHEABLE" in line:
            summary = CACHE_SUMMARY_RE.search(line)
            if summary:
                summary_hits += int(summary.group(1))
                summary_tasks += int(summary.group(2))
        outcome = CACHE_VALUES.get(line)
        if outcome is None and (line.startswith(("note:", "Note:", "NOTE:"))):
            outcome = "hit" if CACHE_REMARK_HIT_RE.match(line) else "miss" if CACHE_REMARK_MISS_RE.match(line) else None
        if outcome:
            cache[outcome] += 1
            target = nearest_target(lines, index)
            cache_by_target[target or "<unattributed>"][outcome] += 1

        if line.startswith("Swift") and "(in target '" in line:
            target_match = TARGET_RE.search(line)
            if target_match:
                target = target_match.group(1)
                if SWIFT_COMPILE_RE.match(line):
                    swift_compile_by_target[target] += 1
                if SWIFT_EMIT_RE.match(line):
                    swift_emit_by_target[target] += 1

    targets: dict[str, object] = {}
    names = set(cache_by_target) | set(swift_compile_by_target) | set(swift_emit_by_target)
    for target in sorted(names):
        targets[target] = {
            "cache_hits": cache_by_target[target]["hit"],
            "cache_misses": cache_by_target[target]["miss"],
            "swift_compile_events": swift_compile_by_target[target],
            "swift_emit_module_events": swift_emit_by_target[target],
        }

    # Xcode 26.6 emits one authoritative "hits / cacheable tasks" line per
    # scheme. Older logs only have standalone Cache hit/miss remarks.
    if summary_tasks:
        cache["hit"] = summary_hits
        cache["miss"] = max(0, summary_tasks - summary_hits)
    has_fleet = (
        bool(CACHE_PLUGIN_SETTING_RE.search(raw_text))
        and bool(CACHE_REMOTE_SETTING_RE.search(raw_text))
    )
    return {
        "path": path.name,
        "bytes": path.stat().st_size,
        "cache_hits": cache["hit"],
        "cache_misses": cache["miss"],
        "swift_compile_events": sum(swift_compile_by_target.values()),
        "swift_emit_module_events": sum(swift_emit_by_target.values()),
        "cacheable_tasks": cache["hit"] + cache["miss"],
        # The command's build-settings echo is the only portable evidence of
        # whether Xcode was given the fleet plugin/socket. Keep the value
        # categorical; never copy the socket path into telemetry.
        "cache_backend": "fleet" if has_fleet else "local",
        "timing_summary_seconds": timing_summary(lines),
        "targets": targets,
    }


def aggregate(schemes: list[dict[str, object]]) -> dict[str, object]:
    totals = Counter()
    targets: dict[str, Counter[str]] = defaultdict(Counter)
    timing = Counter()

    for scheme in schemes:
        for key in ("cache_hits", "cache_misses", "swift_compile_events", "swift_emit_module_events"):
            totals[key] += int(scheme[key])
        totals["cacheable_tasks"] += int(scheme.get("cacheable_tasks", int(scheme["cache_hits"]) + int(scheme["cache_misses"])))
        for name, seconds in dict(scheme["timing_summary_seconds"]).items():
            timing[name] += float(seconds)
        for target, values in dict(scheme["targets"]).items():
            for key, value in dict(values).items():
                targets[target][key] += int(value)

    return {
        **dict(totals),
        "cache_backend": "fleet" if any(scheme.get("cache_backend") == "fleet" for scheme in schemes) else "local",
        "timing_summary_seconds": dict(sorted(timing.items())),
        "targets": {
            target: dict(values)
            for target, values in sorted(
                targets.items(),
                key=lambda item: (
                    -item[1]["swift_compile_events"],
                    -item[1]["cache_misses"],
                    item[0],
                ),
            )
        },
    }


def phase_seconds(timing: dict[str, float], pattern: str) -> float:
    matcher = re.compile(pattern, re.IGNORECASE)
    return round(sum(value for name, value in timing.items() if matcher.search(name)), 3)


def discover_activity_logs(derived_data: Path) -> list[dict[str, object]]:
    root = derived_data / "Logs" / "Build"
    if not root.is_dir():
        return []
    result = []
    for path in sorted(root.glob("*.xcactivitylog")):
        try:
            size = path.stat().st_size
        except OSError:
            continue
        result.append({"name": path.name, "bytes": size})
    return result


def git_output(*args: str) -> str | None:
    return command_output("git", *args)


def build_receipt(
    derived_data: Path,
    compile_seconds: float | None,
    compile_outcome: str | None = None,
    seed_distance: int | None = None,
    fetch_seconds: float | None = None,
    build_log: Path | None = None,
) -> dict[str, object]:
    scheme_logs = [build_log] if build_log is not None else sorted(derived_data.glob("*-build.log"))
    env_sha = os.environ.get("GITHUB_SHA")
    workers = min(8, 5 + len(scheme_logs))
    with ThreadPoolExecutor(max_workers=workers) as pool:
        f_xcode = pool.submit(command_output, "xcodebuild", "-version")
        f_sdk_ver = pool.submit(command_output, "xcrun", "--sdk", "macosx", "--show-sdk-version")
        f_sdk_build = pool.submit(command_output, "xcrun", "--sdk", "macosx", "--show-sdk-build-version")
        f_rev = None if env_sha else pool.submit(git_output, "rev-parse", "HEAD")
        f_tree = pool.submit(git_output, "rev-parse", "HEAD^{tree}")
        f_activity = pool.submit(discover_activity_logs, derived_data)
        f_schemes = [pool.submit(parse_log, path) for path in scheme_logs]
        schemes = [f.result() for f in f_schemes]
        xcode = f_xcode.result()
        sdk_version = f_sdk_ver.result()
        sdk_build = f_sdk_build.result()
        revision = env_sha or f_rev.result()
        tree_sha = f_tree.result()
        activity_logs = f_activity.result()

    aggregate_values = aggregate(schemes)
    timing = dict(aggregate_values["timing_summary_seconds"])
    cacheable = int(aggregate_values.get("cacheable_tasks", 0))
    hits = int(aggregate_values.get("cache_hits", 0))
    # `-showBuildTimingSummary` uses the action name (`CompileSwiftSources`)
    # while ordinary build logs use `SwiftCompile`/`SwiftDriver`; account for
    # both spellings so host telemetry does not silently report zero compile
    # time for a successful admission.
    compile_phase = phase_seconds(
        timing, r"CompileSwift|SwiftCompile|SwiftDriver|SwiftEmitModule|CompileC"
    )
    link_phase = phase_seconds(timing, r"(?:^|\s)Ld(?:$|\s)|Link")
    compiler_cache = {
        "cacheable_tasks": cacheable,
        "hits": hits,
        "misses": max(0, cacheable - hits),
        "hit_rate": round(hits / cacheable, 6) if cacheable else None,
        "seed_distance": seed_distance,
        "compile_seconds": compile_phase,
        "compile_wall_seconds": compile_seconds,
        "fetch_seconds": fetch_seconds,
        "link_seconds": link_phase,
        "cache_backend": aggregate_values.get("cache_backend", "local"),
    }
    return {
        "schema_version": 1,
        "source": {
            "revision": revision,
            "tree": tree_sha,
        },
        "toolchain": {
            "xcode": xcode,
            "macos_sdk_version": sdk_version,
            "macos_sdk_build": sdk_build,
        },
        "runner": {
            "name": os.environ.get("RUNNER_NAME"),
            "os": os.environ.get("RUNNER_OS") or platform.system(),
            "arch": os.environ.get("RUNNER_ARCH") or platform.machine(),
        },
        "compile_wall_seconds": compile_seconds,
        "seed_distance": seed_distance,
        "fetch_seconds": fetch_seconds,
        "compile_outcome": compile_outcome,
        "derived_data_log_count": len(schemes),
        "activity_logs": activity_logs,
        "schemes": schemes,
        "aggregate": aggregate_values,
        "compiler_cache": compiler_cache,
    }


def write_summary(receipt: dict[str, object], stream) -> None:
    aggregate_values = dict(receipt["aggregate"])
    print("### Xcode build metrics", file=stream)
    print(file=stream)
    print(f"- compile wall seconds: `{receipt.get('compile_wall_seconds')}`", file=stream)
    print(f"- cache hits: `{aggregate_values.get('cache_hits', 0)}`", file=stream)
    print(f"- cache misses: `{aggregate_values.get('cache_misses', 0)}`", file=stream)
    print(f"- cacheable tasks: `{aggregate_values.get('cacheable_tasks', 0)}`", file=stream)
    print(f"- SwiftCompile events: `{aggregate_values.get('swift_compile_events', 0)}`", file=stream)
    print(f"- Swift emit-module events: `{aggregate_values.get('swift_emit_module_events', 0)}`", file=stream)
    targets = dict(aggregate_values.get("targets", {}))
    if targets:
        print("- top targets by SwiftCompile events:", file=stream)
        for target, values in list(targets.items())[:8]:
            data = dict(values)
            print(
                f"  - `{target}`: compile={data.get('swift_compile_events', 0)}, "
                f"cache hit={data.get('cache_hits', 0)}, miss={data.get('cache_misses', 0)}",
                file=stream,
            )


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("derived_data", type=Path)
    parser.add_argument("--build-log", type=Path, help="Read this build attempt instead of discovering scheme logs")
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--compile-seconds", type=float)
    parser.add_argument("--compile-outcome")
    parser.add_argument("--seed-distance", type=int)
    parser.add_argument("--fetch-seconds", type=float)
    parser.add_argument("--host-telemetry", type=Path)
    parser.add_argument("--summary", type=Path)
    args = parser.parse_args()

    receipt = build_receipt(
        args.derived_data,
        args.compile_seconds,
        compile_outcome=args.compile_outcome,
        seed_distance=args.seed_distance,
        fetch_seconds=args.fetch_seconds,
        build_log=args.build_log,
    )
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(receipt, indent=2, sort_keys=True) + "\n", encoding="utf-8")

    if args.summary:
        args.summary.parent.mkdir(parents=True, exist_ok=True)
        with args.summary.open("a", encoding="utf-8") as stream:
            write_summary(receipt, stream)
    if args.host_telemetry:
        # The glaeda hook consumes this bounded, non-sensitive subset and
        # embeds it in the completed host job record.
        args.host_telemetry.write_text(
            json.dumps({
                "schema": "cmux-compile-telemetry/v1",
                "run_id": os.environ.get("GITHUB_RUN_ID"),
                "run_attempt": os.environ.get("GITHUB_RUN_ATTEMPT"),
                **dict(receipt["compiler_cache"]),
            },
                       separators=(",", ":")) + "\n",
            encoding="utf-8",
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
