#!/usr/bin/env python3
"""Decide whether a host is too busy for the launch-time budget probe.

The launch probe measures an app's first frame. A host whose CPU is fully busy
can make that measurement fail before the app is meaningfully exercised. Record
the host's CPU busy share and skip the probe for that run; the compile remains
a required check and the next run gets a fresh measurement.

Measured CPU, never a load average (it counts runnable threads, I/O waits and
VM vCPUs, not CPU in use). Leo, 2026-12-16: "\\"load \\" is meaningless we cant keep doing load".
"""

from __future__ import annotations

import argparse
import os
import subprocess
import time
from pathlib import Path

BUSY_PCT = 95.0  # CPU % busy at or past which the launch probe is skipped


def should_skip(cpu_busy_pct: float | None) -> bool:
    """Skip only when a measured CPU busy share is at BUSY_PCT or past it."""
    return cpu_busy_pct is not None and cpu_busy_pct >= BUSY_PCT


def _linux_busy(stat: Path = Path("/proc/stat"), window: float = 1.0) -> float | None:
    def ticks():
        v = [int(x) for x in stat.read_text(encoding="ascii").split("\n", 1)[0].split()[1:9]]
        return sum(v), v[3] + v[4]  # I/O wait counts idle
    t1, i1 = ticks()
    time.sleep(window)
    t2, i2 = ticks()
    return round(100.0 * (1 - (i2 - i1) / (t2 - t1)), 1) if t2 > t1 else None


def _mac_busy() -> float | None:
    out = subprocess.run(["top", "-l", "2", "-n", "0", "-s", "1"], capture_output=True, text=True, timeout=15).stdout
    lines = [line for line in out.splitlines() if line.startswith("CPU usage:")]
    if not lines:
        return None
    idle = lines[-1].rsplit(",", 1)[-1].strip().split("%", 1)[0]
    return round(100.0 - float(idle), 1)


def read_cpu() -> tuple[float | None, int | None]:
    """(CPU % busy over a second, CPU count); either None when unread."""
    try:
        busy = _linux_busy() if Path("/proc/stat").exists() else _mac_busy()
    except (OSError, ValueError, IndexError, subprocess.SubprocessError):
        busy = None
    try:
        cpu_count = os.cpu_count()
    except (OSError, ValueError):
        cpu_count = None
    return busy, cpu_count


def _fmt(busy: float | None) -> str:
    return "unknown" if busy is None else f"{busy:.1f}"


def write_receipt(path: str, busy: float | None, cpu_count: int | None, skip: bool) -> None:
    if not path:
        return
    cpus = "unknown" if cpu_count is None else str(cpu_count)
    with Path(path).open("a", encoding="utf-8") as output:
        output.write(f"skip={'true' if skip else 'false'}\n")
        output.write(f"cpu_busy_pct={_fmt(busy)}\n")
        output.write(f"cpu_count={cpus}\n")
        output.write(f"threshold_pct={BUSY_PCT:.0f}\n")


def write_summary(path: str, busy: float | None, cpu_count: int | None, skip: bool) -> None:
    if not path:
        return
    cpus = "unknown" if cpu_count is None else str(cpu_count)
    action = "skipped launch-time budget; compile result remains required" if skip else "running launch-time budget"
    with Path(path).open("a", encoding="utf-8") as output:
        output.write("### Launch budget busy-host gate\n\n")
        output.write(f"- CPU busy: `{_fmt(busy)}%`\n- CPUs: `{cpus}`\n- skip at: `{BUSY_PCT:.0f}%`\n- action: {action}\n")


def main(argv: list[str] | None = None, *, environ: dict[str, str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--output", help="GitHub output file (defaults to GITHUB_OUTPUT)")
    parser.add_argument("--summary", help="step summary file (defaults to GITHUB_STEP_SUMMARY)")
    args = parser.parse_args(argv)
    env = os.environ if environ is None else environ
    busy, cpu_count = read_cpu()
    skip = should_skip(busy)
    write_receipt(args.output or env.get("GITHUB_OUTPUT", ""), busy, cpu_count, skip)
    write_summary(args.summary or env.get("GITHUB_STEP_SUMMARY", ""), busy, cpu_count, skip)
    print(f"launch budget: CPU {_fmt(busy)}% busy on {cpu_count if cpu_count is not None else 'unknown'} cores, "
          f"skip at {BUSY_PCT:.0f}%: skip={str(skip).lower()}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
