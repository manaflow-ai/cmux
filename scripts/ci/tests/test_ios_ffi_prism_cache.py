#!/usr/bin/env python3
"""Unit + real prism-artifact/prismd integration tests for ios_ffi_prism_cache."""
from __future__ import annotations

import hashlib
import http.server
import json
import os
from pathlib import Path
import shutil
import socketserver
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock

CI_DIR = Path(__file__).resolve().parents[1]
if str(CI_DIR) not in sys.path:
    sys.path.insert(0, str(CI_DIR))

import ios_ffi_cache as ffi  # noqa: E402
import ios_ffi_prism_cache as cache  # noqa: E402


class _FakePrismACServer(socketserver.UnixStreamServer):
    allow_reuse_address = True

    def __init__(self, sock_path: str) -> None:
        self.store: dict[str, bytes] = {}
        self.gets = 0
        self.puts = 0
        super().__init__(sock_path, _FakePrismACHandler)


class _FakePrismACHandler(http.server.BaseHTTPRequestHandler):
    def log_message(self, format: str, *args: object) -> None:  # noqa: A002
        return

    def do_GET(self) -> None:  # noqa: N802
        self.server.gets += 1  # type: ignore[attr-defined]
        body = self.server.store.get(self.path)  # type: ignore[attr-defined]
        if body is None:
            self.send_response(404)
            self.end_headers()
            return
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_PUT(self) -> None:  # noqa: N802
        self.server.puts += 1  # type: ignore[attr-defined]
        length = int(self.headers.get("Content-Length", "0"))
        self.server.store[self.path] = self.rfile.read(length)  # type: ignore[attr-defined]
        self.send_response(200)
        self.end_headers()


def _make_valid_ffi_entry(entry: Path, key: str, payload_bytes: bytes = b"xcframework-staticlib" * 1024) -> None:
    xcf = entry / "payload" / ffi.XCFRAMEWORK / "ios-arm64"
    xcf.mkdir(parents=True, exist_ok=True)
    (xcf / "libcmux_mobile_ffi.a").write_bytes(payload_bytes)
    swift_dir = entry / "payload" / ffi.SWIFT
    swift_dir.mkdir(parents=True, exist_ok=True)
    (swift_dir / "cmux_mobile_ffi.swift").write_text("public func hello() {}\n", encoding="utf-8")
    manifest = {
        "schema": ffi.SCHEMA,
        "key": key,
        "inputs": {},
        "landed": True,
        "trusted": None,
        "files": ffi.listing(entry / "payload"),
        "created_at": int(time.time()),
    }
    (entry / "manifest.json").write_text(json.dumps(manifest, indent=1, sort_keys=True) + "\n", encoding="utf-8")


class IosFfiPrismCacheTests(unittest.TestCase):
    def test_yield_if_set_disable_and_inactive_guard(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            sock = Path(td) / "prismd.sock"
            srv = _FakePrismACServer(str(sock))
            t = threading.Thread(target=srv.serve_forever, daemon=True, kwargs={"poll_interval": 0.01})
            t.start()
            try:
                self.assertEqual(cache.resolve_prismd_socket({"PRISM_DAEMON_SOCKET": ""}), "")
                self.assertEqual(cache.resolve_prismd_socket({"PRISM_DAEMON_SOCKET": str(sock)}), str(sock))
                self.assertEqual(
                    cache.resolve_prismd_socket({"PRISM_DAEMON_SOCKET": str(sock), "CMUX_IOS_FFI_NO_PRISM_CACHE": "1"}),
                    "",
                )
                self.assertEqual(cache.resolve_artifact_store(sock_path="", env={"HOME": td}), "")
            finally:
                srv.shutdown()
                srv.server_close()

    def test_real_prism_artifact_and_ios_ffi_restore_integration(self) -> None:
        art_bin = shutil.which("prism-artifact") or "/opt/cmux/prism/prism-artifact"
        prismd = shutil.which("prismd") or "/opt/cmux/prism/prismd"
        if not (os.path.isfile(art_bin) and os.path.isfile(prismd)):
            self.skipTest("prism-artifact or prismd not installed")
        with tempfile.TemporaryDirectory() as td:
            tdp = Path(td)
            cas = tdp / "cas"
            ac = tdp / "ac"
            sock = tdp / "prismd.sock"
            cas.mkdir()
            ac.mkdir()
            proc = subprocess.Popen(
                [prismd, "serve", str(cas), "--read-only", "--socket", str(sock), "--ac-cache-dir", str(ac), "--ac-cache-mb", "16"],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            try:
                for _ in range(100):
                    if sock.exists():
                        break
                    time.sleep(0.02)
                self.assertTrue(sock.exists(), "prismd socket did not start")

                key = hashlib.sha256(b"ios-ffi-test-key-v1").hexdigest()
                src_entry = tdp / "src-cache" / key
                _make_valid_ffi_entry(src_entry, key)

                prism_store = tdp / "prism-store"
                env = {
                    "PRISM_ARTIFACT_BIN": art_bin,
                    "PRISM_DAEMON_SOCKET": str(sock),
                    "CMUX_IOS_FFI_PRISM_STORE": str(prism_store),
                }

                # 1. Cold store
                s1 = cache.store_entry(ffi_key=key, src_entry=src_entry, env=env)
                self.assertTrue(s1["stored"], s1)
                self.assertTrue(s1["ac_written"], s1)
                self.assertFalse(s1["early_cutoff"])

                # 2. Repeat store hits output-digest early cutoff
                s2 = cache.store_entry(ffi_key=key, src_entry=src_entry, env=env)
                self.assertTrue(s2["stored"], s2)
                self.assertTrue(s2["early_cutoff"], s2)

                # 3. ios_ffi_cache.restore() on a fresh worker cache hits prism-cas and installs verified outputs!
                worker_cache = tdp / "worker-cache"
                checkout_root = tdp / "checkout"
                checkout_root.mkdir()
                full_env = dict(env, CMUX_CI_CACHE_DIR=str(worker_cache), CMUX_IOS_FFI_NO_REMOTE="1")
                with mock.patch.dict(os.environ, full_env, clear=False):
                    rc = ffi.restore(checkout_root, key)
                self.assertEqual(rc, 0)
                self.assertTrue((checkout_root / ffi.XCFRAMEWORK / "ios-arm64" / "libcmux_mobile_ffi.a").is_file())
                self.assertTrue((checkout_root / ffi.SWIFT / "cmux_mobile_ffi.swift").is_file())

                # 4. Repeat restore_entry into populated worker cache hits Buck2 zero-copy early cutoff
                dest_entry = worker_cache / "ios-ffi" / key
                r_cut = cache.restore_entry(ffi_key=key, dest_entry=dest_entry, env=env)
                self.assertTrue(r_cut["hit"], r_cut)
                self.assertTrue(r_cut["early_cutoff"], r_cut)
                self.assertEqual(r_cut["bytes_restored"], 0)
            finally:
                proc.terminate()
                try:
                    proc.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    proc.kill()


if __name__ == "__main__":
    unittest.main()
