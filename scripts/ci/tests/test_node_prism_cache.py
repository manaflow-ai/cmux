#!/usr/bin/env python3
"""Hermetic + real-binary tests for scripts/ci/node_prism_cache.py and ensure-setup-node.sh."""
from __future__ import annotations

import hashlib
import http.server
import io
import json
import os
from pathlib import Path
import platform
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

import node_prism_cache as cache  # noqa: E402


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


class _FakeNodeDistServer(socketserver.TCPServer):
    allow_reuse_address = True

    def __init__(self, files: dict[str, bytes]) -> None:
        self.files = files
        self.hits: list[str] = []
        super().__init__(("127.0.0.1", 0), _FakeNodeDistHandler)


class _FakeNodeDistHandler(http.server.BaseHTTPRequestHandler):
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


def _host_node_coords() -> tuple[str, str]:
    os_name = "darwin" if platform.system() == "Darwin" else "linux"
    mach = platform.machine()
    arch = "arm64" if mach in ("arm64", "aarch64") else "x64"
    return os_name, arch


class NodePrismCacheTest(unittest.TestCase):
    VERSION = "99.88.77"

    def test_rule0_kill_switches_and_store_scoping(self) -> None:
        self.assertEqual(cache.resolve_prismd_socket({"PRISM_DAEMON_SOCKET": ""}), "")
        self.assertEqual(cache.resolve_prism_artifact_bin({"PRISM_ARTIFACT_BIN": ""}), "")
        self.assertTrue(cache.is_cache_disabled({"CMUX_PRISMD_DISABLE": "1"}))
        self.assertTrue(cache.is_cache_disabled({"CMUX_PRISM_DAEMON": "no"}))
        self.assertTrue(cache.is_cache_disabled({"CMUX_NODE_NO_PRISM_CACHE": "1"}))
        self.assertFalse(cache.is_cache_disabled({}))
        self.assertEqual(
            cache.resolve_artifact_store(env={"RUNNER_TOOL_CACHE": "/tmp/tc"}),
            "/tmp/tc/prism-artifacts",
        )
        self.assertEqual(
            cache.resolve_artifact_store(env={"CMUX_NODE_PRISM_STORE": "/tmp/node-cas"}),
            "/tmp/node-cas",
        )

    def test_real_prism_roundtrip_early_cutoff_and_ensure_node_e2e(self) -> None:
        prism_bin = cache.resolve_prism_artifact_bin(os.environ)
        if not prism_bin:
            self.skipTest("prism-artifact binary not installed on host")

        os_name, arch = _host_node_coords()
        bundle_name = f"node-v{self.VERSION}-{os_name}-{arch}"
        fake_node = f"#!/bin/sh\necho v{self.VERSION}\n".encode("utf-8")

        buf = io.BytesIO()
        with tarfile.open(fileobj=buf, mode="w:gz") as tf:
            info = tarfile.TarInfo(name=f"{bundle_name}/bin/node")
            info.size = len(fake_node)
            info.mode = 0o755
            tf.addfile(info, io.BytesIO(fake_node))
        tar_bytes = buf.getvalue()
        tar_sha = hashlib.sha256(tar_bytes).hexdigest()
        shasums = f"{tar_sha}  {bundle_name}.tar.gz\n".encode("utf-8")

        with tempfile.TemporaryDirectory() as td:
            p = Path(td)
            sock_path = str(p / "prismd.sock")
            srv = _FakePrismdServer(sock_path)
            t = threading.Thread(target=srv.serve_forever, daemon=True, kwargs={"poll_interval": 0.01})
            t.start()

            dist = _FakeNodeDistServer(
                {
                    f"/v{self.VERSION}/{bundle_name}.tar.gz": tar_bytes,
                    f"/v{self.VERSION}/SHASUMS256.txt": shasums,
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
                    "CMUX_NODE_PRISM_STORE": prism_store,
                }
                os.makedirs(base_env["HOME"], exist_ok=True)

                # 1. Cold run downloads from local dist server and warms Prism CAS
                tc1 = p / "tc1"
                ghp1 = p / "ghp1"
                ghp1.write_text("", encoding="utf-8")
                env1 = dict(
                    base_env,
                    ENSURE_NODE_DIST=f"http://127.0.0.1:{port}",
                    RUNNER_TOOL_CACHE=str(tc1),
                    GITHUB_PATH=str(ghp1),
                )
                r1 = subprocess.run(
                    ["bash", str(CI_DIR / "ensure-setup-node.sh"), self.VERSION],
                    env=env1,
                    capture_output=True,
                    text=True,
                    check=False,
                )
                self.assertEqual(r1.returncode, 0, r1.stdout + r1.stderr)
                self.assertEqual(len(dist.hits), 2)
                self.assertIn(f"node v{self.VERSION} from {tc1}/node/{self.VERSION}/{arch}", r1.stdout)

                # 2. Fresh RUNNER_TOOL_CACHE + dead dist URL hits Prism CAS with ZERO network!
                tc2 = p / "tc2"
                ghp2 = p / "ghp2"
                ghp2.write_text("", encoding="utf-8")
                env2 = dict(
                    base_env,
                    ENSURE_NODE_DIST="http://127.0.0.1:9",
                    RUNNER_TOOL_CACHE=str(tc2),
                    GITHUB_PATH=str(ghp2),
                )
                r2 = subprocess.run(
                    ["bash", str(CI_DIR / "ensure-setup-node.sh"), self.VERSION],
                    env=env2,
                    capture_output=True,
                    text=True,
                    check=False,
                )
                self.assertEqual(r2.returncode, 0, r2.stdout + r2.stderr)
                self.assertIn(f"node v{self.VERSION} tarball from prism-cas", r2.stdout)
                self.assertEqual(len(dist.hits), 2)
                self.assertIn(f"{tc2}/node/{self.VERSION}/{arch}/bin", ghp2.read_text(encoding="utf-8"))

                # 3. Direct restore_node Buck2 zero-copy early cutoff preserves inode + mtime
                dest_tar = p / "ec" / "node.tar.gz"
                res1 = cache.restore_node(
                    version=self.VERSION, os_name=os_name, arch=arch, dest_archive=dest_tar, env=base_env
                )
                self.assertTrue(res1["hit"] and not res1["early_cutoff"], res1)
                st_before = dest_tar.stat()
                res2 = cache.restore_node(
                    version=self.VERSION, os_name=os_name, arch=arch, dest_archive=dest_tar, env=base_env
                )
                st_after = dest_tar.stat()
                self.assertTrue(res2["hit"] and res2["early_cutoff"], res2)
                self.assertEqual(res2["source"], "early_cutoff")
                self.assertEqual(res2["bytes_restored"], 0)
                self.assertEqual(st_before.st_ino, st_after.st_ino)
                self.assertEqual(st_before.st_mtime_ns, st_after.st_mtime_ns)

                # 4. Tampered AC receipt digest fails closed
                ac_path = f"/v1/ac/{cache.PRISM_AC_SCOPE}/{cache.ac_digest_for(self.VERSION, os_name, arch)}"
                receipt = json.loads(srv.ac_store[ac_path].decode("utf-8"))
                receipt["content_digest"] = "0" * 64
                srv.ac_store[ac_path] = json.dumps(receipt).encode("utf-8")
                bad_dest = p / "bad" / "node.tar.gz"
                r_bad = cache.restore_node(
                    version=self.VERSION, os_name=os_name, arch=arch, dest_archive=bad_dest, env=base_env
                )
                self.assertFalse(r_bad["hit"])
                self.assertEqual(r_bad["reason"], "ac_digest_mismatch")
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
