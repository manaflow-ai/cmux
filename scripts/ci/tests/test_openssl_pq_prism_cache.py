#!/usr/bin/env python3
"""Hermetic + real-binary tests for scripts/ci/openssl_pq_prism_cache.py."""
from __future__ import annotations

import http.server
import os
from pathlib import Path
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

import openssl_pq_prism_cache as cache  # noqa: E402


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


def _make_fake_openssl(root: Path, extra_bytes: bytes = b"") -> Path:
    (root / "bin").mkdir(parents=True, exist_ok=True)
    bin_path = root / "bin" / "openssl"
    bin_path.write_bytes(
        b'#!/bin/sh\n'
        b'if [ "$1" = "version" ]; then echo "OpenSSL 3.5.10 6 Dec 2026"; exit 0; fi\n'
        b'if [ "$1" = "list" ]; then echo "ML-DSA-87"; exit 0; fi\n'
        b'exit 0\n'
        + extra_bytes
    )
    bin_path.chmod(0o755)
    return bin_path


class OpensslPqPrismCacheTest(unittest.TestCase):
    SRC_SHA = "809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03"
    VERSION = "3.5.10"
    KEY = "openssl-pq-v1-3.5.10-809c73022dfbda5d-linux-x86_64-glibc239-abc"

    def test_rule0_and_loopback_guards(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            p = Path(td)
            self.assertEqual(cache.resolve_prismd_socket({"PRISM_DAEMON_SOCKET": ""}), "")
            self.assertEqual(cache.resolve_prism_artifact_bin({"PRISM_ARTIFACT_BIN": ""}), "")
            self.assertTrue(cache.is_cache_disabled({"CMUX_PRISMD_DISABLE": "1"}))
            self.assertTrue(cache.is_cache_disabled({"CMUX_PRISM_DAEMON": "off"}))
            self.assertTrue(cache.is_cache_disabled({"CMUX_OPENSSL_NO_PRISM_CACHE": "1"}))
            self.assertTrue(cache.is_loopback_url("http://127.0.0.1:9999"))
            self.assertFalse(cache.is_loopback_url("https://ci-cache-next.cmux.com"))

            src = p / "src"
            _make_fake_openssl(src)
            res = cache.store_openssl(
                namespace="Linux-X64",
                key=self.KEY,
                version=self.VERSION,
                src_sha256=self.SRC_SHA,
                src_dir=src,
                r2_url="http://127.0.0.1:9999",
                env={"PRISM_ARTIFACT_BIN": "", "PRISM_DAEMON_SOCKET": ""},
            )
            self.assertFalse(res["stored"])
            self.assertEqual(res["reason"], "loopback_fixture_skipped")

    def test_roundtrip_early_cutoff_and_tamper_rejection(self) -> None:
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
                "def copy_tree(src, dst):\n"
                "    n = 0; total = 0; h = hashlib.sha256()\n"
                "    for dp, _, fns in os.walk(src, followlinks=False):\n"
                "        rel_d = os.path.relpath(dp, src)\n"
                "        for fn in sorted(fns):\n"
                "            fp = Path(dp) / fn\n"
                "            rel = fn if rel_d == '.' else f'{rel_d}/{fn}'\n"
                "            out = dst / rel\n"
                "            out.parent.mkdir(parents=True, exist_ok=True)\n"
                "            shutil.copy2(fp, out)\n"
                "            data = fp.read_bytes()\n"
                "            h.update(rel.encode() + b'\\0' + data)\n"
                "            n += 1; total += len(data)\n"
                "    return n, total, h.hexdigest()\n"
                "if cmd == 'store':\n"
                "    key = args['key']\n"
                "    stage = store / 'keys' / key\n"
                "    if stage.exists(): shutil.rmtree(stage)\n"
                "    stage.mkdir(parents=True, exist_ok=True)\n"
                "    n, total, cd = copy_tree(Path(args['target']), stage)\n"
                "    mh = hashlib.sha256((key + ':' + cd).encode()).hexdigest()\n"
                "    mp = store / 'manifests' / f'{mh}.json'\n"
                "    mp.parent.mkdir(parents=True, exist_ok=True)\n"
                "    meta = {'key': key, 'manifest_hash': mh, 'content_digest': cd}\n"
                "    mp.write_text(json.dumps(meta), encoding='utf-8')\n"
                "    (store / 'keys' / f'{key}.json').write_text(json.dumps(meta), encoding='utf-8')\n"
                "    print(json.dumps({'manifest_hash': mh, 'content_digest': cd, 'files': n, 'logical_bytes': total}))\n"
                "elif cmd == 'has':\n"
                "    mp = store / 'manifests' / f\"{args['manifest']}.json\" if 'manifest' in args else store / 'keys' / f\"{args['key']}.json\"\n"
                "    if not mp.is_file():\n"
                "        print(json.dumps({'present': False})); sys.exit(1)\n"
                "    print(json.dumps({'present': True, **json.loads(mp.read_text(encoding='utf-8'))}))\n"
                "elif cmd == 'materialize':\n"
                "    mp = store / 'manifests' / f\"{args['manifest']}.json\" if 'manifest' in args else store / 'keys' / f\"{args['key']}.json\"\n"
                "    meta = json.loads(mp.read_text(encoding='utf-8'))\n"
                "    dst = Path(args['dest']); dst.mkdir(parents=True, exist_ok=True)\n"
                "    n, total, _ = copy_tree(store / 'keys' / meta['key'], dst)\n"
                "    print(json.dumps({'manifest_hash': meta['manifest_hash'], 'bytes_restored': total, 'files': n}))\n",
                encoding="utf-8",
            )
            fake_bin.chmod(0o755)
            env = {"PRISM_ARTIFACT_BIN": str(fake_bin), "PRISM_DAEMON_SOCKET": sock_path}
            store_dir = str(p / "cas")

            src = p / "src-openssl"
            _make_fake_openssl(src)
            # Extra unrelated files from a source build should NOT be staged into CAS.
            (src / "share").mkdir()
            (src / "share" / "huge.txt").write_text("ignored\n", encoding="utf-8")

            st = cache.store_openssl(
                namespace="Linux-X64",
                key=self.KEY,
                version=self.VERSION,
                src_sha256=self.SRC_SHA,
                src_dir=src,
                store_dir=store_dir,
                env=env,
            )
            self.assertTrue(st["stored"], st)
            self.assertTrue(st["ac_written"], st)
            self.assertEqual(st["files"], 3)

            dst = p / "dst-openssl"
            rs = cache.restore_openssl(
                namespace="Linux-X64",
                key=self.KEY,
                version=self.VERSION,
                src_sha256=self.SRC_SHA,
                dest_dir=dst,
                store_dir=store_dir,
                env=env,
            )
            self.assertTrue(rs["hit"], rs)
            self.assertEqual(rs["source"], "prismd_ac+cas")
            self.assertFalse((dst / "share").exists())

            # Zero-copy early cutoff preserves inode.
            ino_before = (dst / "bin" / "openssl").stat().st_ino
            ec = cache.restore_openssl(
                namespace="Linux-X64",
                key=self.KEY,
                version=self.VERSION,
                src_sha256=self.SRC_SHA,
                dest_dir=dst,
                store_dir=store_dir,
                env=env,
            )
            self.assertTrue(ec["hit"])
            self.assertTrue(ec["early_cutoff"])
            self.assertEqual(ec["bytes_restored"], 0)
            self.assertEqual((dst / "bin" / "openssl").stat().st_ino, ino_before)

            # Tampered version must fail open cleanly.
            bad_dst = p / "bad-dst"
            miss = cache.restore_openssl(
                namespace="Linux-X64",
                key=self.KEY,
                version="3.5.99",
                src_sha256=self.SRC_SHA,
                dest_dir=bad_dst,
                store_dir=store_dir,
                env=env,
            )
            self.assertFalse(miss["hit"])
            self.assertEqual(miss["reason"], "bundle_verify_failed")
            self.assertFalse(bad_dst.exists())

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

            env = {"PRISM_ARTIFACT_BIN": prism_bin, "PRISM_DAEMON_SOCKET": sock_path}
            store_dir = str(p / "store")
            src = p / "real-src"
            _make_fake_openssl(src, extra_bytes=os.urandom(131072))

            st = cache.store_openssl(
                namespace="Linux-X64",
                key=self.KEY,
                version=self.VERSION,
                src_sha256=self.SRC_SHA,
                src_dir=src,
                store_dir=store_dir,
                env=env,
            )
            self.assertTrue(st["stored"], st)
            self.assertTrue(st["ac_written"], st)

            dst = p / "real-dst"
            rs = cache.restore_openssl(
                namespace="Linux-X64",
                key=self.KEY,
                version=self.VERSION,
                src_sha256=self.SRC_SHA,
                dest_dir=dst,
                store_dir=store_dir,
                env=env,
            )
            self.assertTrue(rs["hit"], rs)
            self.assertEqual(rs["source"], "prismd_ac+cas")
            self.assertEqual(rs["bin_sha256"], st["bin_sha256"])


if __name__ == "__main__":
    unittest.main()
