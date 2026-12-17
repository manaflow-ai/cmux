#!/usr/bin/env python3
"""tests/unittest_shard.py: `--shard I/N` splits a unittest file's tests into N disjoint parts that cover it.

Manual lane (kept manual under the 2026-10-23 no-new-CI rule, since lifted): run it when unittest_shard.py changes,
`python3 -I tests/test_unittest_shard.py`; it needs only python3.
"""
import importlib.util
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def _load_unittest_shard():
    spec = importlib.util.spec_from_file_location("unittest_shard_mod", str(ROOT / "tests/unittest_shard.py"))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class UnittestShardsCoverTheFile(unittest.TestCase):
    """tests/unittest_shard.py: the N parts of a file run every test exactly once, and no flag runs them all."""

    def test_parts_are_disjoint_and_cover_every_test(self):
        with tempfile.TemporaryDirectory() as folder:
            target = Path(folder) / "test_seven.py"
            cases = "".join(f"    def test_{n}(self):\n        pass\n" for n in range(7))
            target.write_text(
                "import importlib.util, sys, unittest\n"
                f"spec = importlib.util.spec_from_file_location('unittest_shard', {str(ROOT / 'tests/unittest_shard.py')!r})\n"
                "shard = importlib.util.module_from_spec(spec); spec.loader.exec_module(shard)\n"
                f"class A(unittest.TestCase):\n{cases}class B(unittest.TestCase):\n{cases}"
                "if __name__ == '__main__':\n    shard.main()\n", encoding="utf-8")

            def ran(*args):
                done = subprocess.run([sys.executable, "-I", str(target), "-v", *args], capture_output=True,
                                      text=True, timeout=60)
                self.assertEqual(done.returncode, 0, done.stderr)
                return [line.split(" ...")[0] for line in done.stderr.splitlines() if " ... ok" in line]

            whole = ran()
            self.assertEqual(len(whole), 14)
            parts = [ran("--shard", f"{i}/3") for i in range(1, 4)]
            self.assertEqual(sorted(sum(parts, [])), sorted(whole))
            self.assertTrue(all(4 <= len(part) <= 5 for part in parts), parts)
            self.assertEqual(ran("--shard=2/3"), parts[1])
            for bad in ("0/3", "4/3", "x", "1/0"):
                done = subprocess.run([sys.executable, "-I", str(target), "--shard", bad], capture_output=True,
                                      text=True, timeout=60)
                self.assertEqual(done.returncode, 2, bad)

    def test_empty_shard_of_small_nonempty_file_exits_zero(self):
        with tempfile.TemporaryDirectory() as folder:
            target = Path(folder) / "test_one.py"
            target.write_text(
                "import importlib.util, unittest\n"
                f"spec = importlib.util.spec_from_file_location('unittest_shard', {str(ROOT / 'tests/unittest_shard.py')!r})\n"
                "shard = importlib.util.module_from_spec(spec); spec.loader.exec_module(shard)\n"
                "class Only(unittest.TestCase):\n"
                "    def test_single(self):\n"
                "        pass\n"
                "if __name__ == '__main__':\n"
                "    shard.main()\n",
                encoding="utf-8",
            )
            for i in range(1, 5):
                done = subprocess.run([sys.executable, "-I", str(target), "--shard", f"{i}/4"],
                                      capture_output=True, text=True, timeout=60)
                self.assertEqual(done.returncode, 0, f"shard {i}/4 failed: {done.stderr}")

    def test_timings_manifest_valid_and_kk_lpt_reduces_makespan(self):
        mod = _load_unittest_shard()
        manifest = json.loads(mod.TIMINGS_PATH.read_text(encoding="utf-8"))
        self.assertGreaterEqual(len(manifest), 5)
        for relpath, entries in manifest.items():
            self.assertTrue((ROOT / relpath).is_file(), f"missing suite {relpath}")
            self.assertGreater(len(entries), 20)
            timings_ms = mod.load_suite_timings(relpath)
            test_ids = [f"__main__.{k}" for k in sorted(entries)]
            for count in (3, 4):
                buckets, loads, algo = mod.partition_test_ids(test_ids, count, timings_ms)
                self.assertIn(algo, ("kk", "lpt"))
                flat = [tid for b in buckets for tid in b]
                self.assertEqual(len(flat), len(test_ids))
                self.assertEqual(sorted(flat), sorted(test_ids))
                # Never worse makespan than alphabetical round-robin
                rr = [0] * count
                for i, tid in enumerate(test_ids):
                    rr[i % count] += timings_ms[mod.normalize_test_key(tid)]
                self.assertLessEqual(max(loads), max(rr), f"{relpath} m={count}: KK/LPT {max(loads)} > RR {max(rr)}")

    def test_unmeasured_case_uses_stable_hash_without_reshuffling_measured_cases(self):
        mod = _load_unittest_shard()
        timings_ms = {"C.test_a": 10000, "C.test_b": 8000, "C.test_c": 5000, "C.test_d": 3000, "C.test_e": 2000}
        base_ids = [f"__main__.{k}" for k in sorted(timings_ms)]
        base_buckets, _, _ = mod.partition_test_ids(base_ids, 3, timings_ms)
        base_sets = [set(b) for b in base_buckets]

        new_id = "__main__.C.test_brand_new_unmeasured"
        ext_buckets, _, _ = mod.partition_test_ids(base_ids + [new_id], 3, timings_ms)
        placed = 0
        for idx in range(3):
            self.assertTrue(base_sets[idx].issubset(set(ext_buckets[idx])))
            if new_id in ext_buckets[idx]:
                placed += 1
        self.assertEqual(placed, 1)


if __name__ == "__main__":
    unittest.main()
