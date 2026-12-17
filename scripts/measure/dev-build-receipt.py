#!/usr/bin/env python3
"""Validate same-harness before/after edit-to-running DEV-build receipts."""

from __future__ import annotations

import argparse
import json
import math
import sys
from pathlib import Path


SCHEMA = "cmux-next.dev-build/v1"
HARNESS = "cmux-next-loop"
OWNER = "Prism"
TARGET_S = 300.0


def read_receipt(path: Path) -> dict:
    try:
        value = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise ValueError(f"cannot read {path}: {exc}") from exc
    if not isinstance(value, dict):
        raise ValueError(f"{path}: receipt must be a JSON object")
    return value


def timing(receipt: dict, label: str) -> float:
    value = receipt.get("edit_to_running_s")
    if isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(value) or value < 0:
        raise ValueError(f"{label}: edit_to_running_s is missing or invalid")
    return float(value)


def validate(before: dict, after: dict) -> dict:
    for label, receipt in (("before", before), ("after", after)):
        if receipt.get("receipt_schema") != SCHEMA:
            raise ValueError(f"{label}: receipt_schema must be {SCHEMA}")
        if receipt.get("harness") != HARNESS:
            raise ValueError(f"{label}: harness must be {HARNESS}")
        if receipt.get("owner") != OWNER:
            raise ValueError(f"{label}: owner must be {OWNER}")
        if receipt.get("edit_to_running_target_s") != TARGET_S:
            raise ValueError(f"{label}: edit_to_running_target_s must be {TARGET_S}")
    if before.get("harness") != after.get("harness") or before.get("receipt_schema") != after.get("receipt_schema"):
        raise ValueError("before and after receipts must use the same harness and schema")
    before_s, after_s = timing(before, "before"), timing(after, "after")
    health = after.get("health")
    if not after.get("ok") or not isinstance(health, dict) or not health.get("ok"):
        raise ValueError("after: receipt does not prove a running healthy build")
    if after_s > TARGET_S:
        raise ValueError(f"after: edit_to_running_s {after_s:.2f} exceeds {TARGET_S:.0f} s target")
    improvement_s = before_s - after_s
    return {
        "receipt_schema": SCHEMA,
        "harness": HARNESS,
        "owner": OWNER,
        "before_s": before_s,
        "after_s": after_s,
        "improvement_s": round(improvement_s, 3),
        "improvement_pct": round((improvement_s / before_s) * 100, 2) if before_s else 0.0,
        "target_s": TARGET_S,
        "target_met": True,
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--before", required=True, type=Path)
    parser.add_argument("--after", required=True, type=Path)
    args = parser.parse_args(argv)
    try:
        result = validate(read_receipt(args.before), read_receipt(args.after))
    except ValueError as exc:
        print(f"dev-build-receipt: {exc}", file=sys.stderr)
        return 1
    print(json.dumps(result, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
