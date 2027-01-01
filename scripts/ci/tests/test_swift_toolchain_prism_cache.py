#!/usr/bin/env python3
"""Hermetic + real-binary tests for scripts/ci/swift_toolchain_prism_cache.py."""
from __future__ import annotations

import hashlib
import http.server
import io
import json
import os
from pathlib import Path
import socketserver
import subprocess
import sys
import tarfile
import tempfile
import threading
import unittest

CI_DIR = Path(__file__).resolve().parents[1]
if str(CI_DIR) not in sys.path:
    sys.path.insert(0, str(CI_DIR))

import swift_toolchain_prism_cache as cache  # noqa: E402


class _FakePrismdServer(socketserver.UnixStreamServer):
    allow_reuse_address = True

    def __init__(self, sock_path: str) -> None:
        self.ac_store: dict[str, bytes] = {}
        self.requests: list[tuple[str, str]] = []
        super().__init__(sock_path, _FakePrismdHandler)


class _FakePrismdHandler(http.server.BaseHTTPRequestHandler):
    def log_message(self, fmt: str, *args: object) -> None:
        pass

    def do_GET(self) -> None:
        self.server.requests.append(("GET", self.path))  # type: ignore[attr-defined]
        body = self.server.ac_store.get(self.path)  # type: ignore[attr-defined]
        if body is None:
            self.send_response(404)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_PUT(self) -> None:
        self.server.requests.append(("PUT", self.path))  # type: ignore[attr-defined]
        length = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(length)
        self.server.ac_store[self.path] = body  # type: ignore[attr-defined]
        self.send_response(200)
        self.send_header("Content-Length", "0")
        self.end_headers()


class SwiftToolchainPrismCacheTest(unittest.TestCase):
    VERSION = "6.2.4"
    ARCH = "x86_64"

    def test_rule0_kill_switches_and_store_scoping(self) -> None:
        self.assertEqual(cache.resolve_prismd_socket({"PRISM_DAEMON_SOCKET": ""}), "")
        self.assertEqual(cache.resolve_prism_artifact_bin({"PRISM_ARTIFACT_BIN": ""}), "")
        self.assertTrue(cache.is_cache_disabled({"CMUX_PRISMD_DISABLE": "1"}))
        self.assertTrue(cache.is_cache_disabled({"CMUX_PRISM_DAEMON": "off"}))
        self.assertTrue(cache.is_cache_disabled({"CMUX_SWIFT_NO_PRISM_CACHE": "1"}))
        self.assertFalse(cache.is_cache_disabled({}))
        self.assertEqual(
            cache.resolve_artifact_store(env={"RUNNER_TOOL_CACHE": "/tmp/tc"}),
            "/tmp/tc/prism-artifacts",
        )
        self.assertEqual(
            cache.resolve_artifact_store(env={"CMUX_SWIFT_PRISM_STORE": "/tmp/swift-cas"}),
            "/tmp/swift-cas",
        )

    def test_real_prism_roundtrip_early_cutoff_tamper_and_cli(self) -> None:
        prism_bin = cache.resolve_prism_artifact_bin(os.environ)
        if not prism_bin:
            self.skipTest("prism-artifact binary not installed on host")

        buf = io.BytesIO()
        fake_swift = b"#!/bin/sh\necho 'Swift version 6.2.4 (swift-6.2.4-RELEASE)'\n" + b"#X" * 32768
        with tarfile.open(fileobj=buf, mode="w:gz", compresslevel=1) as tf:
            info = tarfile.TarInfo(name="swift-6.2.4-RELEASE-ubuntu24.04/usr/bin/swift")
            info.size = len(fake_swift)
            info.mode = 0o755
            tf.addfile(info, io.BytesIO(fake_swift))
        tar_bytes = buf.getvalue()
        tar_sha = hashlib.sha256(tar_bytes).hexdigest()

        with tempfile.TemporaryDirectory() as td:
            p = Path(td)
            sock_path = str(p / "prismd.sock")
            srv = _FakePrismdServer(sock_path)
            t = threading.Thread(target=srv.serve_forever, daemon=True, kwargs={"poll_interval": 0.01})
            t.start()
            try:
                env = {
                    "PRISM_ARTIFACT_BIN": prism_bin,
                    "PRISM_DAEMON_SOCKET": sock_path,
                    "CMUX_SWIFT_PRISM_STORE": str(p / "cas"),
                }
                src = p / "swift.tgz"
                src.write_bytes(tar_bytes)

                # 1. Cold store + L1 AC write
                st = cache.store_swift(
                    version=self.VERSION, arch=self.ARCH, pinned_sha256=tar_sha, archive_path=src, env=env
                )
                self.assertTrue(st["stored"] and st["ac_written"], st)

                # 2. Warm restore via prismd_ac+cas
                dest = p / "dest" / "swift.tgz"
                r1 = cache.restore_swift(
                    version=self.VERSION, arch=self.ARCH, pinned_sha256=tar_sha, dest_archive=dest, env=env
                )
                self.assertTrue(r1["hit"] and not r1["early_cutoff"], r1)
                self.assertEqual(r1["source"], "prismd_ac+cas")
                self.assertEqual(dest.read_bytes(), tar_bytes)

                # 3. Buck2 zero-copy early cutoff preserves inode + mtime
                st_before = dest.stat()
                r2 = cache.restore_swift(
                    version=self.VERSION, arch=self.ARCH, pinned_sha256=tar_sha, dest_archive=dest, env=env
                )
                st_after = dest.stat()
                self.assertTrue(r2["hit"] and r2["early_cutoff"], r2)
                self.assertEqual(r2["source"], "early_cutoff")
                self.assertEqual(r2["bytes_restored"], 0)
                self.assertEqual(st_before.st_ino, st_after.st_ino)
                self.assertEqual(st_before.st_mtime_ns, st_after.st_mtime_ns)

                # 4. CLI restore smoke test
                cli_dest = p / "cli" / "swift.tgz"
                proc = subprocess.run(
                    [
                        sys.executable, "-I", str(CI_DIR / "swift_toolchain_prism_cache.py"),
                        "restore", "--version", self.VERSION, "--arch", self.ARCH,
                        "--sha256", tar_sha, "--dest", str(cli_dest),
                    ],
                    env={**os.environ, **env},
                    capture_output=True, text=True, check=False,
                )
                self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
                self.assertEqual(cli_dest.read_bytes(), tar_bytes)

                # 5. Tampered AC receipt digest fails closed
                ac_path = f"/v1/ac/{cache.PRISM_AC_SCOPE}/{cache.ac_digest_for(self.VERSION, self.ARCH, tar_sha)}"
                receipt = json.loads(srv.ac_store[ac_path].decode("utf-8"))
                receipt["content_digest"] = "0" * 64
                srv.ac_store[ac_path] = json.dumps(receipt).encode("utf-8")
                bad_dest = p / "bad" / "swift.tgz"
                r_bad = cache.restore_swift(
                    version=self.VERSION, arch=self.ARCH, pinned_sha256=tar_sha, dest_archive=bad_dest, env=env
                )
                self.assertFalse(r_bad["hit"])
                self.assertEqual(r_bad["reason"], "ac_digest_mismatch")
                self.assertFalse(bad_dest.exists())
            finally:
                srv.shutdown()
                srv.server_close()
                t.join(timeout=2)


if __name__ == "__main__":
    unittest.main()
