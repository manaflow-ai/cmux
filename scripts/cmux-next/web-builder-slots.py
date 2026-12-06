#!/usr/bin/env python3
"""How many web bundle builders build-web-bundles.sh may run at once: the job's memory limit over one builder's need.

    web-builder-slots.py BUILDERS

Prints a number from 1 to BUILDERS. The limit is the smallest cgroup v2 `memory.max` on the path from this process's
cgroup up to the root (a CI runner's unit, its slice, a container); with none set (or no cgroup v2, as on macOS) every
builder runs at once. Each builder is counted at CMUX_WEB_BUILDER_GIB GiB (default 3: the largest builder, a bun
bundle with esbuild, peaked at 2.6 GiB resident when it was killed). CMUX_WEB_BUILDERS_MAX, when set, caps the count.

Why: the five builders all started at once. A CI runner whose memory limit was 4 GiB ran them together, and the
kernel killed the bundle build with exit 137 after 232 s (the cgroup's memory.max reached, 33.9 million times), so
the job failed although every builder fits the limit on its own.
"""
from __future__ import annotations

import os
import sys
from pathlib import Path

GIB = 1 << 30
DEFAULT_BUILDER_GIB = 3.0


def cgroup_path(proc_cgroup: str) -> str | None:
    """The cgroup v2 path in /proc/self/cgroup's text (its `0::/path` line), or None."""
    for line in proc_cgroup.splitlines():
        if line.startswith("0::"):
            return line[3:].strip() or "/"
    return None


def memory_limit(root: Path, path: str | None) -> int | None:
    """The smallest memory.max in bytes from `path` up to the cgroup root under `root`, None when none is set."""
    if path is None:
        return None
    limits = []
    parts = [p for p in path.split("/") if p]
    for depth in range(len(parts), -1, -1):
        f = root.joinpath(*parts[:depth], "memory.max")
        try:
            text = f.read_text().strip()
        except OSError:
            continue
        if text.isdigit():
            limits.append(int(text))
    return min(limits) if limits else None


def slots(builders: int, limit: int | None, builder_gib: float, cap: int | None) -> int:
    """(pure) Builders to run at once: all of them with no limit, else as many as the limit holds, at least one."""
    n = builders if limit is None else max(1, min(builders, int(limit // int(builder_gib * GIB))))
    if cap is not None and cap > 0:
        n = min(n, cap)
    return max(1, n)


def _env_float(name: str, default: float) -> float:
    try:
        value = float(os.environ.get(name, ""))
        return value if value > 0 else default
    except ValueError:
        return default


def main(argv: list[str]) -> int:
    if len(argv) != 2 or not argv[1].isdigit() or int(argv[1]) < 1:
        print("usage: web-builder-slots.py BUILDERS", file=sys.stderr)
        return 2
    try:
        proc = Path("/proc/self/cgroup").read_text()
    except OSError:
        proc = ""
    limit = memory_limit(Path(os.environ.get("CMUX_CGROUP_ROOT", "/sys/fs/cgroup")), cgroup_path(proc))
    cap_text = os.environ.get("CMUX_WEB_BUILDERS_MAX", "")
    cap = int(cap_text) if cap_text.isdigit() else None
    print(slots(int(argv[1]), limit, _env_float("CMUX_WEB_BUILDER_GIB", DEFAULT_BUILDER_GIB), cap))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
