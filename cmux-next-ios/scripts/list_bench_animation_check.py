#!/usr/bin/env python3
"""Refuse a list bench pair (old vs Metal, one fixture and look) where the lists did not both animate.

    list_bench_animation_check.py OLD.jsonl METAL.jsonl [--low 0.5] [--high 2.0]

Each file is one list-bench-ios.sh run's ListBenchRecord lines. For every animated phase (collapse, pin,
insert-remove, drag) both runs hold, it compares `n.animatingFrames` (display ticks with the list mid-animation,
`ListBenchSurface.benchIsAnimating`): Metal's must lie within LOW..HIGH times old's, and neither may animate while the
other stays still. A slot left with Reduce Motion on had Metal draw one frame an apply (no animation) against old's
animating list, and the bench compared the two as if alike.

Prints one line a phase (`phase old N metal N ratio R ok|REFUSED`) and exits 1 when any phase is refused, 2 when a
phase lacks the counter (a build without it).

The app writes the counter at its first animating tick, so a build that counts leaves it out of a phase that never
animated. Such a build also records `host.reduceMotion` (both came in f612ce69): a record with that and no counter
counted 0 ticks. Read as missing, a Reduce Motion pass where neither list animated (the r9 pass at c761c8b7) gave
exit 2 for every pair.
"""
from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

ANIMATED = ("collapse", "pin", "insert-remove", "drag")
# Fewer animating ticks than this on both lists: nothing to compare (a phase that moved no row).
FLOOR = 4


def animating(path: Path) -> dict[str, float | None]:
    out: dict[str, float | None] = {}
    for line in path.read_text().splitlines():
        try:
            record = json.loads(line)
        except json.JSONDecodeError:
            continue
        phase = record.get("phase")
        if phase in ANIMATED:
            counted = "reduceMotion" in (record.get("host") or {})
            out[phase] = record.get("counters", {}).get("n.animatingFrames", 0 if counted else None)
    return out


def verdict(old: float | None, metal: float | None, low: float, high: float) -> tuple[str, float | None]:
    if old is None or metal is None:
        return "MISSING", None
    old, metal = old or 0.0, metal or 0.0
    if old < FLOOR and metal < FLOOR:
        return "ok", None
    if old < FLOOR or metal < FLOOR:
        return "REFUSED", (metal / old) if old else None
    ratio = metal / old
    return ("ok" if low <= ratio <= high else "REFUSED"), ratio


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("old", type=Path)
    parser.add_argument("metal", type=Path)
    parser.add_argument("--low", type=float, default=0.5)
    parser.add_argument("--high", type=float, default=2.0)
    args = parser.parse_args(argv)
    old, metal = animating(args.old), animating(args.metal)
    status = 0
    for phase in ANIMATED:
        if phase not in old and phase not in metal:
            continue
        word, ratio = verdict(old.get(phase), metal.get(phase), args.low, args.high)
        shown = "-" if ratio is None else f"{ratio:.2f}"
        print(f"{phase} old {old.get(phase)} metal {metal.get(phase)} ratio {shown} {word}")
        if word == "REFUSED":
            status = max(status, 1)
        elif word == "MISSING":
            status = 2 if status == 0 else status
    return status


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
