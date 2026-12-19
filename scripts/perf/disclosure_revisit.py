#!/usr/bin/env python3
"""Check transcript disclosure timing samples for a performance revisit.

The browser harness can write a JSON array (or ``{"samples": [...]}``) with
one row per split, diff, tool output, or activity toggle::

    [{"surface": "tool-output", "first_content_ms": 8,
      "settle_ms": 86, "blank_frames": 0, "frame_count": 6}]

This deliberately checks observable behavior rather than implementation
details. Keep the file as a small, reusable gate for local recordings and
duress runs; a non-zero exit means the animation needs another performance
pass.
"""

from __future__ import annotations

import argparse
import json
import pathlib
import sys
from typing import Any

DEFAULTS = {
    "first_content_ms": 50.0,
    "settle_ms": 120.0,
    "blank_frames": 0,
    "max_dropped_frame_ratio": 0.10,
}


def load_samples(path: pathlib.Path) -> list[dict[str, Any]]:
    value = json.loads(path.read_text())
    rows = value.get("samples") if isinstance(value, dict) else value
    if not isinstance(rows, list) or not rows:
        raise ValueError("input must contain a non-empty samples array")
    if not all(isinstance(row, dict) for row in rows):
        raise ValueError("each sample must be an object")
    return rows


def check(samples: list[dict[str, Any]], *, duress: bool = False) -> dict[str, Any]:
    failures: list[dict[str, Any]] = []
    for index, sample in enumerate(samples):
        label = str(sample.get("surface", f"sample-{index + 1}"))
        first = float(sample.get("first_content_ms", float("inf")))
        settle = float(sample.get("settle_ms", float("inf")))
        blank = int(sample.get("blank_frames", 0))
        frames = max(1, int(sample.get("frame_count", 1)))
        dropped = float(sample.get("dropped_frames", 0)) / frames
        if first > DEFAULTS["first_content_ms"]:
            failures.append({"surface": label, "metric": "first_content_ms", "value": first, "limit": DEFAULTS["first_content_ms"]})
        if settle > DEFAULTS["settle_ms"]:
            failures.append({"surface": label, "metric": "settle_ms", "value": settle, "limit": DEFAULTS["settle_ms"]})
        if blank > DEFAULTS["blank_frames"]:
            failures.append({"surface": label, "metric": "blank_frames", "value": blank, "limit": DEFAULTS["blank_frames"]})
        if dropped > DEFAULTS["max_dropped_frame_ratio"]:
            failures.append({"surface": label, "metric": "dropped_frame_ratio", "value": round(dropped, 4), "limit": DEFAULTS["max_dropped_frame_ratio"]})
    return {"schema": "disclosure-revisit/v1", "duress": duress, "samples": len(samples), "failures": failures, "ok": not failures}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("input", type=pathlib.Path, help="JSON samples from a disclosure recording")
    parser.add_argument("--duress", action="store_true", help="label this run as a long-session/load run")
    args = parser.parse_args()
    try:
        result = check(load_samples(args.input), duress=args.duress)
    except (OSError, ValueError, json.JSONDecodeError) as error:
        parser.error(str(error))
    print(json.dumps(result, indent=2, sort_keys=True))
    return 0 if result["ok"] else 1


if __name__ == "__main__":
    sys.exit(main())
