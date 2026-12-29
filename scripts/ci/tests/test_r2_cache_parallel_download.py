#!/usr/bin/env python3
"""Unit tests for parallel HTTP Range downloads in r2-cache.sh bucket_fetch()."""
from __future__ import annotations

import hashlib
import http.server
import os
import re
import subprocess
import tarfile
import tempfile
import threading
import unittest
from pathlib import Path

R2_CACHE = Path(__file__).resolve().parents[1] / "r2-cache.sh"
RANGE_RE = re.compile(r"^bytes=(\d+)-(\d+)$")


class _RangeServer:
    def __init__(self, payload: bytes, *, support_ranges: bool = True, fail_if_match: bool = False) -> None:
        self.payload = payload
        self.etag = '"' + hashlib.md5(payload).hexdigest() + '"'
        self.support_ranges = support_ranges
        self.fail_if_match = fail_if_match
        self.lock = threading.Lock()
        self.head_count = 0
        self.range_requests: list[tuple[int, int]] = []
        self.full_get_count = 0
        self.if_match_seen: list[str] = []

        outer = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_HEAD(self):
                if not self.path.endswith(".tar.gz"):
                    self.send_response(404)
                    self.end_headers()
                    return
                with outer.lock:
                    outer.head_count += 1
                self.send_response(200)
                self.send_header("Content-Length", str(len(outer.payload)))
                self.send_header("ETag", outer.etag)
                if outer.support_ranges:
                    self.send_header("Accept-Ranges", "bytes")
                self.end_headers()

            def do_GET(self):
                if not self.path.endswith(".tar.gz"):
                    self.send_response(404)
                    self.end_headers()
                    return
                rng = self.headers.get("Range")
                ifm = self.headers.get("If-Match")
                if rng and outer.support_ranges:
                    m = RANGE_RE.match(rng.strip())
                    if not m:
                        self.send_response(416)
                        self.end_headers()
                        return
                    with outer.lock:
                        if ifm:
                            outer.if_match_seen.append(ifm)
                        if outer.fail_if_match:
                            self.send_response(412)
                            self.end_headers()
                            return
                        s, e = int(m.group(1)), int(m.group(2))
                        outer.range_requests.append((s, e))
                    chunk = outer.payload[s : e + 1]
                    self.send_response(206)
                    self.send_header("Content-Range", f"bytes {s}-{e}/{len(outer.payload)}")
                    self.send_header("Content-Length", str(len(chunk)))
                    self.send_header("ETag", outer.etag)
                    self.end_headers()
                    self.wfile.write(chunk)
                    return
                with outer.lock:
                    outer.full_get_count += 1
                self.send_response(200)
                self.send_header("Content-Length", str(len(outer.payload)))
                self.send_header("ETag", outer.etag)
                self.end_headers()
                self.wfile.write(outer.payload)

        self._srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self._srv.daemon_threads = True
        self.port = self._srv.server_address[1]
        self._thread = threading.Thread(target=self._srv.serve_forever, daemon=True)
        self._thread.start()

    def close(self) -> None:
        self._srv.shutdown()
        self._srv.server_close()
        self._thread.join(timeout=2.0)


def _make_tar_gz(tmp: Path, size_bytes: int = 320 * 1024) -> tuple[bytes, bytes]:
    raw_file = tmp / "payload.bin"
    raw = os.urandom(size_bytes)
    raw_file.write_bytes(raw)
    tar_path = tmp / "obj.tar.gz"
    with tarfile.open(tar_path, "w:gz") as tf:
        tf.add(raw_file, arcname="payload.bin")
    return tar_path.read_bytes(), raw


class R2CacheParallelDownloadTests(unittest.TestCase):
    def _run_restore(self, port: int, dst: Path, extra_env: dict[str, str]) -> subprocess.CompletedProcess:
        env = {
            "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
            "HOME": str(dst.parent),
            "RUNNER_OS": "TestOS",
            "RUNNER_ARCH": "TestArch",
            "CI_CACHE_R2_PUBLIC_URL": f"http://127.0.0.1:{port}",
            "CMUX_LAN_CACHE": "0",
            **extra_env,
        }
        return subprocess.run(
            ["bash", str(R2_CACHE), "restore", str(dst), "k-par"],
            env=env,
            capture_output=True,
            text=True,
            timeout=30,
            check=False,
        )

    def test_parallel_range_download_restores_exact_bytes_with_etag_if_match(self) -> None:
        with tempfile.TemporaryDirectory(prefix="r2par-") as td:
            root = Path(td)
            archive_bytes, raw = _make_tar_gz(root)
            srv = _RangeServer(archive_bytes, support_ranges=True)
            self.addCleanup(srv.close)

            dst = root / "out"
            res = self._run_restore(
                srv.port,
                dst,
                {
                    "R2_CACHE_DOWNLOAD_PARTS": "4",
                    "R2_CACHE_PARALLEL_MIN_BYTES": "65536",
                    "R2_CACHE_DOWNLOAD_PART_BYTES": "65536",
                },
            )
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            self.assertIn("r2-cache: restored k-par", res.stdout)
            self.assertEqual((dst / "payload.bin").read_bytes(), raw)
            self.assertGreaterEqual(len(srv.range_requests), 4)
            self.assertEqual(srv.full_get_count, 0)
            self.assertTrue(srv.if_match_seen and all(v == srv.etag for v in srv.if_match_seen))

    def test_parallel_range_download_works_under_fetch_timeout_wrapper(self) -> None:
        # run_with_timeout.py spawns child processes with stdin=DEVNULL; ensure
        # parallel range downloads succeed and never silently return empty on EOF.
        with tempfile.TemporaryDirectory(prefix="r2par-to-") as td:
            root = Path(td)
            archive_bytes, raw = _make_tar_gz(root)
            srv = _RangeServer(archive_bytes, support_ranges=True)
            self.addCleanup(srv.close)

            dst = root / "out"
            res = self._run_restore(
                srv.port,
                dst,
                {
                    "CI_CACHE_R2_RESTORE_FETCH_TIMEOUT_SECONDS": "30",
                    "R2_CACHE_DOWNLOAD_PARTS": "4",
                    "R2_CACHE_PARALLEL_MIN_BYTES": "65536",
                    "R2_CACHE_DOWNLOAD_PART_BYTES": "65536",
                },
            )
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            self.assertIn("r2-cache: restored k-par", res.stdout)
            self.assertEqual((dst / "payload.bin").read_bytes(), raw)
            self.assertGreaterEqual(len(srv.range_requests), 4)
            self.assertEqual(srv.full_get_count, 0)

    def test_falls_back_cleanly_on_etag_412_no_ranges_and_opt_out(self) -> None:
        with tempfile.TemporaryDirectory(prefix="r2fb-") as td:
            root = Path(td)
            archive_bytes, raw = _make_tar_gz(root)

            # 1. Server returns 412 on If-Match -> falls back cleanly to single-stream GET.
            srv412 = _RangeServer(archive_bytes, support_ranges=True, fail_if_match=True)
            self.addCleanup(srv412.close)
            dst1 = root / "out1"
            r1 = self._run_restore(
                srv412.port,
                dst1,
                {
                    "R2_CACHE_DOWNLOAD_PARTS": "4",
                    "R2_CACHE_PARALLEL_MIN_BYTES": "65536",
                    "R2_CACHE_DOWNLOAD_PART_BYTES": "65536",
                },
            )
            self.assertEqual(r1.returncode, 0, r1.stdout + r1.stderr)
            self.assertEqual((dst1 / "payload.bin").read_bytes(), raw)
            self.assertEqual(srv412.full_get_count, 1)

            # 2. Server does not advertise Accept-Ranges -> falls back cleanly to single-stream GET.
            srv_no_rng = _RangeServer(archive_bytes, support_ranges=False)
            self.addCleanup(srv_no_rng.close)
            dst2 = root / "out2"
            r2 = self._run_restore(
                srv_no_rng.port,
                dst2,
                {
                    "R2_CACHE_DOWNLOAD_PARTS": "4",
                    "R2_CACHE_PARALLEL_MIN_BYTES": "65536",
                    "R2_CACHE_DOWNLOAD_PART_BYTES": "65536",
                },
            )
            self.assertEqual(r2.returncode, 0, r2.stdout + r2.stderr)
            self.assertEqual((dst2 / "payload.bin").read_bytes(), raw)
            self.assertEqual(srv_no_rng.range_requests, [])
            self.assertEqual(srv_no_rng.full_get_count, 1)

            # 3. R2_CACHE_DOWNLOAD_PARTS=1 skips HEAD and uses single-stream GET directly.
            srv_off = _RangeServer(archive_bytes, support_ranges=True)
            self.addCleanup(srv_off.close)
            dst3 = root / "out3"
            r3 = self._run_restore(srv_off.port, dst3, {"R2_CACHE_DOWNLOAD_PARTS": "1"})
            self.assertEqual(r3.returncode, 0, r3.stdout + r3.stderr)
            self.assertEqual((dst3 / "payload.bin").read_bytes(), raw)
            self.assertEqual(srv_off.head_count, 0)
            self.assertEqual(srv_off.range_requests, [])
            self.assertEqual(srv_off.full_get_count, 1)


if __name__ == "__main__":
    unittest.main()
