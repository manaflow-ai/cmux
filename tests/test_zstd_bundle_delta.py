#!/usr/bin/env python3
"""Differential round-trip and security tests for zstd --patch-from bundle deltas."""
from __future__ import annotations

import hashlib
import json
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

    def test_pack_products_delta_and_create_delta_overlap_tars_and_hashes(self) -> None:
        import threading  # noqa: PLC0415
        from unittest import mock  # noqa: PLC0415

        rng = random.Random(99)
        engine = rng.randbytes(64 * 1024)
        old_dir = self.dir / "old"
        new_dir = self.dir / "new"
        make_realistic_products(old_dir, binary_payload=b"\xcf\xfa\xed\xfe" + b"a" * 4096, version="1", engine_blob=engine)
        make_realistic_products(new_dir, binary_payload=b"\xcf\xfa\xed\xfe" + b"b" * 4096, version="2", engine_blob=engine)

        tar_barrier = threading.Barrier(2, timeout=5)
        orig_write_tar = delta_mod.write_deterministic_tar

        def _barrier_tar(products: Path, out_tar: Path) -> str:
            tar_barrier.wait()
            return orig_write_tar(products, out_tar)

        out_delta = self.dir / "parallel.delta"
        with mock.patch.object(delta_mod, "write_deterministic_tar", side_effect=_barrier_tar):
            res = delta_mod.pack_products_delta(old_dir, new_dir, out_delta)
        self.assertTrue(out_delta.is_file())
        self.assertGreater(res.delta_bytes, 0)

        old_tar = self.dir / "o.tar"
        new_tar = self.dir / "n.tar"
        orig_write_tar(old_dir, old_tar)
        orig_write_tar(new_dir, new_tar)
        hash_barrier = threading.Barrier(2, timeout=5)
        orig_sha = delta_mod.sha256_file

        def _barrier_sha(path: Path) -> str:
            if path in (old_tar, new_tar):
                hash_barrier.wait()
            return orig_sha(path)

        with mock.patch.object(delta_mod, "sha256_file", side_effect=_barrier_sha):
            res2 = delta_mod.create_delta(old_tar, new_tar, self.dir / "parallel2.delta")
        self.assertEqual(res2.old_sha256, res.old_sha256)
        self.assertEqual(res2.new_sha256, res.new_sha256)




@unittest.skipUnless(nightly._zstd_binary() is not None, "zstd binary is required")
class NightlyPrebuildDeltaHandoffTests(unittest.TestCase):
    """End-to-end builder -> signer differential handoff, fallback, corruption, and RC reuse tests."""

    SOURCE_1 = "a" * 40
    SOURCE_2 = "b" * 40
    REF = "refs/heads/nightly-next"
    REPO = "manaflow-ai/cmux"

    def setUp(self) -> None:
        import nightly_prebuild as pb
        self.pb = pb
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)
        rng = random.Random(12345)
        self.engine_blob = rng.randbytes(4 * 1024 * 1024)
        self.bin1 = b"\xcf\xfa\xed\xfe" + rng.randbytes(128 * 1024)
        self.bin2 = self.bin1[:50_000] + rng.randbytes(8 * 1024) + self.bin1[58_192:]
        self.prod1 = self.dir / "prod1"
        self.prod2 = self.dir / "prod2"
        make_realistic_products(self.prod1, binary_payload=self.bin1, version="1001", engine_blob=self.engine_blob)
        make_realistic_products(self.prod2, binary_payload=self.bin2, version="1002", engine_blob=self.engine_blob)

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def _env(self, run_id: str, source_sha: str, cache_dir: Path, **extra: str) -> dict[str, str]:
        return {
            "GITHUB_REPOSITORY": self.REPO,
            "GITHUB_REPOSITORY_ID": "999",
            "GITHUB_RUN_ID": run_id,
            "GITHUB_RUN_ATTEMPT": "1",
            "GITHUB_JOB": self.pb.BUILD_JOB,
            "RUNNER_NAME": "builder-1",
            "NIGHTLY_BUILD_SHA": source_sha,
            "GITHUB_REF": self.REF,
            "CMUX_BUILD_CLEAN_ENV": "trusted-only-runner",
            "CMUX_CI_FLEET_CACHE_OFF": "1",
            "NIGHTLY_PREBUILD_BASIS_CACHE_DIR": str(cache_dir),
            "NIGHTLY_PREBUILD_BASIS_MIN_FREE_BYTES": "0",
            **extra,
        }

    def test_builder_to_signer_full_then_delta_exact_sha256_and_cold_fallback(self) -> None:
        from unittest.mock import patch

        builder_cache = self.dir / "builder-cache"
        signer_warm_cache = self.dir / "signer-warm-cache"
        signer_cold_cache = self.dir / "signer-cold-cache"

        # Run 1: no prior basis -> emits full zstd-full-v1 and seeds builder basis cache
        handoff1 = self.dir / "handoff1"
        archive1 = handoff1 / self.pb.ARCHIVE_NAME
        with patch.dict(os.environ, self._env("1001", self.SOURCE_1, builder_cache)):
            manifest1 = self.pb.pack_handoff(self.prod1, archive1)
        self.assertEqual(manifest1["format"], self.pb.HANDOFF_FORMAT_ZSTD_FULL)
        self.assertTrue(archive1.read_bytes().startswith(nightly.ZSTD_MAGIC))
        self.assertIn("tar_sha256", manifest1)
        self.assertGreater(manifest1["tar_bytes"], 0)

        # Warm signer unpacks Run 1 -> exact tree SHA-256 match + seeds signer basis cache
        out1 = self.dir / "signer-out1"
        with patch.dict(os.environ, self._env("1001", self.SOURCE_1, signer_warm_cache)):
            checked1 = self.pb.check_handoff(handoff1, "1001", self.SOURCE_1, manifest1["sha256"])
            self.pb.unpack_verified_handoff(archive1, checked1, out1, workdir=self.dir / "work1")
        self.assertEqual(tree_digest(out1), tree_digest(self.prod1))
        self.assertIsNotNone(self.pb.BasisCache(signer_warm_cache, min_free_bytes=0).get(manifest1["tar_sha256"]))

        # Run 2: confirmed basis -> emits zstd-patch-v1 delta (>10x smaller than Run 1 full zstd!)
        handoff2 = self.dir / "handoff2"
        archive2 = handoff2 / self.pb.ARCHIVE_NAME
        with (
            patch.dict(os.environ, self._env("1002", self.SOURCE_2, builder_cache)),
            patch.object(self.pb, "_confirm_basis_available", return_value=True) as confirm,
        ):
            manifest2 = self.pb.pack_handoff(self.prod2, archive2)
        confirm.assert_called_once()
        self.assertEqual(manifest2["format"], self.pb.HANDOFF_FORMAT_ZSTD_PATCH)
        self.assertEqual(manifest2["basis"]["run_id"], "1001")
        self.assertEqual(manifest2["basis"]["tar_sha256"], manifest1["tar_sha256"])
        self.assertLess(manifest2["bytes"] * 10, manifest1["bytes"])

        # Warm signer applies delta using local basis cache (zero remote basis fetch!)
        out2_warm = self.dir / "signer-out2-warm"
        with (
            patch.dict(os.environ, self._env("1002", self.SOURCE_2, signer_warm_cache)),
            patch.object(self.pb, "_fetch_basis_archive", side_effect=AssertionError("must use local cache")),
        ):
            checked2 = self.pb.check_handoff(handoff2, "1002", self.SOURCE_2, manifest2["sha256"])
            self.pb.unpack_verified_handoff(archive2, checked2, out2_warm, workdir=self.dir / "work2-warm")
        self.assertEqual(tree_digest(out2_warm), tree_digest(self.prod2))

        # Cold signer (empty basis cache) automatically fetches Run 1 basis, caches it, and reconstructs Run 2
        out2_cold = self.dir / "signer-out2-cold"
        with (
            patch.dict(os.environ, self._env("1002", self.SOURCE_2, signer_cold_cache)),
            patch.object(self.pb, "_fetch_basis_archive", return_value=archive1) as fetch_basis,
        ):
            checked2_cold = self.pb.check_handoff(handoff2, "1002", self.SOURCE_2, manifest2["sha256"])
            self.pb.unpack_verified_handoff(archive2, checked2_cold, out2_cold, workdir=self.dir / "work2-cold")
        fetch_basis.assert_called_once()
        self.assertEqual(tree_digest(out2_cold), tree_digest(self.prod2))
        self.assertIsNotNone(self.pb.BasisCache(signer_cold_cache, min_free_bytes=0).get(manifest1["tar_sha256"]))

    def test_corrupt_local_basis_evicts_and_recovers_via_fetch(self) -> None:
        from unittest.mock import patch

        builder_cache = self.dir / "builder-cache"
        signer_cache = self.dir / "signer-cache"
        handoff1 = self.dir / "h1"
        archive1 = handoff1 / self.pb.ARCHIVE_NAME
        with patch.dict(os.environ, self._env("2001", self.SOURCE_1, builder_cache)):
            manifest1 = self.pb.pack_handoff(self.prod1, archive1)
        handoff2 = self.dir / "h2"
        archive2 = handoff2 / self.pb.ARCHIVE_NAME
        with (
            patch.dict(os.environ, self._env("2002", self.SOURCE_2, builder_cache, NIGHTLY_PREBUILD_BASIS_TRUST_LOCAL="1")),
        ):
            manifest2 = self.pb.pack_handoff(self.prod2, archive2)

        # Seed signer cache with Run 1, then corrupt the cached basis tar bytes
        with patch.dict(os.environ, self._env("2001", self.SOURCE_1, signer_cache)):
            self.pb.unpack_verified_handoff(archive1, manifest1, self.dir / "s1", workdir=self.dir / "w1")
        cached_tar = self.pb.BasisCache(signer_cache, min_free_bytes=0).tar_path(manifest1["tar_sha256"])
        corrupted = bytearray(cached_tar.read_bytes())
        corrupted[len(corrupted) // 2] ^= 0xAA
        cached_tar.write_bytes(bytes(corrupted))

        # Signer must detect corrupt basis, evict it, fetch fresh verified basis, and reconstruct Run 2 exactly
        out2 = self.dir / "s2"
        with (
            patch.dict(os.environ, self._env("2002", self.SOURCE_2, signer_cache)),
            patch.object(self.pb, "_fetch_basis_archive", return_value=archive1) as fetch_basis,
        ):
            self.pb.unpack_verified_handoff(archive2, manifest2, out2, workdir=self.dir / "w2")
        fetch_basis.assert_called_once()
        self.assertEqual(tree_digest(out2), tree_digest(self.prod2))

    def test_basis_github_download_goes_on_where_a_failed_try_ended(self) -> None:
        """Each try may use the whole budget and gets the folder with what already arrived."""
        from unittest.mock import patch

        payload = b"basis-archive"
        calls = []

        def fake_run(command, **kwargs):
            arg = lambda name: command[command.index(name) + 1]  # noqa: E731
            calls.append((kwargs["timeout"], float(arg("--deadline")), arg("--resume-dir")))
            if len(calls) == 1:
                (Path(arg("--resume-dir")) / "artifact.zip").write_bytes(b"part")
                raise subprocess.CalledProcessError(1, command)
            self.assertEqual((Path(arg("--resume-dir")) / "artifact.zip").read_bytes(), b"part")
            out = Path(arg("--out"))
            (out / self.pb.ARCHIVE_NAME).write_bytes(payload)
            return subprocess.CompletedProcess(command, 0)

        basis = {"archive_sha256": hashlib.sha256(payload).hexdigest(), "run_id": "1", "artifact": "a"}
        env = {"GITHUB_REPOSITORY": self.REPO, "CI_CACHE_R2_PUBLIC_URL": ""}
        with patch.dict(os.environ, env), \
                patch.object(self.pb, "_fetch_basis_via_peer", return_value=None), \
                patch.object(self.pb, "BASIS_PAUSE_SECONDS", 0), \
                patch.object(self.pb, "run_bounded", side_effect=fake_run):
            got = self.pb._fetch_basis_archive(basis, self.dir / "fetch", 600.0, self.dir / "kept")
        self.assertEqual(got.read_bytes(), payload)
        self.assertEqual(len(calls), 2)
        self.assertGreater(calls[0][0], 590)  # not cut at 120 s
        self.assertLess(calls[0][1], calls[0][0])  # it ends itself, and saves what it has, before it is killed
        self.assertEqual({c[2] for c in calls}, {str(self.dir / "kept")})

    def test_cold_basis_lan_fetch_hits_through_the_real_destination_claim(self) -> None:
        """The basis lookup must leave the destination for lan_fetch_exact to claim (it refuses an existing one)."""
        from unittest.mock import patch
        import node_product_cache as cache
        import peer_product_source as peer

        payload = b"basis-archive-over-lan"
        source = self.dir / "served.bin"
        source.write_bytes(payload)
        helper = self.dir / "fake-lan-helper"
        helper.write_text(f'#!/bin/sh\n/bin/cp "{source}" "$3"\n')
        helper.chmod(0o755)
        basis = {"archive_sha256": hashlib.sha256(payload).hexdigest(), "source_sha": "a" * 40,
                 "run_id": "49784878368", "run_attempt": "1", "artifact": "a"}
        with patch.object(cache, "configured_existing_store", return_value=None), \
                patch.object(peer, "lan_helper", return_value=helper):
            got = self.pb._fetch_basis_via_peer(basis, self.dir / "basis-fetch")
        self.assertIsNotNone(got)
        self.assertEqual(got.read_bytes(), payload)

    def test_builder_packs_full_when_its_store_lost_the_basis_archive(self) -> None:
        """A delta whose basis archive no LAN peer serves sends the cold signer to GitHub, so the builder packs full."""
        from unittest.mock import patch
        import node_product_cache as cache

        builder_cache = self.dir / "builder-cache"
        archive1 = self.dir / "s1" / self.pb.ARCHIVE_NAME
        with patch.dict(os.environ, self._env("4001", self.SOURCE_1, builder_cache)):
            manifest1 = self.pb.pack_handoff(self.prod1, archive1)
        self.assertEqual(manifest1["format"], self.pb.HANDOFF_FORMAT_ZSTD_FULL)

        store_root = self.dir / "store"
        (store_root / "objects").mkdir(parents=True)

        class FakeStore:
            root = store_root

        def pack(run_id: str) -> dict:
            out = self.dir / f"s{run_id}" / self.pb.ARCHIVE_NAME
            with patch.dict(os.environ, self._env(run_id, self.SOURCE_2, builder_cache)), \
                    patch.object(self.pb, "_confirm_basis_available", return_value=True), \
                    patch.object(cache, "configured_existing_store", return_value=FakeStore()):
                return self.pb.pack_handoff(self.prod2, out)

        self.assertEqual(pack("4002")["format"], self.pb.HANDOFF_FORMAT_ZSTD_FULL)

        entry = store_root / "objects" / "ab" / ("ab" + "0" * 62)
        entry.mkdir(parents=True)
        (entry / cache.OBJECT_NAME).write_bytes(archive1.read_bytes())
        (entry / cache.METADATA_NAME).write_text(json.dumps(
            {"object_digest": manifest1["sha256"], "size": archive1.stat().st_size}))
        with patch.object(cache, "configured_existing_store", return_value=FakeStore()):
            self.assertTrue(self.pb._basis_held_by_store({"archive_sha256": manifest1["sha256"]}))
            self.assertFalse(self.pb._basis_held_by_store({"archive_sha256": "1" * 64}))
        with patch.object(cache, "configured_existing_store", return_value=None):
            self.assertIsNone(self.pb._basis_held_by_store({"archive_sha256": manifest1["sha256"]}))

    def test_a_stalled_direct_lan_take_is_taken_again_not_compiled(self) -> None:
        """Run 49839665616: the LAN hit, one basis download stalled the whole budget, and the signer had no app."""
        from unittest.mock import patch

        calls = []

        def fake_stage(run_id, workdir, timeout, r2=None, direct=None):
            calls.append((timeout, direct))
            if direct is not None:
                raise subprocess.TimeoutExpired("basis", timeout)

        with patch.object(self.pb, "stage_archive", side_effect=fake_stage):
            verdict, why = self.pb.take_direct("1", self.dir / "work", self.dir / "peer")
        self.assertEqual((verdict, why), ("ready", ""))
        self.assertEqual(len(calls), 2)
        self.assertLessEqual(calls[0][0], self.pb.DOWNLOAD_WAIT_SECONDS / 2)

    def test_builder_falls_back_to_full_on_unconfirmed_basis_high_ratio_or_opt_out(self) -> None:
        from unittest.mock import patch

        builder_cache = self.dir / "builder-cache"
        archive1 = self.dir / "h1" / self.pb.ARCHIVE_NAME
        with patch.dict(os.environ, self._env("3001", self.SOURCE_1, builder_cache)):
            manifest1 = self.pb.pack_handoff(self.prod1, archive1)
        self.assertEqual(manifest1["format"], self.pb.HANDOFF_FORMAT_ZSTD_FULL)

        # Unconfirmed basis (e.g. Run 1 upload failed) -> safe fallback to full zstd-full-v1
        archive2 = self.dir / "h2" / self.pb.ARCHIVE_NAME
        with (
            patch.dict(os.environ, self._env("3002", self.SOURCE_2, builder_cache)),
            patch.object(self.pb, "_confirm_basis_available", return_value=False),
        ):
            manifest2 = self.pb.pack_handoff(self.prod2, archive2)
        self.assertEqual(manifest2["format"], self.pb.HANDOFF_FORMAT_ZSTD_FULL)

        # Major rebuild (completely new incompressible engine blob) -> ratio guard emits fresh full zstd-full-v1
        prod3 = self.dir / "prod3"
        rng_new = random.Random(99999)
        make_realistic_products(
            prod3, binary_payload=b"\xcf\xfa\xed\xfe" + rng_new.randbytes(128 * 1024),
            version="3003", engine_blob=rng_new.randbytes(4 * 1024 * 1024),
        )
        archive3 = self.dir / "h3" / self.pb.ARCHIVE_NAME
        with patch.dict(os.environ, self._env("3003", self.SOURCE_2, builder_cache, NIGHTLY_PREBUILD_BASIS_TRUST_LOCAL="1")):
            manifest3 = self.pb.pack_handoff(prod3, archive3)
        self.assertEqual(manifest3["format"], self.pb.HANDOFF_FORMAT_ZSTD_FULL)

        # NIGHTLY_PREBUILD_DELTA=off -> full zstd-full-v1
        archive4 = self.dir / "h4" / self.pb.ARCHIVE_NAME
        with patch.dict(
            os.environ,
            self._env("3004", self.SOURCE_2, builder_cache, NIGHTLY_PREBUILD_DELTA="off", NIGHTLY_PREBUILD_BASIS_TRUST_LOCAL="1"),
        ):
            manifest4 = self.pb.pack_handoff(self.prod2, archive4)
        self.assertEqual(manifest4["format"], self.pb.HANDOFF_FORMAT_ZSTD_FULL)

        # NIGHTLY_PREBUILD_CODEC=gz -> legacy gzip
        archive5 = self.dir / "h5" / self.pb.ARCHIVE_NAME
        with patch.dict(os.environ, self._env("3005", self.SOURCE_2, builder_cache, NIGHTLY_PREBUILD_CODEC="gz")):
            manifest5 = self.pb.pack_handoff(self.prod2, archive5)
        self.assertNotIn("format", manifest5)
        self.assertTrue(archive5.read_bytes().startswith(nightly.GZIP_MAGIC))

    def test_single_pass_zst_unpack_and_seek_prescan_truncation(self) -> None:
        from unittest.mock import patch

        zst = self.dir / "single.tar.zst"
        out = nightly.pack(self.prod1, zst)
        self.assertTrue(out["archive"])
        calls = 0
        orig = nightly._open_tar_stream

        def counting_open(archive_path: Path):
            nonlocal calls
            if archive_path == zst:
                calls += 1
            return orig(archive_path)

        restored = self.dir / "single-restored"
        with patch.object(nightly, "_open_tar_stream", side_effect=counting_open):
            nightly.unpack(zst, restored)
        self.assertEqual(calls, 1, "expected .tar.zst unpack to decompress in a single pass")
        self.assertEqual(tree_digest(restored), tree_digest(self.prod1))

        # Truncated plain .tar must still be rejected by seek-skip prescan
        raw_tar = self.dir / "plain.tar"
        delta_mod.write_deterministic_tar(self.prod1, raw_tar)
        raw_bytes = raw_tar.read_bytes()
        truncated = self.dir / "truncated.tar"
        truncated.write_bytes(raw_bytes[: len(raw_bytes) // 2])
        with self.assertRaisesRegex(nightly.reuse.Miss, "ends inside a member"):
            nightly.prescan(truncated)

    def test_rc_arm64_reuse_restores_zstd_patch_handoff(self) -> None:
        import zipfile
        from unittest.mock import patch
        import nightly_arm64_product_reuse as rc_reuse

        builder_cache = self.dir / "builder-cache"
        rc_cache = self.dir / "rc-cache"
        archive1 = self.dir / "rc-h1" / self.pb.ARCHIVE_NAME
        with patch.dict(os.environ, self._env("4001", self.SOURCE_1, builder_cache)):
            manifest1 = self.pb.pack_handoff(self.prod1, archive1)
        archive2 = self.dir / "rc-h2" / self.pb.ARCHIVE_NAME
        with patch.dict(os.environ, self._env("4002", self.SOURCE_2, builder_cache, NIGHTLY_PREBUILD_BASIS_TRUST_LOCAL="1")):
            manifest2 = self.pb.pack_handoff(self.prod2, archive2)
        self.assertEqual(manifest2["format"], self.pb.HANDOFF_FORMAT_ZSTD_PATCH)

        bundle = self.dir / "bundle2.zip"
        with zipfile.ZipFile(bundle, "w") as zf:
            zf.write(archive2, self.pb.ARCHIVE_NAME)
            zf.write(archive2.parent / self.pb.MANIFEST_NAME, self.pb.MANIFEST_NAME)

        rc_manifest = {
            "run_id": 4002,
            "run_attempt": 1,
            "source_sha": self.SOURCE_2,
            "archive_name": self.pb.ARCHIVE_NAME,
            "archive_bytes": manifest2["bytes"],
            "archive_sha256": manifest2["sha256"],
            "producer_job": self.pb.BUILD_JOB,
        }
        rc_products = self.dir / "rc-products"
        rc_env = self._env("4002", self.SOURCE_2, rc_cache)
        with (
            patch.object(rc_reuse, "_fetch_basis_via_api", return_value=archive1) as fetch_api,
            patch.object(rc_reuse.merger, "lipo_archs", return_value=["arm64"]),
        ):
            res = rc_reuse.restore(
                bundle, rc_manifest, self.dir / "rc-out", rc_products, rc_env,
                handoff=manifest2, api=object(),
            )
        fetch_api.assert_called_once()
        self.assertEqual(res["hit"], "true")
        self.assertEqual(tree_digest(rc_products), tree_digest(self.prod2))




def _run_one_parallel_case(item):
    cls_name, method_name = item
    case = globals()[cls_name](method_name)
    result = unittest.TestResult()
    case.run(result)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _maybe_run_parallel() -> None:
    import concurrent.futures as _cf
    import multiprocessing as _mp
    import os as _os
    import sys as _sys
    import threading as _th
    import time as _time

    if (
        len(_sys.argv) != 1
        or _os.environ.get("CMUX_TEST_ZSTD_BUNDLE_DELTA_SERIAL") == "1"
        or _th.active_count() != 1
        or _mp.current_process().daemon
        or not hasattr(_os, "fork")
    ):
        return
    loader = unittest.defaultTestLoader
    work = []
    for name, obj in list(globals().items()):
        if isinstance(obj, type) and issubclass(obj, unittest.TestCase) and obj is not unittest.TestCase:
            if obj.__module__ != __name__:
                continue
            for method in loader.getTestCaseNames(obj):
                work.append((name, method))
    workers = min(_os.cpu_count() or 1, 8, len(work))
    if workers <= 1 or len(work) < 4:
        return
    started = _time.monotonic()
    total_run = 0
    all_failures = []
    all_errors = []
    total_skipped = total_xfail = total_xpass = 0
    ctx = _mp.get_context("fork")
    with _cf.ProcessPoolExecutor(max_workers=workers, mp_context=ctx) as pool:
        for ran, fails, errs, sk, xf, xp in pool.map(_run_one_parallel_case, work):
            total_run += ran
            all_failures.extend(fails)
            all_errors.extend(errs)
            total_skipped += sk
            total_xfail += xf
            total_xpass += xp
    elapsed = _time.monotonic() - started
    out = _sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\nERROR: " + desc + "\n" + "-" * 70 + "\n")
        out.write(err + ("" if err.endswith("\n") else "\n"))
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\nFAIL: " + desc + "\n" + "-" * 70 + "\n")
        out.write(err + ("" if err.endswith("\n") else "\n"))
    out.write("-" * 70 + "\n")
    out.write(f"Ran {total_run} test{'' if total_run == 1 else 's'} in {elapsed:.3f}s\n\n")
    infos = []
    ok = not all_failures and not all_errors and not total_xpass
    out.write("OK" if ok else "FAILED")
    if all_failures:
        infos.append(f"failures={len(all_failures)}")
    if all_errors:
        infos.append(f"errors={len(all_errors)}")
    if total_skipped:
        infos.append(f"skipped={total_skipped}")
    if total_xfail:
        infos.append(f"expected failures={total_xfail}")
    if total_xpass:
        infos.append(f"unexpected successes={total_xpass}")
    if infos:
        out.write(f" ({', '.join(infos)})")
    out.write("\n")
    out.flush()
    _sys.exit(0 if ok else 1)


if __name__ == "__main__":
    _maybe_run_parallel()
    unittest.main()
