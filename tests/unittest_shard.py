"""`--shard I/N` for a unittest file, so a long file runs as N pool commands instead of one.

A test file whose cases are independent (each in its own temporary directory) ends with

    if __name__ == "__main__":
        unittest_shard.main()

and runs whole as before (`python3 tests/test_x.py`, every unittest.main flag intact), or as one of N
parts (`python3 tests/test_x.py --shard 2/4`).

When empirical per-test durations exist for the file in `tests/unittest-shard-timings.json`, measured
cases are partitioned across the N shards by the strictly better (on makespan, then spread) of:
- Multi-Way Karmarkar-Karp Largest Differencing Method (KK-LDM), and
- Graham's Longest Processing Time First (LPT),
guaranteeing `C_max <= min(C_max(KK), C_max(LPT)) <= (4/3 - 1/(3N)) * OPT` in deterministic
integer-millisecond arithmetic. Newly added unmeasured test cases in a measured file are assigned by
stable SHA-256 hash mod N (zero global reshuffle when adding a test). Files with no recorded timings
fall back to balanced sorted round-robin, preserving exact count balance (`floor(k/N)`..`ceil(k/N)`).
"""
from __future__ import annotations

import hashlib
import heapq
import json
import sys
import unittest
from pathlib import Path

_REPO_ROOT = Path(__file__).resolve().parents[1]
TIMINGS_PATH = Path(__file__).resolve().with_name("unittest-shard-timings.json")


def _flatten(suite):
    for item in suite:
        if isinstance(item, unittest.TestSuite):
            yield from _flatten(item)
        else:
            yield item


def normalize_test_key(test_id: str) -> str:
    """Normalize `__main__.Cls.test_x` and `mod.Cls.test_x` to `Cls.test_x`."""
    parts = test_id.split(".")
    if len(parts) >= 3:
        return ".".join(parts[-2:])
    return test_id


def suite_relpath(module_name: str) -> str | None:
    """Resolve the active test module's repo-relative POSIX path, or None if outside the repo."""
    mod = sys.modules.get(module_name)
    file_attr = getattr(mod, "__file__", None) or (sys.argv[0] if sys.argv else "")
    if not file_attr:
        return None
    try:
        resolved = Path(file_attr).resolve()
        return resolved.relative_to(_REPO_ROOT).as_posix()
    except (OSError, ValueError):
        return None


def load_suite_timings(relpath: str | None, timings_path: Path = TIMINGS_PATH) -> dict[str, int]:
    """Load `{normalized_test_key: positive_ms}` for one test file."""
    if not relpath:
        return {}
    try:
        raw = json.loads(timings_path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return {}
    if not isinstance(raw, dict):
        return {}
    entry = raw.get(relpath)
    if not isinstance(entry, dict):
        return {}
    out: dict[str, int] = {}
    for k, v in entry.items():
        if isinstance(v, (int, float)) and not isinstance(v, bool) and 0 <= v < 86400:
            out[normalize_test_key(str(k))] = max(1, int(round(float(v) * 1000.0)))
    return out


def stable_hash_shard(key: str, count: int) -> int:
    return int.from_bytes(hashlib.sha256(key.encode("utf-8")).digest()[:8], "big") % count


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


def partition_test_ids(
    test_ids: list[str],
    count: int,
    timings_ms: dict[str, int],
) -> tuple[list[list[str]], list[int], str]:
    """Assign sorted `test_ids` across `count` disjoint shards."""
    ordered = sorted(test_ids)
    if count == 1:
        total = sum(timings_ms.get(normalize_test_key(tid), 0) for tid in ordered)
        return [ordered], [total], "single"

    measured: list[tuple[str, int]] = []
    unmeasured: list[str] = []
    for tid in ordered:
        key = normalize_test_key(tid)
        if key in timings_ms:
            measured.append((tid, timings_ms[key]))
        else:
            unmeasured.append(tid)

    if not measured:
        buckets: list[list[str]] = [[] for _ in range(count)]
        for n, tid in enumerate(ordered):
            buckets[n % count].append(tid)
        return buckets, [0] * count, "round-robin"

    kk_bins = kk_partition(measured, count)
    lpt_bins = lpt_partition(measured, count)
    if _score(kk_bins) <= _score(lpt_bins):
        chosen, algo = kk_bins, "kk"
    else:
        chosen, algo = lpt_bins, "lpt"

    buckets = [list(items) for _, items in chosen]
    loads = [load for load, _ in chosen]
    for tid in unmeasured:
        buckets[stable_hash_shard(normalize_test_key(tid), count)].append(tid)

    return [sorted(b) for b in buckets], loads, algo


def parse_shard(argv: list[str]) -> tuple[list[str], tuple[int, int] | None]:
    """(argv without --shard, (index, count) or None). Exits 2 on a malformed shard."""
    rest, shard = [], None
    items = iter(argv)
    for arg in items:
        value = None
        if arg == "--shard":
            value = next(items, "")
        elif arg.startswith("--shard="):
            value = arg.split("=", 1)[1]
        if value is None:
            rest.append(arg)
            continue
        index, _, count = value.partition("/")
        if not (index.isdigit() and count.isdigit() and 1 <= int(index) <= int(count)):
            print(f"error: --shard is I/N with 1 <= I <= N, not {value!r}", file=sys.stderr)
            raise SystemExit(2)
        shard = (int(index), int(count))
    return rest, shard


class _ShardProgram(unittest.TestProgram):
    shard: tuple[int, int] | None = None
    _total_test_count: int = 0
    _module_name: str = "__main__"

    def createTests(self, *args, **kwargs):
        super().createTests(*args, **kwargs)
        if self.shard is None:
            return
        index, count = self.shard
        tests = sorted(_flatten(self.test), key=lambda test: test.id())
        self._total_test_count = len(tests)
        by_id = {test.id(): test for test in tests}
        relpath = suite_relpath(self._module_name)
        timings_ms = load_suite_timings(relpath)
        buckets, loads, algo = partition_test_ids(list(by_id.keys()), count, timings_ms)
        selected_ids = buckets[index - 1]
        self.test = unittest.TestSuite(by_id[tid] for tid in selected_ids)
        extra = f" ({algo}, est={loads[index - 1] / 1000.0:.2f}s)" if algo in ("kk", "lpt") else f" ({algo})"
        print(f"shard {index}/{count}{extra}: {self.test.countTestCases()} of {len(tests)} tests", file=sys.stderr)

    def runTests(self):
        # Python 3.12+ exits 5 (NO TESTS RAN) when a suite has 0 cases; an empty slice of a non-empty
        # sharded file is expected when count > len(tests) and must succeed rather than fail the lane.
        if self.shard is not None and self._total_test_count > 0 and self.test.countTestCases() == 0:
            if self.exit:
                sys.exit(0)
            return
        super().runTests()


def main(module: str = "__main__") -> None:
    argv, shard = parse_shard(sys.argv)
    _ShardProgram.shard = shard
    _ShardProgram._module_name = module
    _ShardProgram(module=module, argv=argv)
