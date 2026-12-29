#!/usr/bin/env python3
"""Shared per-host cargo registry restores in r2-cache.sh merge non-destructively without touching live files."""
from __future__ import annotations

import http.server
import os
import socketserver
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
R2_CACHE = ROOT / "scripts/ci/r2-cache.sh"


class _QuietHandler(http.server.SimpleHTTPRequestHandler):
    def log_message(self, format: str, *args) -> None:  # noqa: A002
        pass


class SharedRegistryMergeRestoreTest(unittest.TestCase):
    def test_shared_registry_restore_preserves_existing_files_and_mtimes_and_skips_repeat(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            t = Path(tmp)
            www = t / "www"
            obj_dir = www / "v1/Linux-X64/objects"
            obj_dir.mkdir(parents=True)

            # Build a .tar.gz archive containing an existing file (different content) and a new crate file.
            src_pack = t / "pack"
            (src_pack / "src/crate-a").mkdir(parents=True)
            (src_pack / "src/crate-b").mkdir(parents=True)
            (src_pack / "src/crate-a/lib.rs").write_text("from-archive\n", encoding="utf-8")
            (src_pack / "src/crate-b/lib.rs").write_text("new-crate\n", encoding="utf-8")
            archive = obj_dir / "reg-key-1.tar.gz"
            with tarfile.open(archive, "w:gz") as tf:
                for item in src_pack.iterdir():
                    tf.add(item, arcname=item.name)

            # Pre-populate the shared registry dir with crate-a (simulating a concurrent sibling cargo build).
            reg_dir = t / "cmux-clippy-seed-cargo-home/registry"
            live_file = reg_dir / "src/crate-a/lib.rs"
            live_file.parent.mkdir(parents=True)
            live_file.write_text("live-in-use\n", encoding="utf-8")
            fixed_mtime = 1700000000
            os.utime(live_file, (fixed_mtime, fixed_mtime))
            live_inode = live_file.stat().st_ino

            # Serve the archive over local HTTP.
            def handler(*args, **kwargs):
                return _QuietHandler(*args, directory=str(www), **kwargs)

            with socketserver.TCPServer(("127.0.0.1", 0), handler) as httpd:
                port = httpd.server_address[1]
                thread = threading.Thread(
                    target=httpd.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True
                )
                thread.start()
                try:
                    env = dict(
                        os.environ,
                        CI_CACHE_R2_PUBLIC_URL=f"http://127.0.0.1:{port}",
                        CI_CACHE_R2_NAMESPACE="Linux-X64",
                    )
                    r1 = subprocess.run(
                        ["bash", str(R2_CACHE), "restore", str(reg_dir), "reg-key-1"],
                        env=env,
                        capture_output=True,
                        text=True,
                        check=True,
                    )
                    self.assertIn("r2-cache: restored reg-key-1", r1.stdout)
                    # Existing live file was NOT deleted, NOT overwritten, and its inode & mtime did NOT change!
                    self.assertEqual(live_file.read_text(encoding="utf-8"), "live-in-use\n")
                    self.assertEqual(live_file.stat().st_ino, live_inode)
                    self.assertEqual(int(live_file.stat().st_mtime), fixed_mtime)
                    # Missing crate-b WAS added!
                    self.assertEqual((reg_dir / "src/crate-b/lib.rs").read_text(encoding="utf-8"), "new-crate\n")

                    # Repeat restore for the same key skips download/unpack cleanly.
                    r2 = subprocess.run(
                        ["bash", str(R2_CACHE), "restore", str(reg_dir), "reg-key-1"],
                        env=env,
                        capture_output=True,
                        text=True,
                        check=True,
                    )
                    self.assertIn("shared registry already holds reg-key-1; skipped", r2.stdout)
                finally:
                    httpd.shutdown()

    def test_shared_registry_parallel_merge_preserves_symlinks_and_existing_inodes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            t = Path(tmp)
            www = t / "www"
            obj_dir = www / "v1/Linux-X64/objects"
            obj_dir.mkdir(parents=True)

            # Build a multi-crate archive matching real Cargo registry nesting (src/idx/<crate>/...)
            # so depth-2 sharding fans across worker threads, including symlinks.
            src_pack = t / "pack"
            for i in range(10):
                cdir = src_pack / "src/idx" / f"crate-{i:02d}"
                cdir.mkdir(parents=True)
                (cdir / "lib.rs").write_text(f"pub const N: usize = {i};\n", encoding="utf-8")
                os.symlink("lib.rs", cdir / "alias.rs")
            archive = obj_dir / "reg-par-1.tar.gz"
            with tarfile.open(archive, "w:gz") as tf:
                for item in src_pack.iterdir():
                    tf.add(item, arcname=item.name)

            reg_dir = t / "cmux-ios-ffi-cargo-home/registry"
            live_file = reg_dir / "src/idx/crate-00/lib.rs"
            live_file.parent.mkdir(parents=True)
            live_file.write_text("live-untouched\n", encoding="utf-8")
            os.symlink("custom.rs", live_file.parent / "alias.rs")
            fixed_mtime = 1700000123
            os.utime(live_file, (fixed_mtime, fixed_mtime))
            live_inode = live_file.stat().st_ino

            def handler(*args, **kwargs):
                return _QuietHandler(*args, directory=str(www), **kwargs)

            with socketserver.TCPServer(("127.0.0.1", 0), handler) as httpd:
                port = httpd.server_address[1]
                thread = threading.Thread(
                    target=httpd.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True
                )
                thread.start()
                try:
                    env = dict(
                        os.environ,
                        CI_CACHE_R2_PUBLIC_URL=f"http://127.0.0.1:{port}",
                        CI_CACHE_R2_NAMESPACE="Linux-X64",
                    )
                    res = subprocess.run(
                        ["bash", str(R2_CACHE), "restore", str(reg_dir), "reg-par-1"],
                        env=env,
                        capture_output=True,
                        text=True,
                        check=True,
                    )
                    self.assertIn("r2-cache: restored reg-par-1", res.stdout)
                    # Existing file and symlink preserved untouched.
                    self.assertEqual(live_file.read_text(encoding="utf-8"), "live-untouched\n")
                    self.assertEqual(live_file.stat().st_ino, live_inode)
                    self.assertEqual(int(live_file.stat().st_mtime), fixed_mtime)
                    self.assertEqual(os.readlink(live_file.parent / "alias.rs"), "custom.rs")
                    # All 9 missing crates and their symlinks materialized cleanly.
                    for i in range(1, 10):
                        cdir = reg_dir / "src/idx" / f"crate-{i:02d}"
                        self.assertEqual((cdir / "lib.rs").read_text(encoding="utf-8"), f"pub const N: usize = {i};\n")
                        self.assertTrue((cdir / "alias.rs").is_symlink())
                        self.assertEqual(os.readlink(cdir / "alias.rs"), "lib.rs")
                finally:
                    httpd.shutdown()


def _run_pool_case(item: tuple[str, str]) -> tuple[str, str, int, list[tuple[str, str]], list[tuple[str, str]], list[tuple[str, str]]]:
    cls_name, method_name = item
    cls = globals()[cls_name]
    result = unittest.TestResult()
    cls(method_name).run(result)
    return (
        cls_name,
        method_name,
        result.testsRun,
        [(str(t), tb) for t, tb in result.failures],
        [(str(t), tb) for t, tb in result.errors],
        [(str(t), r) for t, r in result.skipped],
    )


def _run_parallel_main() -> bool:
    import multiprocessing as mp  # noqa: PLC0415
    if (
        len(sys.argv) > 1
        or os.environ.get("TEST_R2_CACHE_SHARED_REGISTRY_MERGE_SERIAL") == "1"
        or sys.platform == "win32"
        or "fork" not in mp.get_all_start_methods()
    ):
        return False
    loader = unittest.defaultTestLoader
    items = [(SharedRegistryMergeRestoreTest.__name__, m) for m in loader.getTestCaseNames(SharedRegistryMergeRestoreTest)]
    workers = min(len(items), os.cpu_count() or 1, 2)
    if workers <= 1:
        return False
    t0 = time.monotonic()
    ctx = mp.get_context("fork")
    with ctx.Pool(processes=workers) as pool:
        rows = list(pool.imap_unordered(_run_pool_case, items, chunksize=1))
    dt = time.monotonic() - t0
    total = sum(r[2] for r in rows)
    fails = [f for r in rows for f in r[3]]
    errs = [e for r in rows for e in r[4]]
    skips = [s for r in rows for s in r[5]]
    for label, tb in fails + errs:
        sys.stderr.write(f"FAIL/ERROR: {label}\n{tb}\n")
    sys.stderr.write(f"Ran {total} tests in {dt:.3f}s\n\n")
    if fails or errs:
        sys.stderr.write(f"FAILED (failures={len(fails)}, errors={len(errs)})\n")
        sys.exit(1)
    suffix = f" (skipped={len(skips)})" if skips else ""
    sys.stderr.write(f"OK{suffix}\n")
    return True


if __name__ == "__main__":
    if not _run_parallel_main():
        unittest.main()
