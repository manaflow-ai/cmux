#!/usr/bin/env python3
"""Hermetic + real-binary tests for scripts/ci/swiftpm_binary_artifacts_prism_cache.py."""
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
import tempfile
import threading
import unittest
from unittest import mock
import zipfile

CI_DIR = Path(__file__).resolve().parents[1]
if str(CI_DIR) not in sys.path:
    sys.path.insert(0, str(CI_DIR))

import swiftpm_binary_artifacts_prism_cache as cache  # noqa: E402
import swiftpm_prefetch_binary_artifacts as prefetch  # noqa: E402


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


def _make_sample_zip(size_bytes: int = 262144) -> tuple[bytes, str]:
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", compression=zipfile.ZIP_STORED) as zf:
        zf.writestr("CCmuxAppFFI.xcframework/Info.plist", "<plist>ok</plist>")
        zf.writestr("CCmuxAppFFI.xcframework/macos-arm64/libcmux_app_ffi.dylib", b"\xce\xfa\xed\xfe" * (size_bytes // 4))
    data = buf.getvalue()
    return data, hashlib.sha256(data).hexdigest()


class SwiftpmBinaryArtifactsPrismCacheTest(unittest.TestCase):
    def test_rule0_kill_switches_and_store_scoping(self) -> None:
        self.assertEqual(cache.resolve_prismd_socket({"PRISM_DAEMON_SOCKET": ""}), "")
        self.assertEqual(cache.resolve_prism_artifact_bin({"PRISM_ARTIFACT_BIN": ""}), "")
        self.assertTrue(cache.is_cache_disabled({"CMUX_PRISMD_DISABLE": "1"}))
        self.assertTrue(cache.is_cache_disabled({"CMUX_PRISM_DAEMON": "off"}))
        self.assertTrue(cache.is_cache_disabled({"CMUX_SWIFTPM_BINARY_NO_PRISM_CACHE": "1"}))
        self.assertFalse(cache.is_cache_disabled({}))

        self.assertEqual(
            cache.resolve_artifact_store(
                explicit_store="/tmp/explicit-store",
                swiftpm_store="/tmp/swiftpm-store",
                env={"CMUX_SWIFTPM_BINARY_PRISM_STORE": "/tmp/env-store"},
            ),
            "/tmp/explicit-store",
        )
        self.assertEqual(
            cache.resolve_artifact_store(
                swiftpm_store="/tmp/swiftpm-store",
                env={"CMUX_SWIFTPM_BINARY_PRISM_STORE": "/tmp/env-store"},
            ),
            "/tmp/env-store",
        )
        self.assertEqual(
            cache.resolve_artifact_store(
                swiftpm_store="/tmp/swiftpm-store",
                env={"CMUX_CI_CACHE_DIR": "/tmp/shared-cache"},
            ),
            "/tmp/shared-cache/prism-artifacts",
        )
        self.assertEqual(
            cache.resolve_artifact_store(
                swiftpm_store="/tmp/swiftpm-store",
                env={},
            ),
            "/tmp/swiftpm-store/prism-artifacts",
        )

    def test_fail_open_and_validation_guards(self) -> None:
        payload, checksum = _make_sample_zip(4096)
        with tempfile.TemporaryDirectory() as td:
            p = Path(td)
            blob = p / "bad.zip"
            blob.write_bytes(b"wrong-bytes")
            out = cache.store_artifact(
                checksum=checksum,
                src_blob=blob,
                env={"PRISM_ARTIFACT_BIN": "", "PRISM_DAEMON_SOCKET": ""},
            )
            self.assertFalse(out["stored"])
            self.assertEqual(out["reason"], "sha256_mismatch")

            bad_cs = cache.restore_artifact(
                checksum="not-hex",
                dest_blob=p / "out.zip",
                env={},
            )
            self.assertFalse(bad_cs["hit"])
            self.assertEqual(bad_cs["reason"], "disabled")

            good_blob = p / "good.zip"
            good_blob.write_bytes(payload)
            no_bin = cache.store_artifact(
                checksum=checksum,
                src_blob=good_blob,
                env={"PRISM_ARTIFACT_BIN": "", "PRISM_DAEMON_SOCKET": ""},
            )
            self.assertFalse(no_bin["stored"])
            self.assertEqual(no_bin["reason"], "no_prism_artifact")

    def test_real_prism_roundtrip_early_cutoff_tamper_and_prefetch_integration(self) -> None:
        prism_bin = cache.resolve_prism_artifact_bin(os.environ)
        if not prism_bin:
            self.skipTest("prism-artifact binary not installed on host")

        payload, checksum = _make_sample_zip(512 * 1024)
        with tempfile.TemporaryDirectory() as td:
            p = Path(td)
            sock_path = str(p / "prismd.sock")
            srv = _FakePrismdServer(sock_path)
            t = threading.Thread(target=srv.serve_forever, daemon=True, kwargs={"poll_interval": 0.01})
            t.start()
            try:
                prism_store = str(p / "prism-cas")
                env = {
                    "PRISM_ARTIFACT_BIN": prism_bin,
                    "PRISM_DAEMON_SOCKET": sock_path,
                    "CMUX_SWIFTPM_BINARY_PRISM_STORE": prism_store,
                }
                src_zip = p / "src.zip"
                src_zip.write_bytes(payload)

                # 1. Cold store + L1 AC write
                st = cache.store_artifact(checksum=checksum, src_blob=src_zip, env=env)
                self.assertTrue(st["stored"], st)
                self.assertTrue(st["ac_written"], st)
                self.assertEqual(st["artifact_key"], f"swiftpm-bin-{checksum}")

                # 2. Warm restore via prismd_ac+cas
                dest_zip = p / "restored" / f"{checksum}.zip"
                res = cache.restore_artifact(checksum=checksum, dest_blob=dest_zip, env=env)
                self.assertTrue(res["hit"], res)
                self.assertFalse(res["early_cutoff"])
                self.assertEqual(res["source"], "prismd_ac+cas")
                self.assertEqual(dest_zip.read_bytes(), payload)

                # 3. Buck2 zero-copy early cutoff preserves inode + mtime
                st_before = dest_zip.stat()
                res_ec = cache.restore_artifact(checksum=checksum, dest_blob=dest_zip, env=env)
                st_after = dest_zip.stat()
                self.assertTrue(res_ec["hit"], res_ec)
                self.assertTrue(res_ec["early_cutoff"])
                self.assertEqual(res_ec["source"], "early_cutoff")
                self.assertEqual(res_ec["bytes_restored"], 0)
                self.assertEqual(st_before.st_ino, st_after.st_ino)
                self.assertEqual(st_before.st_mtime_ns, st_after.st_mtime_ns)

                # 4. CAS-key fallback when prismd socket is disabled
                dest_no_ac = p / "restored-no-ac" / f"{checksum}.zip"
                env_no_ac = dict(env, PRISM_DAEMON_SOCKET="")
                res_cas = cache.restore_artifact(checksum=checksum, dest_blob=dest_no_ac, env=env_no_ac)
                self.assertTrue(res_cas["hit"], res_cas)
                self.assertEqual(res_cas["source"], "cas_key")
                self.assertEqual(dest_no_ac.read_bytes(), payload)

                # 5. Tampered AC receipt digest fails closed
                ac_path = f"/v1/ac/{cache.PRISM_AC_SCOPE}/{cache.ac_digest_for(checksum)}"
                receipt = json.loads(srv.ac_store[ac_path].decode("utf-8"))
                receipt["content_digest"] = "0" * 64
                srv.ac_store[ac_path] = json.dumps(receipt).encode("utf-8")
                dest_tampered = p / "tampered" / f"{checksum}.zip"
                res_tampered = cache.restore_artifact(checksum=checksum, dest_blob=dest_tampered, env=env)
                self.assertFalse(res_tampered["hit"])
                self.assertEqual(res_tampered["reason"], "ac_digest_mismatch")
                self.assertFalse(dest_tampered.exists())

                # Restore clean receipt for integration tests
                st2 = cache.store_artifact(checksum=checksum, src_blob=src_zip, env=env)
                self.assertTrue(st2["stored"] and st2["ac_written"])

                # 6. End-to-end stored_artifact() integration: cold store hits Prism CAS without calling download()
                fresh_swiftpm_store = p / "fresh-swiftpm-store"
                downloads: list[str] = []

                def _fail_if_downloaded(url: str, partial: Path) -> None:
                    downloads.append(url)
                    partial.write_bytes(payload)

                with mock.patch.dict(os.environ, env, clear=False):
                    blob = prefetch.stored_artifact(
                        "https://github.com/manaflow-ai/cmux/releases/download/tag/CCmuxAppFFI.xcframework.zip",
                        checksum,
                        fresh_swiftpm_store,
                        download=_fail_if_downloaded,
                        use_prism=True,
                    )
                self.assertEqual(downloads, [])
                self.assertEqual(blob.read_bytes(), payload)
                self.assertTrue(prefetch._verified_stat_path(blob).is_file())

                # 7. install_built_zip() warms Prism CAS for another fresh store
                payload2, checksum2 = _make_sample_zip(64 * 1024)
                built_zip = p / "built-ffi.zip"
                built_zip.write_bytes(payload2)
                store_a = p / "store-a"
                cache_a = p / "cache-a"
                store_b = p / "store-b"
                with mock.patch.dict(os.environ, env, clear=False):
                    prefetch.install_built_zip(
                        "https://example.invalid/CCmuxAppFFI.xcframework.zip",
                        built_zip,
                        checksum2,
                        cache_a,
                        store=store_a,
                    )
                    downloads2: list[str] = []
                    blob_b = prefetch.stored_artifact(
                        "https://example.invalid/CCmuxAppFFI.xcframework.zip",
                        checksum2,
                        store_b,
                        download=lambda u, d: downloads2.append(u),
                        use_prism=True,
                    )
                self.assertEqual(downloads2, [])
                self.assertEqual(blob_b.read_bytes(), payload2)

                # 8. CLI key / restore smoke test
                cli_dest = p / "cli-out" / f"{checksum}.zip"
                proc = subprocess.run(
                    [
                        sys.executable,
                        "-I",
                        str(CI_DIR / "swiftpm_binary_artifacts_prism_cache.py"),
                        "restore",
                        "--checksum",
                        checksum,
                        "--dest",
                        str(cli_dest),
                    ],
                    env={**os.environ, **env},
                    capture_output=True,
                    text=True,
                    check=False,
                )
                self.assertEqual(proc.returncode, 0, proc.stderr)
                cli_out = json.loads(proc.stdout)
                self.assertTrue(cli_out["hit"])
                self.assertEqual(cli_dest.read_bytes(), payload)
            finally:
                srv.shutdown()
                srv.server_close()
                t.join(timeout=2)


if __name__ == "__main__":
    unittest.main()
