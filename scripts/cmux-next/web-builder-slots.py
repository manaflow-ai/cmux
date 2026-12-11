#!/usr/bin/env python3
"""How many web bundle builders build-web-bundles.sh may run at once: the job's free memory over one builder's need.

    web-builder-slots.py BUILDERS

Prints a number from 1 to BUILDERS. The limit is the tightest cgroup memory limit on the path from this process's
cgroup up to the root (a CI runner's unit, its slice, a container): cgroup v2 `memory.max`, or on a cgroup v1 host the
memory controller's `memory.limit_in_bytes`. What that cgroup already uses (`memory.current`, v1
`memory.usage_in_bytes`: the runner, its shell, the dependency install before the builders) is taken off first. With
no limit set (or no cgroup, as on macOS) every builder runs at once. Each builder is counted at CMUX_WEB_BUILDER_GIB GiB
(default 3: the largest builder, a bun bundle with esbuild, peaked at 2.6 GiB resident when it was killed; values
below 0.25 count as 0.25). CMUX_WEB_BUILDERS_MAX, a positive integer, caps the count; any other value is ignored with
a warning on stderr.

Why: the five builders all started at once. A CI runner whose memory limit was 4 GiB ran them together, and the
kernel killed the bundle build with exit 137 after 232 s (the cgroup's memory.max reached, 33.9 million times), so
the job failed although every builder fits the limit on its own.
"""
from __future__ import annotations

import math
import os
import sys
from pathlib import Path

GIB = 1 << 30
DEFAULT_BUILDER_GIB = 3.0
MIN_BUILDER_GIB = 0.25
# cgroup v1 writes "no limit" as a page-rounded 2^63 - 1; anything this large is no limit.
V1_UNLIMITED = 1 << 60


def cgroup_path(proc_cgroup: str) -> str | None:
    """The cgroup v2 path in /proc/self/cgroup's text (its `0::/path` line), or None."""
    for line in proc_cgroup.splitlines():
        if line.startswith("0::"):
            return line[3:].strip() or "/"
    return None


def v1_memory_path(proc_cgroup: str) -> str | None:
    """The cgroup v1 memory controller's path in /proc/self/cgroup's text (its `N:memory:/path` line), or None."""
    for line in proc_cgroup.splitlines():
        parts = line.split(":", 2)
        if len(parts) == 3 and "memory" in parts[1].split(","):
            return parts[2].strip() or "/"
    return None


def _read_int(f: Path) -> int | None:
    try:
        text = f.read_text().strip()
    except OSError:
        return None
    return int(text) if text.isdigit() else None


def _tightest(root: Path, path: str | None, limit_file: str, usage_file: str) -> tuple[int, int] | None:
    """(limit, usage) of the cgroup on the path from `path` up to `root` whose limit leaves the least room."""
    if path is None:
        return None
    best = None
    parts = [p for p in path.split("/") if p]
    for depth in range(len(parts), -1, -1):
        d = root.joinpath(*parts[:depth])
        limit = _read_int(d / limit_file)
        if limit is None or limit >= V1_UNLIMITED:
            continue
        usage = _read_int(d / usage_file) or 0
        if best is None or limit - usage < best[0] - best[1]:
            best = (limit, usage)
    return best


def memory_limit(root: Path, path: str | None) -> int | None:
    """The smallest memory.max in bytes from `path` up to the cgroup root under `root`, None when none is set."""
    found = _tightest(root, path, "memory.max", "memory.current")
    return found[0] if found else None


def free_memory(root: Path, proc_cgroup: str) -> int | None:
    """Bytes the job may still use under its tightest cgroup limit (limit minus what that cgroup uses), None with no
    limit. cgroup v2 first; a v1 host's memory controller (ROOT/memory/PATH) otherwise."""
    found = _tightest(root, cgroup_path(proc_cgroup), "memory.max", "memory.current")
    if found is None:
        found = _tightest(root / "memory", v1_memory_path(proc_cgroup), "memory.limit_in_bytes", "memory.usage_in_bytes")
    if found is None:
        return None
    return max(0, found[0] - found[1])


def slots(builders: int, limit: int | None, builder_gib: float, cap: int | None) -> int:
    """(pure) Builders to run at once: all of them with no limit, else as many as the limit holds, at least one."""
    if not math.isfinite(builder_gib) or builder_gib < MIN_BUILDER_GIB:
        builder_gib = MIN_BUILDER_GIB if builder_gib < MIN_BUILDER_GIB else DEFAULT_BUILDER_GIB
    n = builders if limit is None else max(1, min(builders, int(limit // int(builder_gib * GIB))))
    if cap is not None and cap > 0:
        n = min(n, cap)
    return max(1, n)


def _env_float(name: str, default: float) -> float:
    try:
        value = float(os.environ.get(name, ""))
        return value if value > 0 and math.isfinite(value) else default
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
    free = free_memory(Path(os.environ.get("CMUX_CGROUP_ROOT", "/sys/fs/cgroup")), proc)
    cap_text = os.environ.get("CMUX_WEB_BUILDERS_MAX", "").strip()
    cap = None
    if cap_text:
        if cap_text.isdigit() and int(cap_text) > 0:
            cap = int(cap_text)
        else:
            print(f"warning: CMUX_WEB_BUILDERS_MAX={cap_text!r} is not a positive integer; ignored", file=sys.stderr)
    print(slots(int(argv[1]), free, _env_float("CMUX_WEB_BUILDER_GIB", DEFAULT_BUILDER_GIB), cap))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
