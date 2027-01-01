#!/usr/bin/env python3
"""Hermetic + real-binary tests for scripts/ci/toolchain_prism_cache.py."""
from __future__ import annotations

import hashlib
import http.server
import os
from pathlib import Path
import shutil
import socket
import socketserver
import subprocess
import sys
import tempfile
import threading
import time
import unittest

CI_DIR = Path(__file__).resolve().parents[1]
if str(CI_DIR) not in sys.path:
    sys.path.insert(0, str(CI_DIR))

import toolchain_prism_cache as cache  # noqa: E402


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


class ToolchainPrismCacheTest(unittest.TestCase):
    def test_rule0_and_loopback_guards(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            p = Path(td)
            self.assertEqual(cache.resolve_prismd_socket({"PRISM_DAEMON_SOCKET": ""}), "")
            self.assertEqual(cache.resolve_prism_artifact_bin({"PRISM_ARTIFACT_BIN": ""}), "")
            self.assertTrue(cache.is_cache_disabled({"CMUX_PRISMD_DISABLE": "1"}))
            self.assertTrue(cache.is_cache_disabled({"CMUX_PRISM_DAEMON": "off"}))
            self.assertTrue(cache.is_cache_disabled({"CMUX_TOOLCHAIN_NO_PRISM_CACHE": "1"}))
            self.assertTrue(cache.is_loopback_url("http://127.0.0.1:8080"))
            self.assertTrue(cache.is_loopback_url("http://localhost:9000/v1"))
            self.assertFalse(cache.is_loopback_url("https://ci-cache-next.cmux.com"))

            arch_dir = p / "src"
            arch_dir.mkdir()
            payload = b"fake-node-tarball"
            (arch_dir / "node-v24.0.0-linux-x64.tar.gz").write_bytes(payload)
            digest = hashlib.sha256(payload).hexdigest()

            res = cache.store_archive(
                namespace="Linux-X64",
                key="toolchain-node-v24.0.0",
                name="node-v24.0.0-linux-x64.tar.gz",
                pinned_sha256=digest,
                src_dir=arch_dir,
                r2_url="http://127.0.0.1:12345",
                env={"PRISM_ARTIFACT_BIN": "", "PRISM_DAEMON_SOCKET": ""},
            )
            self.assertFalse(res["stored"])
            self.assertEqual(res["reason"], "loopback_fixture_skipped")

            # Reject escaping symlinks in Rust tree collection.
            bad_tree = p / "bad-rust"
            (bad_tree / "cargo-bin").mkdir(parents=True)
            os.symlink("/etc/passwd", bad_tree / "cargo-bin" / "evil")
            self.assertIsNone(cache.collect_symlinks(bad_tree))

    def test_archive_and_rust_tree_roundtrip_with_fake_prismd(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            p = Path(td)
            sock_path = str(p / "prismd.sock")
            srv = _FakePrismdServer(sock_path)
            t = threading.Thread(target=srv.serve_forever, daemon=True, kwargs={"poll_interval": 0.01})
            t.start()
            self.addCleanup(srv.shutdown)
            self.addCleanup(srv.server_close)

            fake_bin = p / "prism-artifact"
            fake_bin.write_text(
                "#!/usr/bin/env python3\n"
                "import hashlib, json, os, shutil, sys\n"
                "from pathlib import Path\n"
                "cmd = sys.argv[1]\n"
                "args = {}\n"
                "i = 2\n"
                "while i < len(sys.argv):\n"
                "    if sys.argv[i].startswith('--'):\n"
                "        k = sys.argv[i][2:]\n"
                "        if i + 1 < len(sys.argv) and not sys.argv[i + 1].startswith('--'):\n"
                "            args[k] = sys.argv[i + 1]; i += 2\n"
                "        else:\n"
                "            args[k] = True; i += 1\n"
                "    else:\n"
                "        i += 1\n"
                "store = Path(args['store'])\n"
                "def copy_regular(src, dst):\n"
                "    n = 0; total = 0; h = hashlib.sha256()\n"
                "    for dp, _, fns in os.walk(src, followlinks=False):\n"
                "        rel_d = os.path.relpath(dp, src)\n"
                "        for fn in sorted(fns):\n"
                "            fp = Path(dp) / fn\n"
                "            if fp.is_symlink(): continue\n"
                "            rel = fn if rel_d == '.' else f'{rel_d}/{fn}'\n"
                "            out = dst / rel\n"
                "            out.parent.mkdir(parents=True, exist_ok=True)\n"
                "            shutil.copy2(fp, out)\n"
                "            data = fp.read_bytes()\n"
                "            h.update(rel.encode() + b'\\0' + data)\n"
                "            n += 1; total += len(data)\n"
                "    return n, total, h.hexdigest()\n"
                "if cmd == 'store':\n"
                "    src = Path(args['target'])\n"
                "    key = args['key']\n"
                "    stage = store / 'keys' / key\n"
                "    if stage.exists(): shutil.rmtree(stage)\n"
                "    stage.mkdir(parents=True, exist_ok=True)\n"
                "    n, total, cd = copy_regular(src, stage)\n"
                "    mh = hashlib.sha256((key + ':' + cd).encode()).hexdigest()\n"
                "    mpath = store / 'manifests' / f'{mh}.json'\n"
                "    mpath.parent.mkdir(parents=True, exist_ok=True)\n"
                "    mpath.write_text(json.dumps({'key': key, 'manifest_hash': mh, 'content_digest': cd}), encoding='utf-8')\n"
                "    (store / 'keys' / f'{key}.json').write_text(json.dumps({'key': key, 'manifest_hash': mh, 'content_digest': cd}), encoding='utf-8')\n"
                "    print(json.dumps({'manifest_hash': mh, 'content_digest': cd, 'files': n, 'logical_bytes': total}))\n"
                "elif cmd == 'has':\n"
                "    if 'manifest' in args:\n"
                "        mp = store / 'manifests' / f\"{args['manifest']}.json\"\n"
                "    else:\n"
                "        mp = store / 'keys' / f\"{args['key']}.json\"\n"
                "    if not mp.is_file():\n"
                "        print(json.dumps({'present': False})); sys.exit(1)\n"
                "    meta = json.loads(mp.read_text(encoding='utf-8'))\n"
                "    print(json.dumps({'present': True, **meta}))\n"
                "elif cmd == 'materialize':\n"
                "    if 'manifest' in args:\n"
                "        meta = json.loads((store / 'manifests' / f\"{args['manifest']}.json\").read_text(encoding='utf-8'))\n"
                "    else:\n"
                "        meta = json.loads((store / 'keys' / f\"{args['key']}.json\").read_text(encoding='utf-8'))\n"
                "    src = store / 'keys' / meta['key']\n"
                "    dst = Path(args['dest'])\n"
                "    dst.mkdir(parents=True, exist_ok=True)\n"
                "    n, total, _ = copy_regular(src, dst)\n"
                "    print(json.dumps({'manifest_hash': meta['manifest_hash'], 'bytes_restored': total, 'files': n}))\n",
                encoding="utf-8",
            )
            fake_bin.chmod(0o755)

            env = {
                "PRISM_ARTIFACT_BIN": str(fake_bin),
                "PRISM_DAEMON_SOCKET": sock_path,
            }
            store_dir = str(p / "cas")

            # 1) Archive roundtrip (Node/Bun/Go) + zero-copy early cutoff.
            src_arch = p / "src-arch"
            src_arch.mkdir()
            arch_name = "node-v24.1.0-linux-x64.tar.gz"
            arch_bytes = b"node-archive-bytes-0123456789" * 64
            (src_arch / arch_name).write_bytes(arch_bytes)
            arch_sha = hashlib.sha256(arch_bytes).hexdigest()

            st = cache.store_archive(
                namespace="Linux-X64",
                key="toolchain-node-v24.1.0",
                name=arch_name,
                pinned_sha256=arch_sha,
                src_dir=src_arch,
                store_dir=store_dir,
                env=env,
            )
            self.assertTrue(st["stored"], st)
            self.assertTrue(st["ac_written"], st)

            dst_arch = p / "dst-arch"
            rs = cache.restore_archive(
                namespace="Linux-X64",
                key="toolchain-node-v24.1.0",
                name=arch_name,
                pinned_sha256=arch_sha,
                dest_dir=dst_arch,
                store_dir=store_dir,
                env=env,
            )
            self.assertTrue(rs["hit"], rs)
            self.assertEqual(rs["source"], "prismd_ac+cas")
            self.assertEqual((dst_arch / arch_name).read_bytes(), arch_bytes)

            ino_before = (dst_arch / arch_name).stat().st_ino
            ec = cache.restore_archive(
                namespace="Linux-X64",
                key="toolchain-node-v24.1.0",
                name=arch_name,
                pinned_sha256=arch_sha,
                dest_dir=dst_arch,
                store_dir=store_dir,
                env=env,
            )
            self.assertTrue(ec["hit"])
            self.assertTrue(ec["early_cutoff"])
            self.assertEqual(ec["bytes_restored"], 0)
            self.assertEqual((dst_arch / arch_name).stat().st_ino, ino_before)

            # 2) Rust tree roundtrip with lossless symlink preservation (cargo -> rustup).
            rust_name = "1.95.0-x86_64-unknown-linux-gnu"
            src_rust = p / "src-rust"
            (src_rust / "toolchains" / rust_name / "bin").mkdir(parents=True)
            (src_rust / "update-hashes").mkdir(parents=True)
            (src_rust / "cargo-bin").mkdir(parents=True)
            rustc = src_rust / "toolchains" / rust_name / "bin" / "rustc"
            rustc.write_text("#!/bin/sh\necho 'rustc 1.95.0 (test)'\n", encoding="utf-8")
            rustc.chmod(0o755)
            (src_rust / "update-hashes" / rust_name).write_text("hash\n", encoding="utf-8")
            rustup = src_rust / "cargo-bin" / "rustup"
            rustup.write_text("#!/bin/sh\necho rustup\n", encoding="utf-8")
            rustup.chmod(0o755)
            os.symlink("rustup", src_rust / "cargo-bin" / "cargo")

            rst = cache.store_tree(
                namespace="Linux-X64",
                key="toolchain-rust-1.95.0-v1",
                rust_name=rust_name,
                src_dir=src_rust,
                store_dir=store_dir,
                env=env,
            )
            self.assertTrue(rst["stored"], rst)
            self.assertTrue(rst["ac_written"], rst)
            self.assertEqual(rst["symlinks"], 1)

            dst_rust = p / "dst-rust"
            rrs = cache.restore_tree(
                namespace="Linux-X64",
                key="toolchain-rust-1.95.0-v1",
                rust_name=rust_name,
                dest_dir=dst_rust,
                store_dir=store_dir,
                env=env,
            )
            self.assertTrue(rrs["hit"], rrs)
            self.assertEqual(rrs["source"], "prismd_ac+cas")
            self.assertEqual(rrs["symlinks"], 1)
            self.assertTrue((dst_rust / "cargo-bin" / "cargo").is_symlink())
            self.assertEqual(os.readlink(dst_rust / "cargo-bin" / "cargo"), "rustup")
            self.assertTrue(os.access(dst_rust / "toolchains" / rust_name / "bin" / "rustc", os.X_OK))

    def test_real_prism_artifact_and_prismd_when_available(self) -> None:
        prism_bin = "/opt/cmux/prism/prism-artifact"
        prismd_bin = "/opt/cmux/prism/prismd"
        if not (os.access(prism_bin, os.X_OK) and os.access(prismd_bin, os.X_OK)):
            self.skipTest("real /opt/cmux/prism binaries not installed on this host")

        with tempfile.TemporaryDirectory() as td:
            p = Path(td)
            cas_dir = p / "prismd-cas"
            ac_dir = p / "prismd-ac"
            cas_dir.mkdir()
            ac_dir.mkdir()
            sock_path = str(p / "prismd.sock")
            proc = subprocess.Popen(
                [
                    prismd_bin,
                    "serve",
                    str(cas_dir),
                    "--read-only",
                    "--socket",
                    sock_path,
                    "--ac-cache-dir",
                    str(ac_dir),
                    "--ac-cache-mb",
                    "32",
                ],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            self.addCleanup(lambda: (proc.terminate(), proc.wait(timeout=5)))
            deadline = time.monotonic() + 5.0
            while time.monotonic() < deadline:
                if cache.probe_socket(sock_path):
                    break
                time.sleep(0.05)
            self.assertTrue(cache.probe_socket(sock_path), "isolated prismd did not start")

            env = {
                "PRISM_ARTIFACT_BIN": prism_bin,
                "PRISM_DAEMON_SOCKET": sock_path,
            }
            store_dir = str(p / "store")

            rust_name = "1.95.0-x86_64-unknown-linux-gnu"
            src_rust = p / "rust-src"
            (src_rust / "toolchains" / rust_name / "bin").mkdir(parents=True)
            (src_rust / "cargo-bin").mkdir(parents=True)
            rustc = src_rust / "toolchains" / rust_name / "bin" / "rustc"
            rustc.write_bytes(b"#!/bin/sh\necho 'rustc 1.95.0 (real)'\n" + os.urandom(65536))
            rustc.chmod(0o755)
            rustup = src_rust / "cargo-bin" / "rustup"
            rustup.write_text("#!/bin/sh\necho rustup\n", encoding="utf-8")
            rustup.chmod(0o755)
            os.symlink("rustup", src_rust / "cargo-bin" / "cargo")

            st = cache.store_tree(
                namespace="Linux-X64",
                key="toolchain-rust-real",
                rust_name=rust_name,
                src_dir=src_rust,
                store_dir=store_dir,
                env=env,
            )
            self.assertTrue(st["stored"], st)
            self.assertTrue(st["ac_written"], st)

            dst_rust = p / "rust-dst"
            rs = cache.restore_tree(
                namespace="Linux-X64",
                key="toolchain-rust-real",
                rust_name=rust_name,
                dest_dir=dst_rust,
                store_dir=store_dir,
                env=env,
            )
            self.assertTrue(rs["hit"], rs)
            self.assertEqual(rs["source"], "prismd_ac+cas")
            self.assertTrue((dst_rust / "cargo-bin" / "cargo").is_symlink())
            self.assertEqual(os.readlink(dst_rust / "cargo-bin" / "cargo"), "rustup")


if __name__ == "__main__":
    unittest.main()
