#!/usr/bin/env python3
"""This host's headline resources for a CI step: CPU % idle, RAM GB unused, swap GB used, disk GB free.

Leo, 2026-12-16: ""load " is meaningless we cant keep doing load". A step that decides whether its host is too busy reads CPU idle here, and a
receipt states these four figures, never a load average. cmux-infra tools/host_resources.py is the fleet's reader;
this is its standalone copy for scripts/ci, which runs from a cmux checkout with no tools/.
"""

from __future__ import annotations

import os
import re
import shutil
import subprocess
import sys
import time

GIB = 1024 ** 3


def _run(argv: list[str], timeout: float = 10.0) -> str:
    try:
        return subprocess.run(argv, capture_output=True, text=True, timeout=timeout, check=False,
                              stdin=subprocess.DEVNULL).stdout or ""
    except (OSError, subprocess.SubprocessError):
        return ""


def _linux_ticks(stat: str = "/proc/stat") -> tuple[float, float] | None:
    """(all ticks, idle + iowait ticks) from the aggregate cpu line."""
    try:
        with open(stat, encoding="utf-8") as handle:
            fields = [float(x) for x in handle.readline().split()[1:9]]
    except (OSError, ValueError):
        return None
    return (sum(fields), fields[3] + fields[4]) if len(fields) >= 5 else None


def cpu_idle_pct(window: float = 0.5, sleep=time.sleep, run=_run, ticks=_linux_ticks) -> float | None:
    """CPU % idle over WINDOW seconds (I/O wait counts as idle: no core was busy). macOS: top's second sample."""
    if sys.platform == "darwin":
        rows = [line for line in run(["top", "-l", "2", "-n", "0", "-s", "1"]).splitlines()
                if line.startswith("CPU usage")]
        found = re.search(r"([0-9.]+)% idle", rows[-1]) if rows else None
        return round(float(found.group(1)), 1) if found else None
    a = ticks()
    sleep(window)
    b = ticks()
    if not a or not b or b[0] <= a[0]:
        return None
    return round(100.0 * (b[1] - a[1]) / (b[0] - a[0]), 1)


def ram_swap_gb(run=_run, meminfo: str = "/proc/meminfo") -> tuple[float | None, float | None]:
    """(RAM GB unused, swap GB used). macOS: vm_stat's free, inactive, speculative and purgeable pages; sysctl
    vm.swapusage. Linux: MemAvailable; SwapTotal less SwapFree."""
    try:
        if sys.platform == "darwin":
            text = run(["vm_stat"])
            size = re.search(r"page size of ([0-9]+) bytes", text)
            pages = sum(int(v) for _, v in re.findall(r"Pages (free|inactive|speculative|purgeable):[ ]+([0-9]+)", text))
            ram = round(pages * int(size.group(1)) / GIB, 1) if size and pages else None
            used = re.search(r"used = ([0-9.]+)([KMG])", run(["sysctl", "-n", "vm.swapusage"]))
            swap = round(float(used.group(1)) / {"K": 1048576, "M": 1024, "G": 1}[used.group(2)], 1) if used else None
            return ram, swap
        info = {}
        with open(meminfo, encoding="utf-8") as handle:
            for line in handle:
                key, _, rest = line.partition(":")
                if rest.split():
                    info[key] = float(rest.split()[0])
        return round(info["MemAvailable"] / 1048576, 1), round((info["SwapTotal"] - info["SwapFree"]) / 1048576, 1)
    except (OSError, ValueError, KeyError):
        return None, None


def disk_free_gb(path: str = "/") -> float | None:
    try:
        return round(shutil.disk_usage(path).free / GIB, 1)
    except OSError:
        return None


def read(window: float = 0.5) -> dict:
    """{cpu_idle_pct, ram_unused_gb, swap_used_gb, disk_free_gb, cpus}; a figure not read is None. Never raises."""
    ram, swap = ram_swap_gb()
    return {"cpu_idle_pct": cpu_idle_pct(window), "ram_unused_gb": ram, "swap_used_gb": swap,
            "disk_free_gb": disk_free_gb(), "cpus": os.cpu_count()}


def text(r: dict) -> str:
    """CPU 66% idle, RAM 12.3 GB unused, swap 2.1 GB used, disk 412 GB free ("?" for a figure not read)."""
    def figure(key, unit):
        value = r.get(key)
        return "?" if value is None else f"{value:g}{unit}"
    return (f"CPU {figure('cpu_idle_pct', '%')} idle, RAM {figure('ram_unused_gb', ' GB')} unused, "
            f"swap {figure('swap_used_gb', ' GB')} used, disk {figure('disk_free_gb', ' GB')} free")


def fields(r: dict) -> str:
    """The same figures as key=value for a receipt line ("unknown" for one not read)."""
    return " ".join(f"{key}={'unknown' if r.get(key) is None else r[key]}"
                    for key in ("cpu_idle_pct", "ram_unused_gb", "swap_used_gb", "disk_free_gb"))


if __name__ == "__main__":
    print(text(read()))
