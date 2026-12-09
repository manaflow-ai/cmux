#!/usr/bin/env python3
"""Report Swift type-check hot spots and reject entries over a time budget."""

from __future__ import annotations

import argparse
import re
import sys
from dataclasses import dataclass
from pathlib import Path


TIMING = re.compile(r"^\s*(?P<ms>\d+(?:\.\d+)?)ms\s+(?P<detail>.+?)\s*$")


@dataclass(frozen=True)
class Timing:
    milliseconds: float
    detail: str


def parse(lines: list[str]) -> list[Timing]:
    timings: list[Timing] = []
    for line in lines:
        match = TIMING.match(line)
        if match:
            timings.append(Timing(float(match.group("ms")), match.group("detail")))
    return sorted(timings, key=lambda timing: timing.milliseconds, reverse=True)


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("log", type=Path, help="xcodebuild combined stdout/stderr")
    parser.add_argument("--threshold-ms", type=float, default=100.0)
    parser.add_argument("--top", type=int, default=30)
    parser.add_argument(
        "--path-prefix",
        help="only include records whose diagnostic text contains this path",
    )
    args = parser.parse_args()

    timings = parse(args.log.read_text(errors="replace").splitlines())
    if args.path_prefix:
        timings = [timing for timing in timings if args.path_prefix in timing.detail]
    if not timings:
        print("error: no Swift type-check timing records found", file=sys.stderr)
        return 2

    print(f"Swift type-check hot spots (top {min(args.top, len(timings))}):")
    for index, timing in enumerate(timings[: args.top], 1):
        print(f"{index:2}. {timing.milliseconds:9.2f} ms  {timing.detail}")

    violations = [timing for timing in timings if timing.milliseconds > args.threshold_ms]
    if violations:
        print(
            f"error: {len(violations)} function/expression timing(s) exceeded "
            f"{args.threshold_ms:g} ms",
            file=sys.stderr,
        )
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
