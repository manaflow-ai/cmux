#!/usr/bin/env python3
"""Unit tests for pack-webviews-chunks.py content-addressed cache & parallel packing."""

from __future__ import annotations

import hashlib
import importlib.util
import lzma
import os
import tempfile
import unittest
from pathlib import Path
from unittest import mock
import zlib

ROOT = Path(__file__).resolve().parents[3]
SCRIPT = ROOT / "scripts" / "cmux-next" / "pack-webviews-chunks.py"


def load():
    spec = importlib.util.spec_from_file_location("pack_webviews_chunks_cache_test", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    assert spec.loader is not None
    spec.loader.exec_module(module)
    return module


class PackWebviewsChunksCacheTests(unittest.TestCase):
    def setUp(self) -> None:
        self.pack = load()
        self.tmp = tempfile.TemporaryDirectory()
        self.base = Path(self.tmp.name)
        self.app = self.base / "webviews-app"
        self.chunks = self.app / "chunks"
        self.chunks.mkdir(parents=True)
        self.cache = self.base / "cache"

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def test_warm_cache_skips_deflate_and_corrupt_entry_self_heals(self) -> None:
        raw_a = b"export const a = 1;\n" * 4000
        raw_b = b".cls { color: red; }\n" * 4000
        (self.chunks / "a.mjs").write_bytes(raw_a)
        (self.chunks / "b.css").write_bytes(raw_b)

        done1 = self.pack.pack_folder(self.app, cache=self.cache)
        self.assertEqual([d[0] for d in done1], ["chunks/a.mjs", "chunks/b.css"])
        self.assertEqual(zlib.decompress((self.chunks / "a.mjs.deflate").read_bytes(), -15), raw_a)
        self.assertEqual(zlib.decompress((self.chunks / "b.css.deflate").read_bytes(), -15), raw_b)

        # Incremental build restores raw copies; warm cache hit must NOT call deflate_raw.
        (self.chunks / "a.mjs").write_bytes(raw_a)
        (self.chunks / "b.css").write_bytes(raw_b)
        with mock.patch.object(self.pack, "deflate_raw", side_effect=AssertionError("should hit cache")):
            done2 = self.pack.pack_folder(self.app, cache=self.cache)
        self.assertEqual([d[0] for d in done2], ["chunks/a.mjs", "chunks/b.css"])
        self.assertEqual(zlib.decompress((self.chunks / "a.mjs.deflate").read_bytes(), -15), raw_a)

        # Poison a cache entry: verification rejects it, re-compresses, and repairs the cache.
        cached_a = self.cache / f"{hashlib.sha256(raw_a).hexdigest()}.deflate"
        cached_a.write_bytes(b"corrupted-not-deflate")
        (self.chunks / "a.mjs").write_bytes(raw_a)
        self.pack.pack_folder(self.app, cache=self.cache)
        self.assertEqual(zlib.decompress((self.chunks / "a.mjs.deflate").read_bytes(), -15), raw_a)
        self.assertEqual(zlib.decompress(cached_a.read_bytes(), -15), raw_a)

    def test_symlink_cache_entry_is_ignored(self) -> None:
        raw = b"export const s = 42;\n" * 4000
        cached = self.cache / f"{hashlib.sha256(raw).hexdigest()}.deflate"
        self.cache.mkdir(parents=True, exist_ok=True)
        outside = self.base / "outside.deflate"
        outside.write_bytes(self.pack.deflate_raw(raw))
        cached.symlink_to(outside)

        (self.chunks / "s.mjs").write_bytes(raw)
        called = []
        orig = self.pack.deflate_raw
        def spy(data: bytes) -> bytes:
            called.append(len(data))
            return orig(data)
        with mock.patch.object(self.pack, "deflate_raw", side_effect=spy):
            self.pack.pack_folder(self.app, cache=self.cache)
        self.assertEqual(len(called), 1)
        self.assertEqual(zlib.decompress((self.chunks / "s.mjs.deflate").read_bytes(), -15), raw)

    def test_main_uses_target_temp_dir_cache_by_default_and_honors_no_cache(self) -> None:
        raw = b"export const envCache = true;\n" * 4000
        temp_dir = self.base / "xcode-temp"
        (self.chunks / "env.mjs").write_bytes(raw)
        with mock.patch.dict(os.environ, {"TARGET_TEMP_DIR": str(temp_dir)}):
            self.assertEqual(self.pack.main([str(self.app)]), 0)
        cached = temp_dir / "packed-webviews-chunks" / f"{hashlib.sha256(raw).hexdigest()}.deflate"
        self.assertTrue(cached.is_file())

        # --no-cache ignores TARGET_TEMP_DIR.
        temp_dir2 = self.base / "xcode-temp-disabled"
        (self.chunks / "env.mjs").write_bytes(raw)
        with mock.patch.dict(os.environ, {"TARGET_TEMP_DIR": str(temp_dir2)}):
            self.assertEqual(self.pack.main([str(self.app), "--no-cache"]), 0)
        self.assertFalse((temp_dir2 / "packed-webviews-chunks").exists())


    def test_xz_warm_cache_hit_and_corrupt_self_heal(self) -> None:
        raw_css = b"".join(
            f".cmux-rule-{i:04d} {{ color: rgb({i % 255}, {(i * 5) % 255}, {(i * 11) % 255}); }}\n".encode()
            for i in range(1800)
        )
        (self.app / "pane.css").write_bytes(raw_css)
        done1 = self.pack.pack_folder(self.app, cache=self.cache, xz_root_assets=("pane.css",))
        self.assertEqual([d[0] for d in done1], ["pane.css"])
        self.assertTrue((self.app / "pane.css.xz").is_file())
        self.assertEqual(lzma.decompress((self.app / "pane.css.xz").read_bytes()), raw_css)

        # Warm cache hit must skip both deflate_raw and xz_compress.
        (self.app / "pane.css").write_bytes(raw_css)
        with (
            mock.patch.object(self.pack, "deflate_raw", side_effect=AssertionError("should hit deflate cache")),
            mock.patch.object(self.pack, "xz_compress", side_effect=AssertionError("should hit xz cache")),
        ):
            self.pack.pack_folder(self.app, cache=self.cache, xz_root_assets=("pane.css",))
        self.assertEqual(lzma.decompress((self.app / "pane.css.xz").read_bytes()), raw_css)

        # Poison cached .xz entry: verification rejects it, re-compresses, and repairs cache.
        cached_xz = self.cache / f"{hashlib.sha256(raw_css).hexdigest()}.xz"
        cached_xz.write_bytes(b"corrupted-xz")
        (self.app / "pane.css").write_bytes(raw_css)
        self.pack.pack_folder(self.app, cache=self.cache, xz_root_assets=("pane.css",))
        self.assertEqual(lzma.decompress((self.app / "pane.css.xz").read_bytes()), raw_css)
        self.assertEqual(lzma.decompress(cached_xz.read_bytes()), raw_css)


if __name__ == "__main__":
    unittest.main()
