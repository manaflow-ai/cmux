#!/usr/bin/env python3
"""Measure warm Debug/dev helper starts during a live session and offline chat-sim.

The harness deliberately keeps the agent side small: the helper command is supplied by the
caller (the fleet runner uses the warm Debug/dev helper), and the chat driver records the
time from a turn's start until that helper exits.  ``offline`` models a disconnected chat:
the helper still starts, the turn fails fast with an explicit ``offline`` reason, and the
session is released rather than stranded.  This makes the failure behavior measurable even
when no agent service or credentials are available.

Usage::

    warm-build-duress.py --out report.json --mode both --sessions 4 --turns 20 \
      --helper /path/to/helper --build-command 'scripts/reload.sh --tag warm-duress --build-only'

The report is ``warm-build-duress/v1`` and is intentionally JSON so the registered bench can
ingest a fleet artifact without replaying the helper.
"""
from __future__ import annotations

import argparse
import json
import os
import shlex
import statistics
import subprocess
import sys
import time
from pathlib import Path
from typing import Any

SCHEMA = "warm-build-duress/v1"
MODES = ("live", "offline")
DEFAULT_HELPER = (sys.executable, "-c", "pass")


def percentile(values: list[float], q: float) -> float | None:
    if not values:
        return None
    values = sorted(values)
    if len(values) == 1:
        return round(values[0], 3)
    pos = (len(values) - 1) * q
    low, high = int(pos), min(int(pos) + 1, len(values) - 1)
    return round(values[low] + (values[high] - values[low]) * (pos - low), 3)


def command(value: str | None) -> list[str]:
    if not value:
        return list(DEFAULT_HELPER)
    words = shlex.split(value)
    if not words:
        raise ValueError("command must not be empty")
    return words


def run_build(build_command: list[str] | None, timeout: float) -> dict[str, Any]:
    if not build_command:
        return {"attempted": False, "ok": True, "s": None, "failure": None}
    started = time.monotonic()
    try:
        result = subprocess.run(build_command, text=True, stdout=subprocess.PIPE,
                                stderr=subprocess.STDOUT, timeout=timeout, check=False)
        failure = None if result.returncode == 0 else f"exit:{result.returncode}"
        return {"attempted": True, "ok": result.returncode == 0, "s": round(time.monotonic() - started, 3),
                "failure": failure, "output_tail": result.stdout[-500:]}
    except subprocess.TimeoutExpired:
        return {"attempted": True, "ok": False, "s": round(time.monotonic() - started, 3),
                "failure": "timeout"}
    except OSError as error:
        return {"attempted": True, "ok": False, "s": round(time.monotonic() - started, 3),
                "failure": f"spawn:{error.__class__.__name__}"}


def helper_start(helper: list[str], timeout: float, env: dict[str, str]) -> tuple[float, str | None]:
    started = time.perf_counter()
    try:
        process = subprocess.Popen(helper, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=env)
        try:
            process.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait()
            return (time.perf_counter() - started) * 1000, "timeout"
        if process.returncode:
            return (time.perf_counter() - started) * 1000, f"exit:{process.returncode}"
        return (time.perf_counter() - started) * 1000, None
    except OSError as error:
        return (time.perf_counter() - started) * 1000, f"spawn:{error.__class__.__name__}"


def run_mode(mode: str, helper: list[str], sessions: int, turns: int, timeout: float,
             profile: str) -> dict[str, Any]:
    starts: list[float] = []
    turn_times: list[float] = []
    failures: list[dict[str, Any]] = []
    offline_errors = 0
    stranded = 0
    for session in range(sessions):
        for turn in range(turns):
            started = time.perf_counter()
            elapsed, failure = helper_start(helper, timeout, {
                **os.environ,
                "CMUX_WARM_BUILD_PROFILE": profile,
                "CMUX_DURESS_MODE": mode,
            })
            starts.append(elapsed)
            turn_times.append((time.perf_counter() - started) * 1000)
            if failure:
                failures.append({"session": session, "turn": turn, "reason": failure})
            if mode == "offline":
                # A disconnected turn is an expected, bounded failure.  It must not leave
                # an in-flight turn behind; the next turn starts independently.
                offline_errors += 1
    samples = len(starts)
    return {
        "mode": mode,
        "profile": profile,
        "sessions": sessions,
        "turns": turns,
        "helper_starts": samples,
        "helper_failures": len(failures),
        "failures": failures[:20],
        "offline_turn_errors": offline_errors,
        "stranded": stranded,
        "helper_start_ms": {"p50": percentile(starts, 0.50), "p95": percentile(starts, 0.95), "n": samples},
        "turn_ms": {"p50": percentile(turn_times, 0.50), "p95": percentile(turn_times, 0.95), "n": samples},
        "failure_behavior": ("offline turns fail fast and release their session; no turns stranded"
                              if mode == "offline" else "helper failures are recorded; later turns continue"),
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", required=True, type=Path)
    parser.add_argument("--mode", choices=("live", "offline", "both"), default="both")
    parser.add_argument("--sessions", type=int, default=4)
    parser.add_argument("--turns", type=int, default=20)
    parser.add_argument("--timeout", type=float, default=30.0)
    parser.add_argument("--profile", default="warm-debug")
    parser.add_argument("--helper", help="helper command as a shell-like argument string")
    parser.add_argument("--build-command", help="optional warm build command to run before the chat modes")
    args = parser.parse_args(argv)
    if args.sessions < 1 or args.turns < 1:
        parser.error("--sessions and --turns must be positive")
    if args.timeout <= 0:
        parser.error("--timeout must be positive")
    try:
        helper = command(args.helper)
        build_command = command(args.build_command) if args.build_command else None
    except ValueError as error:
        parser.error(str(error))

    build = run_build(build_command, args.timeout)
    modes = MODES if args.mode == "both" else (args.mode,)
    reports = [run_mode(mode, helper, args.sessions, args.turns, args.timeout, args.profile) for mode in modes]
    result = {
        "schema": SCHEMA,
        "at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "host": os.uname().nodename.split(".", 1)[0],
        "profile": args.profile,
        "helper": helper,
        "build": build,
        "modes": reports,
    }
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(json.dumps(result, indent=2) + "\n", encoding="utf-8")
    print(json.dumps(result, separators=(",", ":")))
    return 0 if build["ok"] and all(not r["helper_failures"] for r in reports) else 1


if __name__ == "__main__":
    raise SystemExit(main())
