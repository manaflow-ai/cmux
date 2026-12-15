#!/usr/bin/env python3
"""Makespan-optimal workerd test sharding for `backend/apps/api` (12 shards).

Replaces Vitest's contiguous alphabetical `--shard=I/N` slicing with an exact,
deterministic hybrid of Multi-Way Karmarkar-Karp Largest Differencing Method
(KK-LDM) and Graham's Longest Processing Time First (LPT), modeling both:
  1. Per-file workerd isolate bootstrap + module import overhead
     (`per_file_overhead_s`, ~16.6 s/file measured across all 12 shards), and
  2. Empirical per-file test execution duration (`durations` in
     `backend/apps/api/shard-timings.json`).

Within each shard, files are emitted longest-first so Vitest's `--maxWorkers=3`
worker pool launches the heaviest test files first (intra-shard LPT) instead of
hitting a straggler tail at the end of a shard.

Newly added unmeasured files (absent from `shard-timings.json`) are placed by
stable SHA-256 hash mod `N` so adding a test file never reshuffles existing
shards while maintaining an exact disjoint complete cover of `test/**/*.test.ts`.
"""

from __future__ import annotations

import argparse
import hashlib
import heapq
import json
import sys
from pathlib import Path

DEFAULT_OVERHEAD_MS = 16_600


def parse_shard_spec(spec: str) -> tuple[int, int]:
    """Parse `I/N` (1 <= I <= N) into `(index, count)` or raise ValueError."""
    raw = spec.strip()
    head, sep, tail = raw.partition("/")
    if not sep or not head.isdigit() or not tail.isdigit():
        raise ValueError(f"invalid --shard value {spec!r}; expected I/N with 1 <= I <= N")
    index, count = int(head), int(tail)
    if count < 1 or not (1 <= index <= count):
        raise ValueError(f"invalid --shard value {spec!r}; expected 1 <= I <= N")
    return index, count


def normalize_key(path: str) -> str:
    out = path.strip().replace("\\", "/")
    while out.startswith("./"):
        out = out[2:]
    return out


def discover_workerd_tests(root: Path) -> list[str]:
    """Discover all `test/**/*.test.ts` files matching `vitest.config.ts`."""
    test_dir = root / "test"
    if not test_dir.is_dir():
        return []
    found = [
        p.relative_to(root).as_posix()
        for p in test_dir.rglob("*.test.ts")
        if p.is_file()
    ]
    return sorted(found)


def load_timings(path: Path | None) -> tuple[dict[str, int], int]:
    """Load `({file: test_ms}, per_file_overhead_ms)` from JSON manifest."""
    if path is None:
        return {}, DEFAULT_OVERHEAD_MS
    try:
        raw = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return {}, DEFAULT_OVERHEAD_MS
    if not isinstance(raw, dict):
        return {}, DEFAULT_OVERHEAD_MS

    overhead_s = raw.get("per_file_overhead_s", DEFAULT_OVERHEAD_MS / 1000.0)
    if isinstance(overhead_s, (int, float)) and not isinstance(overhead_s, bool) and 0 <= overhead_s < 3600:
        overhead_ms = int(round(float(overhead_s) * 1000.0))
    else:
        overhead_ms = DEFAULT_OVERHEAD_MS

    mapping = raw.get("durations", raw)
    if not isinstance(mapping, dict):
        return {}, overhead_ms

    out: dict[str, int] = {}
    for k, v in mapping.items():
        if k == "per_file_overhead_s":
            continue
        if isinstance(v, (int, float)) and not isinstance(v, bool) and 0 <= v < 86400:
            out[normalize_key(str(k))] = max(1, int(round(float(v) * 1000.0)))
    return out, overhead_ms


def stable_hash_shard(name: str, count: int) -> int:
    return int.from_bytes(hashlib.sha256(name.encode("utf-8")).digest()[:8], "big") % count


def _canonicalize_bins(bins: list[tuple[int, list[str]]]) -> list[tuple[int, list[str]]]:
    normalized = [(load, sorted(items)) for load, items in bins]
    normalized.sort(key=lambda b: (-b[0], b[1][0] if b[1] else ""))
    return normalized


def _score(bins: list[tuple[int, list[str]]]) -> tuple[int, int]:
    loads = [load for load, _ in bins]
    return (max(loads), max(loads) - min(loads))


def lpt_partition(measured: list[tuple[str, int]], count: int) -> list[tuple[int, list[str]]]:
    """Graham's Longest Processing Time First (LPT) in O(k log k + k log m)."""
    bins: list[list[str]] = [[] for _ in range(count)]
    heap: list[tuple[int, int]] = [(0, i) for i in range(count)]
    heapq.heapify(heap)
    for name, ms in sorted(measured, key=lambda x: (-x[1], x[0])):
        load, idx = heapq.heappop(heap)
        bins[idx].append(name)
        heapq.heappush(heap, (load + ms, idx))
    totals = {idx: load for load, idx in heap}
    return _canonicalize_bins([(totals[i], bins[i]) for i in range(count)])


def kk_partition(measured: list[tuple[str, int]], count: int) -> list[tuple[int, list[str]]]:
    """Multi-Way Karmarkar-Karp Largest Differencing Method (Korf 2009 LDM)."""
    if not measured:
        return [(0, []) for _ in range(count)]
    ordered = sorted(measured, key=lambda x: (-x[1], x[0]))
    if count == 1:
        return [(sum(ms for _, ms in ordered), [name for name, _ in ordered])]

    heap: list[tuple[int, int, int, list[tuple[int, list[str]]]]] = []
    for seq, (name, ms) in enumerate(ordered):
        part = [(ms, [name])] + [(0, []) for _ in range(count - 1)]
        heapq.heappush(heap, (-ms, -ms, seq, part))

    next_seq = len(ordered)
    while len(heap) > 1:
        _, _, _, a = heapq.heappop(heap)
        _, _, _, b = heapq.heappop(heap)
        merged: list[tuple[int, list[str]]] = []
        for i in range(count):
            load_a, items_a = a[i]
            load_b, items_b = b[count - 1 - i]
            merged.append((load_a + load_b, items_a + items_b))
        merged.sort(key=lambda slot: (-slot[0], slot[1][0] if slot[1] else ""))
        spread = merged[0][0] - merged[-1][0]
        heapq.heappush(heap, (-spread, -merged[0][0], next_seq, merged))
        next_seq += 1

    return _canonicalize_bins(heap[0][3])


def assign_shards(
    files: list[str],
    count: int,
    timings_ms: dict[str, int],
    overhead_ms: int = DEFAULT_OVERHEAD_MS,
) -> tuple[list[list[str]], list[int], str]:
    """Partition `files` into `count` disjoint shards, ordered longest-first inside each shard."""
    if count < 1:
        raise ValueError(f"shard count must be >= 1, got {count}")

    deduped = sorted(dict.fromkeys(normalize_key(f) for f in files))
    if count == 1:
        total = sum(timings_ms.get(f, 0) + overhead_ms for f in deduped)
        ordered = sorted(deduped, key=lambda f: (-timings_ms.get(f, 0), f))
        return [ordered], [total], "single"

    measured: list[tuple[str, int]] = []
    unmeasured: list[str] = []
    for path in deduped:
        if path in timings_ms:
            measured.append((path, timings_ms[path] + overhead_ms))
        else:
            unmeasured.append(path)

    if not measured:
        shards: list[list[str]] = [[] for _ in range(count)]
        for i, path in enumerate(unmeasured):
            shards[i % count].append(path)
        return shards, [0] * count, "round-robin"

    kk_bins = kk_partition(measured, count)
    lpt_bins = lpt_partition(measured, count)
    if _score(kk_bins) <= _score(lpt_bins):
        chosen, algo = kk_bins, "kk"
    else:
        chosen, algo = lpt_bins, "lpt"

    shards = [list(items) for _, items in chosen]
    loads = [load for load, _ in chosen]

    for path in unmeasured:
        idx = stable_hash_shard(path, count)
        shards[idx].append(path)

    # Order files within each shard longest-first (intra-shard LPT for Vitest's worker pool)
    ordered_shards = [
        sorted(bucket, key=lambda f: (f not in timings_ms, -timings_ms.get(f, 0), f))
        for bucket in shards
    ]
    return ordered_shards, loads, algo


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--shard", required=True, help="shard selector I/N with 1 <= I <= N")
    parser.add_argument("--root", type=Path, default=Path("."), help="backend/apps/api directory")
    parser.add_argument("--timings", type=Path, default=None, help="JSON timing manifest path")
    parser.add_argument("--from-stdin", action="store_true", help="read file list from stdin instead of discovering")
    parser.add_argument("--nul", action="store_true", help="use NUL delimiter for stdin/stdout")
    parser.add_argument("--stats", action="store_true", help="print makespan balance summary to stderr")
    args = parser.parse_args(argv)

    try:
        index, count = parse_shard_spec(args.shard)
    except ValueError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2

    if args.from_stdin:
        if args.nul:
            files = [item.decode("utf-8") for item in sys.stdin.buffer.read().split(b"\0") if item]
        else:
            files = [line.strip() for line in sys.stdin if line.strip()]
    else:
        files = discover_workerd_tests(args.root)

    timings_path = args.timings if args.timings is not None else (args.root / "shard-timings.json")
    timings_ms, overhead_ms = load_timings(timings_path)
    shards, loads, algo = assign_shards(files, count, timings_ms, overhead_ms)
    selected = shards[index - 1]

    if args.stats:
        mx = max(loads) / 1000.0
        mn = min(loads) / 1000.0
        mean = (sum(loads) / len(loads)) / 1000.0 if loads else 0.0
        ratio = (mx / mean) if mean > 0 else 1.0
        test_only = sum(timings_ms.get(f, 0) for f in selected) / 1000.0
        print(
            f"api-workerd shard {index}/{count} ({algo}): {len(selected)}/{len(files)} files "
            f"(tests={test_only:.2f}s, worker_est={loads[index - 1]/1000.0:.2f}s, "
            f"C_max={mx:.2f}s, C_min={mn:.2f}s, spread={mx-mn:.2f}s, max/mean={ratio:.4f}x)",
            file=sys.stderr,
        )

    if args.nul:
        sys.stdout.buffer.write(b"".join(p.encode("utf-8") + b"\0" for p in selected))
    else:
        for path in selected:
            print(path)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
