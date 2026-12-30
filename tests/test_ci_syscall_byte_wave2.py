#!/usr/bin/env python3
"""Regression & bit-exactness tests for Syscall & Byte-Level Performance Wave 2."""
from __future__ import annotations

import hashlib
import http.server
import importlib.util
import os
import shutil
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import unittest
import urllib.error
import urllib.request
from pathlib import Path

import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind (Local Network prompt): tools/test_python_http_server_no_lookup.py
from unittest import mock

import http.server as _hs

_hs.HTTPServer.server_bind = lambda s: (
    _hs.socketserver.TCPServer.server_bind(s),
    setattr(s, "server_name", str(s.server_address[0])),
    setattr(s, "server_port", s.server_address[1]),
) and None

ROOT = Path(__file__).resolve().parents[1]
CI = ROOT / "scripts" / "ci"
if str(CI) not in sys.path:
    sys.path.insert(0, str(CI))

import e2e_warm_derived_data as warm  # noqa: E402
import seed_derived_data as seed  # noqa: E402
import select_package_tests as sel  # noqa: E402


def _load_hyphenated(name: str, filename: str):
    spec = importlib.util.spec_from_file_location(name, CI / filename)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class WarmDerivedDataWave2Tests(unittest.TestCase):
    def test_single_pass_parallel_record_and_replay_bit_exact(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            producer = base / "producer"
            consumer = base / "consumer"
            outside = base / "outside"
            outside.mkdir()
            (outside / "leak.txt").write_text("do not walk")

            for ws in (producer, consumer):
                for d in range(10):
                    sub = ws / f"Pkg{d}" / "Sources"
                    sub.mkdir(parents=True)
                    for i in range(12):
                        (sub / f"File{i}.swift").write_text(f"let v_{d}_{i} = {d * 100 + i}\n")
                (ws / "DerivedData").mkdir()
                (ws / "DerivedData" / "skip.o").write_bytes(b"\x00" * 64)
                (ws / ".git").mkdir()
                (ws / ".git" / "HEAD").write_text("ref: refs/heads/main\n")
                (ws / "LinkedDir").symlink_to(outside)
                (ws / "LinkedFile").symlink_to(outside / "leak.txt")

            build_ns = 1_700_000_000_000_000_000
            for root_dir, _dirs, files in os.walk(producer):
                for fn in files:
                    p = Path(root_dir, fn)
                    if not p.is_symlink():
                        os.utime(p, ns=(build_ns, build_ns))

            # Compare record() against reference inputs() + directories() + listing() + digest().
            recorded = warm.record(producer)
            ref_files = {
                rel: [warm.digest(p), p.stat().st_mtime_ns]
                for rel, p in warm.inputs(producer, None)
            }
            ref_dirs = {
                key: [warm.listing(p, producer, None), p.stat().st_mtime_ns]
                for key, p in warm.directories(producer, None)
            }
            expected = {**ref_files, **ref_dirs}
            self.assertEqual(recorded, expected)
            self.assertEqual(len(ref_files), 120)
            self.assertNotIn("LinkedDir/", recorded)
            self.assertNotIn("LinkedFile", recorded)

            # Mutate 3 files and add 1 new file in consumer; verify replay counts and mtimes.
            (consumer / "Pkg0" / "Sources" / "File0.swift").write_text("changed 0\n")
            (consumer / "Pkg5" / "Sources" / "File7.swift").write_text("changed 7\n")
            (consumer / "Pkg9" / "Sources" / "File11.swift").write_text("changed 11\n")
            (consumer / "Pkg2" / "Sources" / "BrandNew.swift").write_text("new\n")
            restored, changed = warm.replay(consumer, recorded)
            self.assertEqual((restored, changed), (117, 4))
            self.assertEqual((consumer / "Pkg1" / "Sources" / "File1.swift").stat().st_mtime_ns, build_ns)
            self.assertGreater((consumer / "Pkg0" / "Sources" / "File0.swift").stat().st_mtime_ns, build_ns)


class SeedDerivedDataWave2Tests(unittest.TestCase):
    def test_tree_bytes_matches_os_walk_and_skips_symlinks(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            target = root / "external.bin"
            target.write_bytes(b"z" * 4096)
            dd = root / "DerivedData"
            (dd / "a" / "b").mkdir(parents=True)
            (dd / "a" / "f1").write_bytes(b"x" * 123)
            (dd / "a" / "b" / "f2").write_bytes(b"y" * 4567)
            (dd / "a" / "link_file").symlink_to(target)
            (dd / "a" / "link_dir").symlink_to(root)
            self.assertEqual(seed.tree_bytes(dd), 123 + 4567)

    def test_seed_exists_reuses_keepalive_socket(self) -> None:
        stats = {"accepts": 0, "requests": 0}

        class KeepAliveServer(http.server.ThreadingHTTPServer):
            def get_request(self):
                conn, addr = super().get_request()
                stats["accepts"] += 1
                return conn, addr

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, *_args):
                pass

            def do_HEAD(self):
                stats["requests"] += 1
                code = 200 if self.path.endswith("hit.tar.zst") else 404
                self.send_response(code)
                self.send_header("Content-Length", "0")
                self.send_header("Connection", "keep-alive")
                self.end_headers()

        server = KeepAliveServer(("127.0.0.1", 0), Handler)
        t = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True)
        t.start()
        self.addCleanup(server.shutdown)
        self.addCleanup(server.server_close)

        pool = seed.deadline_http.ConnectionPool(max_per_host=4)
        self.addCleanup(pool.close)
        env = {
            "CI_CACHE_R2_PUBLIC_URL": f"http://127.0.0.1:{server.server_address[1]}",
            "RUNNER_OS": "macOS",
            "RUNNER_ARCH": "ARM64",
        }
        with mock.patch.dict(os.environ, env), mock.patch.object(seed, "_HEAD_POOL", pool):
            self.assertFalse(seed.seed_exists("miss1"))
            self.assertFalse(seed.seed_exists("miss2"))
            self.assertTrue(seed.seed_exists("hit"))
        self.assertEqual(stats["requests"], 5)
        self.assertEqual(stats["accepts"], 1, "5 HEAD probes must reuse 1 keep-alive TCP socket")
        self.assertEqual(pool.stats(), {"opened": 1, "reused": 4})


class FetchPreviousNightlyDmgsWave2Tests(unittest.TestCase):
    def test_copy_and_digest_and_streaming_download_bit_exact(self) -> None:
        mod = _load_hyphenated("fetch_previous_nightly_dmgs_w2", "fetch-previous-nightly-dmgs.py")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            payload = os.urandom(3 * 1024 * 1024 + 137)
            src = root / "src.dmg"
            dst = root / "dst.dmg"
            src.write_bytes(payload)
            expected = "sha256:" + hashlib.sha256(payload).hexdigest()

            got = mod._copy_and_digest(src, dst)
            self.assertEqual(got, expected)
            self.assertEqual(dst.read_bytes(), payload)
            self.assertEqual(mod.digest_of(dst), expected)

            streamed = root / "streamed.dmg"
            rc, err, digest = mod._stream_download_and_digest(
                [sys.executable, "-c", f"import sys; sys.stdout.buffer.write(open({str(src)!r}, 'rb').read())"],
                streamed,
                need_digest=True,
                timeout=30.0,
            )
            self.assertEqual(rc, 0)
            self.assertEqual(err, b"")
            self.assertEqual(digest, expected)
            self.assertEqual(streamed.read_bytes(), payload)


class UploadR2ObjectWave2Tests(unittest.TestCase):
    def test_sha256_and_md5_single_pass_bit_exact(self) -> None:
        mod = _load_hyphenated("upload_r2_object_w2", "upload-r2-object.py")
        for size in (0, 1, 256 * 1024 - 1, 256 * 1024, 256 * 1024 + 19, 1_500_000):
            data = os.urandom(size)
            sha, md5 = mod._sha256_and_md5(memoryview(data))
            self.assertEqual(sha, hashlib.sha256(data).hexdigest())
            self.assertEqual(md5, hashlib.md5(data).hexdigest())

    def test_r2_pool_reuses_tls_socket_and_rejects_redirects(self) -> None:
        mod = _load_hyphenated("upload_r2_object_w2_tls", "upload-r2-object.py")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cert = root / "localhost.pem"
            key = root / "localhost.key"
            cfg = root / "openssl.cnf"
            cfg.write_text(
                "[req]\nprompt = no\ndistinguished_name = dn\nx509_extensions = ext\n"
                "[dn]\nCN = 127.0.0.1\n[ext]\nsubjectAltName = IP:127.0.0.1\n"
                "basicConstraints = critical,CA:TRUE\n"
                "keyUsage = critical,digitalSignature,keyEncipherment,keyCertSign\n"
                "extendedKeyUsage = serverAuth\n"
            )
            subprocess.run(
                ["openssl", "req", "-x509", "-newkey", "rsa:2048", "-sha256", "-nodes",
                 "-days", "1", "-keyout", str(key), "-out", str(cert), "-config", str(cfg)],
                check=True, capture_output=True, timeout=30,
            )
            ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            ctx.load_cert_chain(cert, key)
            stats = {"accepts": 0, "requests": 0}

            class TLSKeepAliveServer(http.server.ThreadingHTTPServer):
                def get_request(self):
                    conn, addr = super().get_request()
                    stats["accepts"] += 1
                    return ctx.wrap_socket(conn, server_side=True), addr

            class Handler(http.server.BaseHTTPRequestHandler):
                protocol_version = "HTTP/1.1"

                def log_message(self, *_args):
                    pass

                def do_GET(self):
                    stats["requests"] += 1
                    if self.path == "/redirect":
                        self.send_response(302)
                        self.send_header("Location", "https://evil.invalid/steal")
                        self.send_header("Content-Length", "0")
                        self.end_headers()
                        return
                    body = b"ok-r2"
                    self.send_response(200)
                    self.send_header("Content-Length", str(len(body)))
                    self.send_header("Connection", "keep-alive")
                    self.end_headers()
                    self.wfile.write(body)

                def do_PUT(self):
                    stats["requests"] += 1
                    n = int(self.headers.get("Content-Length", "0"))
                    data = self.rfile.read(n)
                    self.send_response(200)
                    self.send_header("ETag", f'"{hashlib.md5(data).hexdigest()}"')
                    self.send_header("Content-Length", "0")
                    self.send_header("Connection", "keep-alive")
                    self.end_headers()

            server = TLSKeepAliveServer(("127.0.0.1", 0), Handler)
            t = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True)
            t.start()
            self.addCleanup(server.shutdown)
            self.addCleanup(server.server_close)

            pool = mod._R2ConnectionPool(max_per_host=4)
            self.addCleanup(pool.close)
            base = f"https://127.0.0.1:{server.server_address[1]}"
            with mock.patch.dict(os.environ, {"SSL_CERT_FILE": str(cert), "NO_PROXY": "127.0.0.1", "no_proxy": "127.0.0.1"}):
                for i in range(6):
                    req = urllib.request.Request(f"{base}/obj/{i}", method="GET")
                    with pool.open(req, timeout=5.0) as resp:
                        self.assertEqual(resp.read(), b"ok-r2")
                # Streaming PUT with _ChunkedView reuses the same TLS socket too.
                payload = b"abcd" * 512
                put_req = mod._stream_body(urllib.request.Request(f"{base}/put", method="PUT"), payload)
                with pool.open(put_req, timeout=5.0) as resp:
                    self.assertEqual(resp.status, 200)
                    self.assertEqual(resp.headers.get("ETag"), f'"{hashlib.md5(payload).hexdigest()}"')
                    resp.read()
                # 302 must never be followed; raises HTTPError.
                with self.assertRaises(urllib.error.HTTPError) as err:
                    pool.open(urllib.request.Request(f"{base}/redirect", method="GET"), timeout=5.0)
                self.assertEqual(err.exception.code, 302)

            self.assertEqual(stats["requests"], 8)
            self.assertEqual(stats["accepts"], 1, "8 HTTPS requests must reuse 1 TLS socket")
            self.assertEqual(pool.stats(), {"opened": 1, "reused": 7})


class SelectPackageTestsWave2(unittest.TestCase):
    def test_global_inputs_set_matches_tuple(self) -> None:
        self.assertEqual(sel._GLOBAL_INPUTS_SET, frozenset(sel.GLOBAL_INPUTS))


class Wave155NightlyVersionHandoffAndAscParallelTests(unittest.TestCase):
    def test_nightly_version_check_build_reads_feeds_concurrently(self) -> None:
        import xml.etree.ElementTree as ET

        nv = _load_hyphenated("wave155_nightly_version", "nightly_version.py")
        barrier = threading.Barrier(3)

        def fake_read(source: str):
            barrier.wait(timeout=5.0)
            if source == "optional-missing":
                raise nv.Missing("404")
            return ET.fromstring(
                '<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">'
                "<channel><item><sparkle:version>100</sparkle:version></item></channel></rss>"
            )

        with mock.patch.object(nv, "read_feed", side_effect=fake_read), mock.patch("builtins.print"):
            self.assertFalse(nv.check_build("200", ["feed-a", "feed-b"], optional_feeds=("optional-missing",)))

    def test_nightly_next_same_sha_run_reads_candidate_jobs_concurrently(self) -> None:
        ssr = _load_hyphenated("wave155_same_sha_run", "nightly_next_same_sha_run.py")
        sha = "a" * 40
        barrier = threading.Barrier(2)

        def fake_api(path: str):
            if "/actions/workflows/nightly.yml/runs?" in path:
                return {
                    "workflow_runs": [
                        {"id": 10, "head_sha": sha, "head_branch": "nightly-next"},
                        {"id": 20, "head_sha": sha, "head_branch": "nightly-next"},
                    ]
                }
            barrier.wait(timeout=5.0)
            if "/runs/20/jobs" in path:
                return {"jobs": [{"name": "nightly-next-one", "steps": [{"name": ssr.APPCAST, "conclusion": "success"}]}]}
            return {"jobs": []}

        with mock.patch.object(ssr, "api", side_effect=fake_api):
            self.assertEqual(ssr.find("o/r", sha, "99", True), "published 20")

    def test_nightly_next_head_handoff_checks_runs_concurrently(self) -> None:
        hh = _load_hyphenated("wave155_head_handoff", "nightly_next_head_handoff.py")
        sha = "b" * 40
        barrier = threading.Barrier(2)

        def fake_api(path: str):
            return {
                "workflow_runs": [
                    {"id": 11, "head_sha": sha, "head_branch": "nightly-next"},
                    {"id": 22, "head_sha": sha, "head_branch": "nightly-next"},
                ]
            }

        def fake_state(_repo: str, _rid: int) -> str:
            barrier.wait(timeout=5.0)
            return "duplicate"

        with mock.patch.object(hh, "api", side_effect=fake_api), \
                mock.patch.object(hh, "run_state", side_effect=fake_state):
            self.assertEqual(hh.find("o/r", sha, wait=0, poll=1), [11, 22])

    def test_asc_developer_id_app_lookup_overlaps_all_three_gets(self) -> None:
        import datetime as dt

        asc = _load_hyphenated("wave155_asc_dev_id", "asc_developer_id_app.py")
        barrier = threading.Barrier(3)

        def fake_asc(method: str, path: str, body=None):
            self.assertEqual(method, "GET")
            barrier.wait(timeout=5.0)
            if path.startswith("/v1/bundleIds"):
                return 200, {"data": [{"id": "B1", "attributes": {"identifier": "com.cmuxterm.app.next"}}]}
            if path.startswith("/v1/certificates"):
                return 200, {"data": [{"id": "C1", "attributes": {"expirationDate": "2031-01-01T00:00:00.000+0000"}}]}
            return 200, {"data": [{"id": "P1", "attributes": {"name": "prof", "profileState": "ACTIVE"}}]}

        bundle, certs, profs = asc.lookup(
            fake_asc, "com.cmuxterm.app.next", "prof", dt.datetime(2026, 6, 1, tzinfo=dt.timezone.utc)
        )
        self.assertEqual(bundle["id"], "B1")
        self.assertEqual([c["id"] for c in certs], ["C1"])
        self.assertEqual([p["id"] for p in profs], ["P1"])

    def test_screen_sharing_helper_record_hashes_zip_once_only(self) -> None:
        import argparse
        import json as _json

        shr = _load_hyphenated("wave155_screen_helper", "screen_sharing_helper_release.py")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            z = root / "helper.zip"
            z.write_bytes(b"zip-payload" * 1024)
            out = root / "helper.json"
            hash_calls = []
            real_sha = shr.sha256_file

            def counting_sha(path: Path) -> str:
                hash_calls.append(path)
                return real_sha(path)

            args = argparse.Namespace(
                key="0123456789abcdef",
                commit="a" * 40,
                helper=str(root / "dummy.app"),
                team=shr.TEAM,
                zip=str(z),
                out=str(out),
            )
            with mock.patch.object(shr, "check_helper", return_value=shr.requirement(shr.BUNDLE_ID, shr.TEAM)), \
                    mock.patch.object(shr, "sha256_file", side_effect=counting_sha):
                self.assertEqual(shr.record(args), 0)
            self.assertEqual(len(hash_calls), 1)
            doc = _json.loads(out.read_text())
            self.assertEqual(doc["sha256"], hashlib.sha256(z.read_bytes()).hexdigest())


if __name__ == "__main__":
    unittest.main()
