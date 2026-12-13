#!/usr/bin/env python3
"""Run private chat-sim replays and an optional live coordinator load leg.

The offline leg invokes cmux's real ``webviews/scripts/chat-sim.ts`` against the
scrubbed fixtures in this repository. ``--jobs`` starts several replays at once
so the reducer is exercised while the host is busy. The live leg reuses
``scripts/coord_load.py`` and reads the coordinator's measured acpmux history.

Examples::

    python3 tools/chat-sim-fixtures/duress.py \
      --cmux-dir /path/to/cmux --jobs 4 --repeat 2 --long 1000
    python3 tools/chat-sim-fixtures/duress.py \
      --cmux-dir /path/to/cmux --live-hours 0.25 \
      --live-coordinator cosmic-gray/claude-sr2-coord --live-limit 300

The final line is JSON so CI and a report can consume the same measurements.
"""
from __future__ import annotations

import argparse
import concurrent.futures
import json
from pathlib import Path
import re
import statistics
import subprocess
import tempfile
import time
from typing import Any


ROOT = Path(__file__).resolve().parents[2]
SUMMARY = re.compile(
    r": (?P<steps>\d+) steps, (?P<rows>\d+) rows drawn \((?P<folded>\d+) before folding\), "
    r"(?P<simulated>[0-9.]+) s simulated in (?P<sim_ms>\d+) ms; "
    r"violations (?P<violations>.*?);"
)


def percentile(values: list[float], quantile: float) -> float | None:
    if not values:
        return None
    ordered = sorted(values)
    index = (len(ordered) - 1) * quantile
    lower = int(index)
    upper = min(lower + 1, len(ordered) - 1)
    return round(ordered[lower] + (ordered[upper] - ordered[lower]) * (index - lower), 2)


def summary_line(output: str) -> dict[str, Any]:
    for line in output.splitlines():
        match = SUMMARY.search(line)
        if not match:
            continue
        values = match.groupdict()
        violations = values.pop("violations").strip()
        return {
            "steps": int(values["steps"]),
            "rows_drawn": int(values["rows"]),
            "rows_before_folding": int(values["folded"]),
            "simulated_seconds": float(values["simulated"]),
            "simulator_wall_ms": int(values["sim_ms"]),
            "violations": violations,
        }
    return {}


def fixture_name(path: Path) -> str:
    return path.name.removesuffix(".ndjson.zst").removesuffix(".ndjson")


def select_fixtures(directory: Path, requested: list[str]) -> list[Path]:
    available = sorted(directory.glob("*.ndjson")) + sorted(directory.glob("*.ndjson.zst"))
    if not available:
        raise SystemExit(f"duress: no .ndjson or .ndjson.zst fixtures in {directory}")
    if not requested:
        return available
    by_name = {fixture_name(path): path for path in available}
    selected: list[Path] = []
    for name in requested:
        if name.endswith(".ndjson.zst"):
            name = name[: -len(".ndjson.zst")]
        elif name.endswith(".ndjson"):
            name = name[: -len(".ndjson")]
        if name not in by_name:
            raise SystemExit(f"duress: unknown fixture {name!r}; have {', '.join(sorted(by_name))}")
        selected.append(by_name[name])
    return selected


def materialize(path: Path, temporary: Path) -> Path:
    if path.suffix != ".zst":
        return path
    target = temporary / path.name[: -len(".zst")]
    with target.open("wb") as handle:
        subprocess.run(["zstd", "-d", "-q", "-c", str(path)], stdout=handle, check=True, timeout=60)
    return target


def run_replay(
    cmux_dir: Path,
    target: tuple[str, Path | int],
    temporary: Path,
    family: str,
    timeout: float,
) -> dict[str, Any]:
    name, source = target
    if isinstance(source, int):
        args = ["--long", str(source)]
    else:
        args = ["--replay", str(materialize(source, temporary)), "--family", family]
    command = ["bun", "scripts/chat-sim.ts", *args]
    started = time.perf_counter()
    try:
        completed = subprocess.run(
            command,
            cwd=cmux_dir / "webviews",
            capture_output=True,
            text=True,
            timeout=timeout,
            check=False,
        )
        error = None
    except subprocess.TimeoutExpired as exc:
        completed = None
        error = f"timeout after {timeout:g}s"
        stdout = exc.stdout or ""
        stderr = exc.stderr or ""
    else:
        stdout = completed.stdout
        stderr = completed.stderr
    result: dict[str, Any] = {
        "target": name,
        "exit_code": None if completed is None else completed.returncode,
        "wall_ms": round((time.perf_counter() - started) * 1000, 2),
    }
    result.update(summary_line(stdout))
    if error:
        result["error"] = error
    elif completed and completed.returncode != 0:
        result["stderr_tail"] = stderr.strip().splitlines()[-3:]
    return result


def run_live(args: argparse.Namespace, temporary: Path) -> dict[str, Any]:
    output = Path(args.live_out) if args.live_out else temporary / "coord-load"
    command = [
        "python3",
        str(ROOT / "scripts/coord_load.py"),
        "--hours",
        str(args.live_hours),
        "--limit",
        str(args.live_limit),
        "--timeout",
        str(args.live_timeout),
        "--gap",
        "0",
        "--out",
        str(output),
    ]
    if args.live_coordinator:
        command.extend(["--coords", *args.live_coordinator])
    started = time.perf_counter()
    process_timeout = max(60.0, args.live_hours * 3600 + args.live_timeout * 2 + 60)
    try:
        completed = subprocess.run(
            command,
            cwd=ROOT,
            capture_output=True,
            text=True,
            check=False,
            timeout=process_timeout,
        )
        process_error = None
    except subprocess.TimeoutExpired as exc:
        completed = None
        process_error = f"timeout after {process_timeout:g}s"
        stdout = exc.stdout or ""
        stderr = exc.stderr or ""
    else:
        stdout = completed.stdout
        stderr = completed.stderr
    result: dict[str, Any] = {
        "command": command,
        "exit_code": 1 if completed is None else completed.returncode,
        "wall_ms": round((time.perf_counter() - started) * 1000, 2),
        "output": stdout.strip().splitlines()[-3:],
    }
    if process_error:
        result["error"] = process_error
    report = Path(f"{output}.json")
    if report.exists():
        data = json.loads(report.read_text())
        coordinators = []
        for row in data.get("coordinators", []):
            summary = {"coordinator": row.get("coordinator")}
            if row.get("error"):
                summary["error"] = row["error"]
            else:
                summary.update(
                    {
                        "turns": row.get("turns"),
                        "turns_per_hour": row.get("turns_per_hour"),
                        "inbound_agent_turns_per_hour": row.get("inbound_agent_turns_per_hour"),
                    }
                )
            coordinators.append(summary)
        result["coordinators"] = coordinators
    if completed is not None and completed.returncode != 0:
        result["stderr_tail"] = stderr.strip().splitlines()[-3:]
    return result


def offline_report(results: list[dict[str, Any]]) -> dict[str, Any]:
    wall = [float(row["wall_ms"]) for row in results]
    steps = [int(row["steps"]) for row in results if "steps" in row]
    violations = sum(row.get("violations") not in (None, "", "none") for row in results)
    return {
        "runs": len(results),
        "completed": sum(row.get("exit_code") == 0 for row in results),
        "failed": sum(row.get("exit_code") != 0 for row in results),
        "timeouts": sum(bool(row.get("error")) for row in results),
        "violating_runs": violations,
        "steps": sum(steps),
        "wall_ms_p50": percentile(wall, 0.5),
        "wall_ms_p95": percentile(wall, 0.95),
        "steps_per_second": round(sum(steps) / (sum(wall) / 1000), 2) if wall and steps else None,
        "simulator_wall_ms_mean": round(statistics.mean(row["simulator_wall_ms"] for row in results if "simulator_wall_ms" in row), 2)
        if any("simulator_wall_ms" in row for row in results)
        else None,
    }


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cmux-dir", type=Path, required=True, help="fresh cmux checkout containing webviews/scripts/chat-sim.ts")
    parser.add_argument("--fixture-dir", type=Path, default=ROOT / "fixtures/chat-sim")
    parser.add_argument("--fixtures", nargs="*", help="fixture names, default all private fixtures")
    parser.add_argument("--repeat", type=int, default=1)
    parser.add_argument("--jobs", type=int, default=1, help="parallel offline replays")
    parser.add_argument("--family", default="claude")
    parser.add_argument("--long", type=int, help="also run cmux's synthetic long scenario with this many turns")
    parser.add_argument("--timeout", type=float, default=180)
    parser.add_argument("--live-hours", type=float)
    parser.add_argument("--live-coordinator", action="append")
    parser.add_argument("--live-limit", type=int, default=300)
    parser.add_argument("--live-timeout", type=int, default=30)
    parser.add_argument("--live-out", type=Path)
    args = parser.parse_args()
    if args.repeat < 1 or args.jobs < 1 or (args.long is not None and args.long < 1):
        parser.error("--repeat, --jobs and --long must be positive")
    script = args.cmux_dir / "webviews/scripts/chat-sim.ts"
    if not script.is_file():
        parser.error(f"missing simulator at {script}")
    return args


def main() -> int:
    args = parse_args()
    fixtures = select_fixtures(args.fixture_dir, args.fixtures or [])
    targets: list[tuple[str, Path | int]] = [
        (fixture_name(path), path) for path in fixtures for _ in range(args.repeat)
    ]
    if args.long is not None:
        targets.extend((f"long-{args.long}", args.long) for _ in range(args.repeat))
    with tempfile.TemporaryDirectory(prefix="chat-sim-duress-") as directory:
        temporary = Path(directory)
        with concurrent.futures.ThreadPoolExecutor(max_workers=args.jobs) as pool:
            futures = [pool.submit(run_replay, args.cmux_dir, target, temporary, args.family, args.timeout) for target in targets]
            results = [future.result() for future in futures]
        report: dict[str, Any] = {
            "mode": "chat-sim-duress",
            "cmux_dir": str(args.cmux_dir),
            "jobs": args.jobs,
            "repeat": args.repeat,
            "offline": {"results": results, "summary": offline_report(results)},
        }
        if args.live_hours is not None:
            report["live"] = run_live(args, temporary)
    print(json.dumps(report, indent=2, sort_keys=True))
    return 0 if report["offline"]["summary"]["failed"] == 0 and not report.get("live", {}).get("exit_code") else 1


if __name__ == "__main__":
    raise SystemExit(main())
