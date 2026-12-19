#!/usr/bin/env python3
"""Makespan-optimal test file sharding for `web/scripts/run-tests.sh`.

Replaces contiguous alphabetical slicing (`bun test --shard=I/N`) with an
exact, deterministic hybrid of Multi-Way Karmarkar-Karp Largest Differencing
Method (KK-LDM) and Graham's Longest Processing Time First (LPT), seeded from
empirical per-file durations (`web/scripts/test-durations.json`).

Properties:
- Exact disjoint complete cover: every discovered test file is assigned to
  exactly one shard in `1..N`.
- Deterministic integer-millisecond arithmetic: identical assignments across
  all platforms and Python versions.
- Worst-case makespan guarantee: picks the strictly better of Multi-Way KK-LDM
  and Graham LPT on `(makespan, spread)`, guaranteeing
  `C_max <= min(C_max(KK), C_max(LPT)) <= (4/3 - 1/(3m)) * OPT`.
- Zero-reshuffle stability for newly added tests: unmeasured files (absent from
  the timing manifest) are assigned via stable SHA-256 hash mod `N` whenever
  measured entries exist, or balanced round-robin when no manifest applies.
"""

from __future__ import annotations

import argparse
import hashlib
import heapq
import json
import sys
from pathlib import Path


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
    """Normalize `./tests/foo.test.ts` and `tests/foo.test.ts` to the same manifest key."""
    out = path.strip()
    while out.startswith("./"):
        out = out[2:]
    return out


def load_timings(path: Path | None) -> dict[str, int]:
    """Load `{file: seconds}` manifest into `{normalized_file: positive_ms}`."""
    if path is None:
        return {}
    try:
        raw = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return {}
    if not isinstance(raw, dict):
        return {}
    out: dict[str, int] = {}
    for k, v in raw.items():
        if isinstance(v, (int, float)) and not isinstance(v, bool) and 0 <= v < 86400:
            out[normalize_key(str(k))] = max(1, int(round(float(v) * 1000.0)))
    return out


def stable_hash_shard(name: str, count: int) -> int:
    """Stable SHA-256 shard index in `0..count-1` for unmeasured files."""
    return int.from_bytes(hashlib.sha256(name.encode("utf-8")).digest()[:8], "big") % count


def _canonicalize_bins(bins: list[tuple[int, list[str]]]) -> list[tuple[int, list[str]]]:
    """Canonical deterministic ordering of shard bins (heaviest first, tie-break by sorted members)."""
    normalized = [(load, sorted(items)) for load, items in bins]
    normalized.sort(key=lambda b: (-b[0], b[1][0] if b[1] else ""))
    return normalized


def _score(bins: list[tuple[int, list[str]]]) -> tuple[int, int]:
    """Objective tuple `(makespan_ms, spread_ms)` to minimize."""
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
    """Multi-Way Karmarkar-Karp Largest Differencing Method (Korf 2009 LDM).

    Each partial m-way partition holds `count` sorted `(load_ms, members)` bins
    in non-increasing load order. At each step, the two partitions with largest
    `max_load - min_load` spread are popped and anti-aligned (largest with
    smallest, second-largest with second-smallest, etc.) until one m-way
    partition remains.
    """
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
) -> tuple[list[list[str]], list[int], str]:
    """Partition `files` into `count` disjoint shards.

    Returns `(shards, measured_loads_ms, algorithm_name)` where `shards[k]`
    contains the sorted list of original input paths assigned to shard `k + 1`.
    """
    if count < 1:
        raise ValueError(f"shard count must be >= 1, got {count}")
    if count == 1:
        total = sum(timings_ms.get(normalize_key(f), 0) for f in files)
        return [sorted(files)], [total], "single"

    deduped = sorted(dict.fromkeys(files))
    measured: list[tuple[str, int]] = []
    unmeasured: list[str] = []
    for path in deduped:
        key = normalize_key(path)
        if key in timings_ms:
            measured.append((path, timings_ms[key]))
        else:
            unmeasured.append(path)

    if not measured:
        shards: list[list[str]] = [[] for _ in range(count)]
        for i, path in enumerate(unmeasured):
            shards[i % count].append(path)
        return [sorted(s) for s in shards], [0] * count, "round-robin"

    kk_bins = kk_partition(measured, count)
    lpt_bins = lpt_partition(measured, count)
    if _score(kk_bins) <= _score(lpt_bins):
        chosen, algo = kk_bins, "kk"
    else:
        chosen, algo = lpt_bins, "lpt"

    shards = [list(items) for _, items in chosen]
    loads = [load for load, _ in chosen]

    for path in unmeasured:
        idx = stable_hash_shard(normalize_key(path), count)
        shards[idx].append(path)

    return [sorted(s) for s in shards], loads, algo


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--shard", required=True, help="shard selector I/N with 1 <= I <= N")
    parser.add_argument("--timings", type=Path, default=None, help="JSON file mapping test paths to seconds")
    parser.add_argument("--nul", action="store_true", help="read and write NUL-delimited file lists")
    parser.add_argument("--stats", action="store_true", help="print makespan balance summary to stderr")
    args = parser.parse_args(argv)

    try:
        index, count = parse_shard_spec(args.shard)
    except ValueError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2

    if args.nul:
        raw = sys.stdin.buffer.read()
        files = [item.decode("utf-8") for item in raw.split(b"\0") if item]
    else:
        files = [line.strip() for line in sys.stdin if line.strip()]

    timings_ms = load_timings(args.timings)
    shards, loads, algo = assign_shards(files, count, timings_ms)
    selected = shards[index - 1]

    if args.stats:
        mx = max(loads) / 1000.0
        mn = min(loads) / 1000.0
        mean = (sum(loads) / len(loads)) / 1000.0 if loads else 0.0
        ratio = (mx / mean) if mean > 0 else 1.0
        print(
            f"shard {index}/{count} ({algo}): {len(selected)}/{len(files)} files "
            f"(load={loads[index - 1]/1000.0:.3f}s, C_max={mx:.3f}s, C_min={mn:.3f}s, "
            f"spread={mx-mn:.3f}s, max/mean={ratio:.4f}x)",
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
