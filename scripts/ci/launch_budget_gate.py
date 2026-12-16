#!/usr/bin/env python3
"""Decide whether a host is too busy for the launch-time budget probe.

The launch probe measures an app's first frame. A host whose CPU has no idle time can make that measurement fail
before the app is meaningfully exercised. Record the host's CPU idle %, RAM unused, swap used and disk free, and skip
the probe for that run when CPU idle is at or under IDLE_MIN_PCT; the compile remains a required check and the next
run gets a fresh measurement.

Leo, 2026-12-16: ""load " is meaningless we cant keep doing load" (host_headline.py: no load average decides this).
"""

from __future__ import annotations

import argparse
import os
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import host_headline  # noqa: E402  (same scripts/ci directory)

IDLE_MIN_PCT = 5.0  # a host with this much CPU idle or less has no core free for the probe


def should_skip(cpu_idle_pct: float | None) -> bool:
    """Skip only when a known CPU idle is at or under IDLE_MIN_PCT."""
    return cpu_idle_pct is not None and cpu_idle_pct <= IDLE_MIN_PCT


def write_receipt(path: str, r: dict, skip: bool) -> None:
    if not path:
        return
    with Path(path).open("a", encoding="utf-8") as output:
        output.write(f"skip={'true' if skip else 'false'}\n")
        for key in ("cpu_idle_pct", "ram_unused_gb", "swap_used_gb", "disk_free_gb"):
            output.write(f"{key}={'unknown' if r.get(key) is None else r[key]}\n")
        output.write(f"idle_min_pct={IDLE_MIN_PCT:g}\n")


def write_summary(path: str, r: dict, skip: bool) -> None:
    if not path:
        return
    action = "skipped launch-time budget; compile result remains required" if skip else "running launch-time budget"
    with Path(path).open("a", encoding="utf-8") as output:
        output.write("### Launch budget host gate\n\n")
        output.write(f"- host: {host_headline.text(r)}\n- skip at: CPU {IDLE_MIN_PCT:g}% idle or less\n"
                     f"- action: {action}\n")


def main(argv: list[str] | None = None, *, environ: dict[str, str] | None = None, read=host_headline.read) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--output", help="GitHub output file (defaults to GITHUB_OUTPUT)")
    parser.add_argument("--summary", help="step summary file (defaults to GITHUB_STEP_SUMMARY)")
    args = parser.parse_args(argv)
    env = os.environ if environ is None else environ
    r = read()
    skip = should_skip(r.get("cpu_idle_pct"))
    write_receipt(args.output or env.get("GITHUB_OUTPUT", ""), r, skip)
    write_summary(args.summary or env.get("GITHUB_STEP_SUMMARY", ""), r, skip)
    print(f"launch budget: {host_headline.text(r)}; skip={str(skip).lower()} (at CPU {IDLE_MIN_PCT:g}% idle or less)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
