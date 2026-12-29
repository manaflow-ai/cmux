#!/usr/bin/env python3
"""Unit tests for parallel HTTP Range downloads in r2-cache.sh bucket_fetch()."""
from __future__ import annotations

import concurrent.futures
import hashlib
import http.server
import io
import os
import sys
import time
import re
import subprocess
import tarfile
import tempfile
import threading
import unittest
from pathlib import Path
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind (Local Network prompt): tools/test_python_http_server_no_lookup.py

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
        self._thread = threading.Thread(target=self._srv.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True)
        self._thread.start()

    def close(self) -> None:
        self._srv.shutdown()
        self._srv.server_close()
        self._thread.join(timeout=2.0)


_ARCHIVE_CACHE: dict[int, tuple[bytes, bytes]] = {}


def _make_tar_gz(tmp: Path, size_bytes: int = 320 * 1024) -> tuple[bytes, bytes]:
    cached = _ARCHIVE_CACHE.get(size_bytes)
    if cached is not None:
        return cached
    raw = os.urandom(size_bytes)
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w:gz") as tf:
        info = tarfile.TarInfo(name="payload.bin")
        info.size = len(raw)
        info.mode = 0o644
        tf.addfile(info, io.BytesIO(raw))
    result = (buf.getvalue(), raw)
    _ARCHIVE_CACHE[size_bytes] = result
    return result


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

            # Run all 3 independent fallback scenarios concurrently.
            srv412 = _RangeServer(archive_bytes, support_ranges=True, fail_if_match=True)
            self.addCleanup(srv412.close)
            srv_no_rng = _RangeServer(archive_bytes, support_ranges=False)
            self.addCleanup(srv_no_rng.close)
            srv_off = _RangeServer(archive_bytes, support_ranges=True)
            self.addCleanup(srv_off.close)
            dst1, dst2, dst3 = root / "out1", root / "out2", root / "out3"
            par_env = {
                "R2_CACHE_DOWNLOAD_PARTS": "4",
                "R2_CACHE_PARALLEL_MIN_BYTES": "65536",
                "R2_CACHE_DOWNLOAD_PART_BYTES": "65536",
            }
            with concurrent.futures.ThreadPoolExecutor(max_workers=3) as ex:
                f1 = ex.submit(self._run_restore, srv412.port, dst1, par_env)
                f2 = ex.submit(self._run_restore, srv_no_rng.port, dst2, par_env)
                f3 = ex.submit(self._run_restore, srv_off.port, dst3, {"R2_CACHE_DOWNLOAD_PARTS": "1"})
                r1, r2, r3 = f1.result(), f2.result(), f3.result()

            # 1. Server returns 412 on If-Match -> falls back cleanly to single-stream GET.
            self.assertEqual(r1.returncode, 0, r1.stdout + r1.stderr)
            self.assertEqual((dst1 / "payload.bin").read_bytes(), raw)
            self.assertEqual(srv412.full_get_count, 1)

            # 2. Server does not advertise Accept-Ranges -> falls back cleanly to single-stream GET.
            self.assertEqual(r2.returncode, 0, r2.stdout + r2.stderr)
            self.assertEqual((dst2 / "payload.bin").read_bytes(), raw)
            self.assertEqual(srv_no_rng.range_requests, [])
            self.assertEqual(srv_no_rng.full_get_count, 1)

            # 3. R2_CACHE_DOWNLOAD_PARTS=1 skips HEAD and uses single-stream GET directly.
            self.assertEqual(r3.returncode, 0, r3.stdout + r3.stderr)
            self.assertEqual((dst3 / "payload.bin").read_bytes(), raw)
            self.assertEqual(srv_off.head_count, 0)
            self.assertEqual(srv_off.range_requests, [])
            self.assertEqual(srv_off.full_get_count, 1)


def _run_pool_case(item: tuple[str, str]) -> tuple[str, str, int, list[tuple[str, str]], list[tuple[str, str]], list[tuple[str, str]]]:
    cls_name, method_name = item
    cls = globals()[cls_name]
    result = unittest.TestResult()
    cls(method_name).run(result)
    return (
        cls_name,
        method_name,
        result.testsRun,
        [(str(t), tb) for t, tb in result.failures],
        [(str(t), tb) for t, tb in result.errors],
        [(str(t), r) for t, r in result.skipped],
    )


def _run_parallel_main() -> bool:
    import multiprocessing as mp  # noqa: PLC0415
    if (
        len(sys.argv) > 1
        or os.environ.get("TEST_R2_CACHE_PARALLEL_DOWNLOAD_SERIAL") == "1"
        or sys.platform == "win32"
        or "fork" not in mp.get_all_start_methods()
    ):
        return False
    loader = unittest.defaultTestLoader
    items = [(R2CacheParallelDownloadTests.__name__, m) for m in loader.getTestCaseNames(R2CacheParallelDownloadTests)]
    workers = min(len(items), os.cpu_count() or 1, 4)
    if workers <= 1:
        return False
    _make_tar_gz(Path("."))  # pre-warm in-memory archive before fork
    t0 = time.monotonic()
    ctx = mp.get_context("fork")
    with ctx.Pool(processes=workers) as pool:
        rows = list(pool.imap_unordered(_run_pool_case, items, chunksize=1))
    dt = time.monotonic() - t0
    total = sum(r[2] for r in rows)
    fails = [f for r in rows for f in r[3]]
    errs = [e for r in rows for e in r[4]]
    skips = [s for r in rows for s in r[5]]
    for label, tb in fails + errs:
        sys.stderr.write(f"FAIL/ERROR: {label}\n{tb}\n")
    sys.stderr.write(f"Ran {total} tests in {dt:.3f}s\n\n")
    if fails or errs:
        sys.stderr.write(f"FAILED (failures={len(fails)}, errors={len(errs)})\n")
        sys.exit(1)
    suffix = f" (skipped={len(skips)})" if skips else ""
    sys.stderr.write(f"OK{suffix}\n")


    return True


if __name__ == "__main__":
    if not _run_parallel_main():
        unittest.main()
