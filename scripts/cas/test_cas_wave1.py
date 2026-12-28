#!/usr/bin/env python3
"""Parity and regression tests for scripts/cas Wave 1 optimizations."""
from __future__ import annotations

import hashlib
import importlib.util
import json
import os
import sys
import tempfile
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent


def _load(name: str):
    saved_path = list(sys.path)
    sys.path.insert(0, str(HERE))
    try:
        spec = importlib.util.spec_from_file_location(f"cas_w1_{name}", HERE / f"{name}.py")
        mod = importlib.util.module_from_spec(spec)
        sys.modules[f"cas_w1_{name}"] = mod
        spec.loader.exec_module(mod)
        return mod
    finally:
        sys.path[:] = saved_path


auf = _load("acpmux_update_files")
aur = _load("acpmux_update_replay")
ddr = _load("derived_data_replay")
mur = _load("mac_update_replay")
wot = _load("web_ota_replay")


class CasWave1Tests(unittest.TestCase):
    def test_acpmux_update_files_channel_cache_and_sha256(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root / "channels").mkdir()
            (root / "tree" / "oldk").mkdir(parents=True)
            payload = b"binary-content-1234567890" * 100
            h = hashlib.sha256(payload).hexdigest()
            (root / "tree" / "oldk" / "cmux-tui-acpmux-linux").write_bytes(payload)
            (root / "channels" / "feat-cmux-next.json").write_text(
                json.dumps({"key": "oldk", "binaries": {"cmux-tui-acpmux-linux": h}}),
                encoding="utf-8",
            )
            feeds = auf._load_channel_feeds(str(root), ["feat-cmux-next", "feat-cmux-next"])
            self.assertEqual(len(feeds), 1)
            self.assertEqual(
                auf.olds(str(root), ["feat-cmux-next"], "newk", "cmux-tui-acpmux-linux", channel_feeds=feeds),
                {h: "oldk"},
            )
            dst = root / "copied"
            self.assertEqual(auf._read_and_sha256(str(root), "tree/oldk/cmux-tui-acpmux-linux", dst), h)
            self.assertEqual(auf.sha256(dst), h)

    def test_web_ota_scandir_and_raw_fd_equality(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            t1, t2 = root / "t1", root / "t2"
            (t1 / "sub").mkdir(parents=True)
            (t2 / "sub").mkdir(parents=True)
            (t1 / "a.js").write_bytes(b"same-bytes")
            (t2 / "a.js").write_bytes(b"same-bytes")
            (t1 / "sub" / "b.js").write_bytes(b"old-bytes!")
            (t2 / "sub" / "b.js").write_bytes(b"new-bytes!")
            (t2 / "sub" / "c.js").write_bytes(b"brand-new")

            m1 = wot._tree_files_sized(str(t1))
            m2 = wot._tree_files_sized(str(t2))
            self.assertEqual(set(m1.keys()), {"a.js", "sub/b.js"})
            self.assertEqual(set(m2.keys()), {"a.js", "sub/b.js", "sub/c.js"})
            self.assertTrue(wot._files_equal_raw(m1["a.js"][0], m2["a.js"][0], m1["a.js"][1]))
            self.assertFalse(wot._files_equal_raw(m1["sub/b.js"][0], m2["sub/b.js"][0], m1["sub/b.js"][1]))

            seen_zstd = []
            with mock.patch.object(wot, "zstd_size", side_effect=lambda new, old=None: seen_zstd.append((Path(new).name, old is not None)) or 42):
                rows = [{"i": 0}]
                wot.add_patch_from(rows, [str(t1), str(t2)], [1000, 1000], 2)
            self.assertEqual(rows[0]["patch_bytes"], 84)
            self.assertEqual(sorted(seen_zstd), [("b.js", True), ("c.js", False)])

    def test_derived_data_find_seeds_early_stop(self):
        calls = []

        def fake_head(key):
            calls.append(key)
            return 1000 if key.endswith(("s1", "s2")) else None

        shas = ["s0", "s1", "s2"] + [f"s{i}" for i in range(3, 120)]
        with mock.patch.object(ddr, "head", side_effect=fake_head):
            res = ddr.find_seeds("p-", shas, count=2)
        self.assertEqual(res, [("s2", 1000), ("s1", 1000)])
        # Stopped after the first batch instead of probing all 120 SHAs
        self.assertLess(len(calls), 30)

    def test_mac_update_discover_parallel_preserves_order(self):
        fake_runs = [{"id": 2000 + i, "run_attempt": 1} for i in range(15)]

        def fake_api(*_a, **_kw):
            return {"workflow_runs": fake_runs}

        def fake_head(url):
            return not url.endswith("200101.dmg")

        with mock.patch.object(mur, "api", side_effect=fake_api), mock.patch.object(mur, "head_ok", side_effect=fake_head):
            got = mur.discover("o/r", "tok", 5, "https://x", "arm64", pages=1)
        self.assertEqual(got, ["200001", "200201", "200301", "200401", "200501"])


if __name__ == "__main__":
    unittest.main()
