#!/usr/bin/env python3
"""Hermetic + real-binary tests for scripts/ci/actionlint_prism_cache.py and install-actionlint.sh."""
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

import actionlint_prism_cache as cache  # noqa: E402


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


def _make_actionlint_tarball(size_bytes: int = 16384) -> tuple[bytes, str]:
    buf = io.BytesIO()
    payload = b"#!/bin/sh\necho actionlint-ok\n#" + b"A" * size_bytes
    with tarfile.open(fileobj=buf, mode="w:gz") as tf:
        info = tarfile.TarInfo(name="actionlint")
        info.size = len(payload)
        info.mode = 0o755
        tf.addfile(info, io.BytesIO(payload))
    data = buf.getvalue()
    return data, hashlib.sha256(data).hexdigest()


class ActionlintPrismCacheTest(unittest.TestCase):
    VERSION = "1.7.7-manaflow.1"

    def test_rule0_kill_switches_and_store_scoping(self) -> None:
        self.assertEqual(cache.resolve_prismd_socket({"PRISM_DAEMON_SOCKET": ""}), "")
        self.assertEqual(cache.resolve_prism_artifact_bin({"PRISM_ARTIFACT_BIN": ""}), "")
        self.assertTrue(cache.is_cache_disabled({"CMUX_PRISMD_DISABLE": "1"}))
        self.assertTrue(cache.is_cache_disabled({"CMUX_PRISM_DAEMON": "0"}))
        self.assertTrue(cache.is_cache_disabled({"CMUX_ACTIONLINT_NO_PRISM_CACHE": "1"}))
        self.assertFalse(cache.is_cache_disabled({}))
        self.assertEqual(
            cache.resolve_artifact_store(env={"CMUX_CI_CACHE_DIR": "/tmp/ci-cache"}),
            "/tmp/ci-cache/prism-artifacts",
        )
        self.assertEqual(
            cache.resolve_artifact_store(env={"CMUX_ACTIONLINT_PRISM_STORE": "/tmp/al-cas"}),
            "/tmp/al-cas",
        )

    def test_real_prism_roundtrip_early_cutoff_tamper_and_install_script_e2e(self) -> None:
        prism_bin = cache.resolve_prism_artifact_bin(os.environ)
        if not prism_bin:
            self.skipTest("prism-artifact binary not installed on host")

        tar_bytes, tar_sha = _make_actionlint_tarball(65536)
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
                    "CMUX_ACTIONLINT_PRISM_STORE": str(p / "cas"),
                }
                src_tar = p / "src.tar.gz"
                src_tar.write_bytes(tar_bytes)

                # 1. Store + L1 AC write
                st = cache.store_actionlint(
                    version=self.VERSION,
                    pinned_sha256=tar_sha,
                    archive_path=src_tar,
                    env=env,
                )
                self.assertTrue(st["stored"] and st["ac_written"], st)

                # 2. Warm restore via prismd_ac+cas
                dest_tar = p / "dest" / "actionlint.tar.gz"
                r1 = cache.restore_actionlint(
                    version=self.VERSION,
                    pinned_sha256=tar_sha,
                    dest_archive=dest_tar,
                    env=env,
                )
                self.assertTrue(r1["hit"] and not r1["early_cutoff"], r1)
                self.assertEqual(r1["source"], "prismd_ac+cas")
                self.assertEqual(dest_tar.read_bytes(), tar_bytes)

                # 3. Buck2 zero-copy early cutoff preserves inode + mtime
                st_before = dest_tar.stat()
                r2 = cache.restore_actionlint(
                    version=self.VERSION,
                    pinned_sha256=tar_sha,
                    dest_archive=dest_tar,
                    env=env,
                )
                st_after = dest_tar.stat()
                self.assertTrue(r2["hit"] and r2["early_cutoff"], r2)
                self.assertEqual(r2["source"], "early_cutoff")
                self.assertEqual(r2["bytes_restored"], 0)
                self.assertEqual(st_before.st_ino, st_after.st_ino)
                self.assertEqual(st_before.st_mtime_ns, st_after.st_mtime_ns)

                # 4. E2E install-actionlint.sh restores from Prism CAS with ZERO curl calls!
                rtemp = p / "runner-temp"
                rtemp.mkdir()
                e2e_env = {
                    **os.environ,
                    **env,
                    "ACTIONLINT_VERSION": self.VERSION,
                    "ACTIONLINT_SHA256": tar_sha,
                    "ACTIONLINT_ASSET_ID": "123456",
                    "RUNNER_TEMP": str(rtemp),
                    "CMUX_TRANSPORT_REWRITE": "0",
                }
                proc = subprocess.run(
                    ["bash", str(CI_DIR / "install-actionlint.sh")],
                    env=e2e_env,
                    capture_output=True,
                    text=True,
                    check=False,
                )
                self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
                self.assertIn("actionlint from prism-cas", proc.stderr)
                bin_path = Path(proc.stdout.strip().splitlines()[-1])
                self.assertEqual(bin_path, rtemp / "actionlint")
                self.assertTrue(bin_path.is_file() and os.access(bin_path, os.X_OK))

                # 5. Tampered AC receipt digest fails closed
                ac_path = f"/v1/ac/{cache.PRISM_AC_SCOPE}/{cache.ac_digest_for(self.VERSION, tar_sha)}"
                receipt = json.loads(srv.ac_store[ac_path].decode("utf-8"))
                receipt["content_digest"] = "0" * 64
                srv.ac_store[ac_path] = json.dumps(receipt).encode("utf-8")
                bad_dest = p / "bad" / "actionlint.tar.gz"
                r_bad = cache.restore_actionlint(
                    version=self.VERSION,
                    pinned_sha256=tar_sha,
                    dest_archive=bad_dest,
                    env=env,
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
