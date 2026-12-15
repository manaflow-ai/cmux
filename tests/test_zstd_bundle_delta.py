#!/usr/bin/env python3
"""Differential round-trip and security tests for zstd --patch-from bundle deltas."""
from __future__ import annotations

import hashlib
import os
from pathlib import Path
import random
import shutil
import subprocess
import sys
import tarfile
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/ci"))
import nightly_release_product_reuse as nightly  # noqa: E402
import zstd_bundle_delta as delta_mod  # noqa: E402


def tree_digest(root: Path) -> str:
    """Exact content, symlink-target, and executable-bit SHA-256 over a directory tree."""
    hasher = hashlib.sha256()
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames.sort()
        filenames.sort()
        rel = os.path.relpath(dirpath, root)
        for name in dirnames:
            path = Path(dirpath) / name
            if path.is_symlink():
                hasher.update(f"DL:{rel}/{name}->{os.readlink(path)}\n".encode())
            else:
                hasher.update(f"D:{rel}/{name}\n".encode())
        for name in filenames:
            path = Path(dirpath) / name
            if path.is_symlink():
                hasher.update(f"FL:{rel}/{name}->{os.readlink(path)}\n".encode())
            else:
                mode = path.stat().st_mode & 0o777
                file_hash = delta_mod.sha256_file(path)
                hasher.update(f"F:{rel}/{name}:{mode:o}:{file_hash}\n".encode())
    return hasher.hexdigest()


def make_realistic_products(products: Path, *, binary_payload: bytes, version: str, engine_blob: bytes) -> None:
    app = products / "cmux.app/Contents"
    (app / "MacOS").mkdir(parents=True)
    (app / "Info.plist").write_text(f"<plist><string>{version}</string></plist>\n", encoding="utf-8")
    exe = app / "MacOS/cmux"
    exe.write_bytes(binary_payload)
    exe.chmod(0o755)
    framework = app / "Frameworks/Chromium Embedded Framework.framework"
    (framework / "Versions/A").mkdir(parents=True)
    (framework / "Versions/A/Chromium Embedded Framework").write_bytes(engine_blob)
    (framework / "Versions/Current").symlink_to("A")
    (framework / "Chromium Embedded Framework").symlink_to("Versions/Current/Chromium Embedded Framework")
    (app / "Helpers/cmux-remote-browser-host.app/Contents").mkdir(parents=True)
    dsym = products / "cmux.app.dSYM/Contents/Resources/DWARF"
    dsym.mkdir(parents=True)
    (dsym / "cmux").write_bytes(b"dwarf-" + version.encode() + b"-" + binary_payload[:1024])


@unittest.skipUnless(nightly._zstd_binary() is not None, "zstd binary is required")
class ZstdBundleDeltaTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def test_differential_round_trip_exact_sha256_and_10x_smaller_delta(self) -> None:
        # 8 MiB incompressible Chromium-like engine blob (identical across consecutive builds)
        rng = random.Random(42)
        engine_blob = rng.randbytes(8 * 1024 * 1024)
        base_bin = b"\xcf\xfa\xed\xfe" + rng.randbytes(256 * 1024)
        # Mutate 16 KiB in the middle of the executable (typical incremental Swift/Rust rebuild)
        new_bin = base_bin[:100_000] + rng.randbytes(16 * 1024) + base_bin[116_384:]

        old_products = self.dir / "old"
        new_products = self.dir / "new"
        make_realistic_products(old_products, binary_payload=base_bin, version="4948246008701", engine_blob=engine_blob)
        make_realistic_products(new_products, binary_payload=new_bin, version="4948647641201", engine_blob=engine_blob)

        # Baseline full .tar.gz via nightly_release_product_reuse.pack()
        full_gz = self.dir / "full.tar.gz"
        pack_out = nightly.pack(new_products, full_gz)
        self.assertTrue(pack_out["archive"], pack_out)
        full_gz_size = full_gz.stat().st_size

        # zstd --patch-from binary delta
        delta_file = self.dir / "bundle.tar.zst.delta"
        created = delta_mod.pack_products_delta(old_products, new_products, delta_file, level=3)
        self.assertLess(
            created.delta_bytes * 10,
            full_gz_size,
            f"expected >=10x size reduction: delta={created.delta_bytes} vs full_gz={full_gz_size}",
        )

        # Differential apply + byte-for-byte SHA-256 verification on both tar and unpacked tree
        restored = self.dir / "restored"
        applied = delta_mod.apply_products_delta(
            old_products,
            delta_file,
            restored,
            expected_sha256=created.new_sha256,
        )
        self.assertEqual(applied.output_sha256, created.new_sha256)
        self.assertEqual(applied.output_bytes, created.new_bytes)
        self.assertEqual(tree_digest(restored), tree_digest(new_products))

    def test_tampered_delta_or_wrong_base_fails_closed(self) -> None:
        rng = random.Random(7)
        engine = rng.randbytes(256 * 1024)
        old_p, new_p, wrong_p = self.dir / "old", self.dir / "new", self.dir / "wrong"
        make_realistic_products(old_p, binary_payload=b"v1" * 4096, version="1", engine_blob=engine)
        make_realistic_products(new_p, binary_payload=b"v2" * 4096, version="2", engine_blob=engine)
        make_realistic_products(wrong_p, binary_payload=b"v0" * 4096, version="0", engine_blob=rng.randbytes(256 * 1024))

        delta_file = self.dir / "d.delta"
        created = delta_mod.pack_products_delta(old_p, new_p, delta_file)

        # Wrong expected SHA-256 fails closed and leaves destination absent
        out_bad_sha = self.dir / "out-bad-sha"
        with self.assertRaisesRegex(delta_mod.DeltaError, "does not match expected"):
            delta_mod.apply_products_delta(old_p, delta_file, out_bad_sha, expected_sha256="0" * 64)
        self.assertFalse(out_bad_sha.exists())

        # Wrong base products fails closed
        out_wrong_base = self.dir / "out-wrong-base"
        with self.assertRaises(delta_mod.DeltaError):
            delta_mod.apply_products_delta(wrong_p, delta_file, out_wrong_base, expected_sha256=created.new_sha256)
        self.assertFalse(out_wrong_base.exists())

        # Single bit flip in delta fails closed
        corrupt = self.dir / "corrupt.delta"
        raw = bytearray(delta_file.read_bytes())
        raw[len(raw) // 2] ^= 0xFF
        corrupt.write_bytes(bytes(raw))
        out_corrupt = self.dir / "out-corrupt"
        with self.assertRaises(delta_mod.DeltaError):
            delta_mod.apply_products_delta(old_p, corrupt, out_corrupt, expected_sha256=created.new_sha256)
        self.assertFalse(out_corrupt.exists())

    def test_tar_zst_pack_and_unpack_round_trip(self) -> None:
        products = self.dir / "built"
        make_realistic_products(products, binary_payload=b"\xcf\xfa\xed\xfe" * 1024, version="42", engine_blob=b"cef" * 4096)
        zst_archive = self.dir / "cmux-prebuilt-app.tar.zst"
        out = nightly.pack(products, zst_archive)
        self.assertEqual(out["archive"], str(zst_archive))
        self.assertTrue(zst_archive.read_bytes().startswith(nightly.ZSTD_MAGIC))
        restored = self.dir / "restored-zst"
        nightly.unpack(zst_archive, restored)
        self.assertEqual(tree_digest(restored), tree_digest(products))

    def test_delta_unpack_enforces_path_traversal_guard(self) -> None:
        old_tar = self.dir / "old.tar"
        evil_tar = self.dir / "evil.tar"
        with tarfile.open(old_tar, "w", format=tarfile.PAX_FORMAT) as tf:
            info = tarfile.TarInfo("cmux.app/Contents/Info.plist")
            data = b"<plist/>"
            info.size = len(data)
            tf.addfile(info, subprocess.io.BytesIO(data) if hasattr(subprocess, "io") else __import__("io").BytesIO(data))
        with tarfile.open(evil_tar, "w", format=tarfile.PAX_FORMAT) as tf:
            info = tarfile.TarInfo("../escape.txt")
            data = b"pwn"
            info.size = len(data)
            tf.addfile(info, __import__("io").BytesIO(data))
        delta_file = self.dir / "evil.delta"
        created = delta_mod.create_delta(old_tar, evil_tar, delta_file)
        reconstructed = self.dir / "reconstructed.tar"
        delta_mod.apply_delta(old_tar, delta_file, reconstructed, expected_sha256=created.new_sha256)
        with self.assertRaisesRegex(nightly.reuse.Miss, "unsafe member"):
            nightly.unpack(reconstructed, self.dir / "evil-out")


if __name__ == "__main__":
    unittest.main()
