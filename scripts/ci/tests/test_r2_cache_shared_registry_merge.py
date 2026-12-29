#!/usr/bin/env python3
"""Shared per-host cargo registry restores in r2-cache.sh merge non-destructively without touching live files."""
from __future__ import annotations

import http.server
import os
import socketserver
import subprocess
import tarfile
import tempfile
import threading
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


if __name__ == "__main__":
    unittest.main()
