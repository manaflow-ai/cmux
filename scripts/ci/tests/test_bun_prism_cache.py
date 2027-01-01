#!/usr/bin/env python3
"""Hermetic + real-binary tests for scripts/ci/bun_prism_cache.py and scripts/ci/ensure-bun.sh."""
from __future__ import annotations

import hashlib
import http.server
import io
import json
import os
from pathlib import Path
import platform
import socketserver
import stat
import subprocess
import sys
import tempfile
import threading
import unittest
import zipfile

CI_DIR = Path(__file__).resolve().parents[1]
if str(CI_DIR) not in sys.path:
    sys.path.insert(0, str(CI_DIR))

import bun_prism_cache as cache  # noqa: E402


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


class _FakeBunDistServer(socketserver.TCPServer):
    allow_reuse_address = True

    def __init__(self, files: dict[str, bytes]) -> None:
        self.files = files
        self.hits: list[str] = []
        super().__init__(("127.0.0.1", 0), _FakeBunDistHandler)


class _FakeBunDistHandler(http.server.BaseHTTPRequestHandler):
    def log_message(self, fmt: str, *args: object) -> None:
        pass

    def do_GET(self) -> None:
        self.server.hits.append(self.path)  # type: ignore[attr-defined]
        data = self.server.files.get(self.path)  # type: ignore[attr-defined]
        if data is None:
            self.send_response(404)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        self.send_response(200)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


def _host_bun_coords() -> tuple[str, str]:
    os_name = "darwin" if platform.system() == "Darwin" else "linux"
    mach = platform.machine()
    arch = "aarch64" if mach in ("arm64", "aarch64") else "x64"
    return os_name, arch


class BunPrismCacheTest(unittest.TestCase):
    VERSION = "1.99.99"

    def test_rule0_kill_switches_and_store_scoping(self) -> None:
        self.assertEqual(cache.resolve_prismd_socket({"PRISM_DAEMON_SOCKET": ""}), "")
        self.assertEqual(cache.resolve_prism_artifact_bin({"PRISM_ARTIFACT_BIN": ""}), "")
        self.assertTrue(cache.is_cache_disabled({"CMUX_PRISMD_DISABLE": "1"}))
        self.assertTrue(cache.is_cache_disabled({"CMUX_PRISM_DAEMON": "false"}))
        self.assertTrue(cache.is_cache_disabled({"CMUX_BUN_NO_PRISM_CACHE": "1"}))
        self.assertFalse(cache.is_cache_disabled({}))
        self.assertEqual(
            cache.resolve_artifact_store(env={"RUNNER_TOOL_CACHE": "/tmp/toolcache"}),
            "/tmp/toolcache/prism-artifacts",
        )
        self.assertEqual(
            cache.resolve_artifact_store(env={"CMUX_CI_CACHE_DIR": "/tmp/ci-cache"}),
            "/tmp/ci-cache/prism-artifacts",
        )
        self.assertEqual(
            cache.resolve_artifact_store(env={"CMUX_BUN_PRISM_STORE": "/tmp/bun-cas"}),
            "/tmp/bun-cas",
        )

    def test_real_prism_roundtrip_early_cutoff_and_ensure_bun_e2e(self) -> None:
        prism_bin = cache.resolve_prism_artifact_bin(os.environ)
        if not prism_bin:
            self.skipTest("prism-artifact binary not installed on host")

        os_name, arch = _host_bun_coords()
        bundle_name = f"bun-{os_name}-{arch}"
        fake_bun_bytes = f"#!/bin/sh\necho {self.VERSION}\n".encode("utf-8")

        buf = io.BytesIO()
        with zipfile.ZipFile(buf, "w", compression=zipfile.ZIP_DEFLATED) as zf:
            zf.writestr(f"{bundle_name}/bun", fake_bun_bytes)
        zip_bytes = buf.getvalue()
        zip_sha = hashlib.sha256(zip_bytes).hexdigest()
        shasums = f"{zip_sha}  {bundle_name}.zip\n".encode("utf-8")

        with tempfile.TemporaryDirectory() as td:
            p = Path(td)
            sock_path = str(p / "prismd.sock")
            srv = _FakePrismdServer(sock_path)
            t = threading.Thread(target=srv.serve_forever, daemon=True, kwargs={"poll_interval": 0.01})
            t.start()

            dist = _FakeBunDistServer(
                {
                    f"/bun-v{self.VERSION}/{bundle_name}.zip": zip_bytes,
                    f"/bun-v{self.VERSION}/SHASUMS256.txt": shasums,
                }
            )
            dt = threading.Thread(target=dist.serve_forever, daemon=True, kwargs={"poll_interval": 0.01})
            dt.start()
            port = dist.server_address[1]
            try:
                prism_store = str(p / "prism-cas")
                base_env = {
                    "PATH": "/usr/bin:/bin:/usr/local/bin",
                    "HOME": str(p / "home"),
                    "PRISM_ARTIFACT_BIN": prism_bin,
                    "PRISM_DAEMON_SOCKET": sock_path,
                    "CMUX_BUN_PRISM_STORE": prism_store,
                    "CMUX_TRANSPORT_REWRITE": "0",
                }
                os.makedirs(base_env["HOME"], exist_ok=True)

                # 1. Cold run of ensure-bun.sh downloads from local dist server and warms Prism CAS
                bin1 = p / "bin1"
                tc1 = p / "tc1"
                env1 = dict(
                    base_env,
                    ENSURE_BUN_DIST=f"http://127.0.0.1:{port}",
                    RUNNER_TOOL_CACHE=str(tc1),
                )
                r1 = subprocess.run(
                    ["bash", str(CI_DIR / "ensure-bun.sh"), self.VERSION, str(bin1)],
                    env=env1,
                    capture_output=True,
                    text=True,
                    check=False,
                )
                self.assertEqual(r1.returncode, 0, r1.stdout + r1.stderr)
                self.assertIn(f"bun {self.VERSION} from http://127.0.0.1:{port}", r1.stdout)
                self.assertTrue((bin1 / "bun").exists())
                self.assertTrue((bin1 / "bunx").is_symlink())
                self.assertEqual(len(dist.hits), 2)

                # 2. Fresh RUNNER_TOOL_CACHE + dead dist URL hits Prism CAS with ZERO network!
                bin2 = p / "bin2"
                tc2 = p / "tc2"
                env2 = dict(
                    base_env,
                    ENSURE_BUN_DIST="http://127.0.0.1:9",
                    RUNNER_TOOL_CACHE=str(tc2),
                )
                r2 = subprocess.run(
                    ["bash", str(CI_DIR / "ensure-bun.sh"), self.VERSION, str(bin2)],
                    env=env2,
                    capture_output=True,
                    text=True,
                    check=False,
                )
                self.assertEqual(r2.returncode, 0, r2.stdout + r2.stderr)
                self.assertIn(f"bun {self.VERSION} from prism-cas", r2.stdout)
                self.assertEqual(len(dist.hits), 2)
                self.assertTrue((bin2 / "bunx").is_symlink())
                ver = subprocess.run(
                    [str(bin2 / "bun"), "--version"],
                    capture_output=True,
                    text=True,
                    check=True,
                )
                self.assertEqual(ver.stdout.strip(), self.VERSION)

                # 3. Direct restore_bun Buck2 zero-copy early cutoff preserves inode + mtime
                dest_ec = tc2 / "bun" / self.VERSION / arch / "bun"
                st_before = dest_ec.stat()
                ec = cache.restore_bun(
                    version=self.VERSION,
                    os_name=os_name,
                    arch=arch,
                    dest_bin=dest_ec,
                    env=base_env,
                )
                st_after = dest_ec.stat()
                self.assertTrue(ec["hit"], ec)
                self.assertTrue(ec["early_cutoff"])
                self.assertEqual(ec["source"], "early_cutoff")
                self.assertEqual(ec["bytes_restored"], 0)
                self.assertEqual(st_before.st_ino, st_after.st_ino)
                self.assertEqual(st_before.st_mtime_ns, st_after.st_mtime_ns)

                # 4. Tampered AC receipt digest fails closed
                ac_path = f"/v1/ac/{cache.PRISM_AC_SCOPE}/{cache.ac_digest_for(self.VERSION, os_name, arch)}"
                receipt = json.loads(srv.ac_store[ac_path].decode("utf-8"))
                receipt["content_digest"] = "0" * 64
                srv.ac_store[ac_path] = json.dumps(receipt).encode("utf-8")
                bad_dest = p / "bad" / "bun"
                res_bad = cache.restore_bun(
                    version=self.VERSION,
                    os_name=os_name,
                    arch=arch,
                    dest_bin=bad_dest,
                    env=base_env,
                )
                self.assertFalse(res_bad["hit"])
                self.assertEqual(res_bad["reason"], "ac_digest_mismatch")
                self.assertFalse(bad_dest.exists())
            finally:
                dist.shutdown()
                dist.server_close()
                dt.join(timeout=2)
                srv.shutdown()
                srv.server_close()
                t.join(timeout=2)


if __name__ == "__main__":
    unittest.main()
