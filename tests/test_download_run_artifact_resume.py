#!/usr/bin/env python3
"""scripts/ci/download-run-artifact.py --resume-dir against a real HTTP server that cuts off, goes silent, or trickles.

17 Nightly runs (12-20..26) lost a 653 MB delta basis this way: 1.0 to 1.7 GB came in per 300 s, but each try was killed
after 120 s and the next one started from zero.
"""
import concurrent.futures
import hashlib
import http.server
import math
import multiprocessing
import io
import json
import os
import re
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import zipfile
from pathlib import Path
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind, a macOS Local Network ask: tests/test_python_http_server_no_lookup.py
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind (Local Network prompt): tools/test_python_http_server_no_lookup.py

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/ci/download-run-artifact.py"


class Store(http.server.ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self, body: bytes) -> None:
        super().__init__(("127.0.0.1", 0), Handler)
        self.body, self.digest, self.artifact_id = body, hashlib.sha256(body).hexdigest(), 7
        self.mode, self.served, self.requests, self.lock = "good", 0, 0, threading.Lock()
        self.closing = threading.Event()


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server: Store

    def log_message(self, *args) -> None:
        pass

    def do_GET(self) -> None:
        store, base = self.server, f"http://127.0.0.1:{self.server.server_address[1]}"
        if "/actions/runs/" in self.path:
            answer = json.dumps({"total_count": 1, "artifacts": [{
                "id": store.artifact_id, "name": "app", "expired": False, "size_in_bytes": len(store.body),
                "digest": f"sha256:{store.digest}", "created_at": "2026-12-26T00:00:00Z",
                "archive_download_url": f"{base}/redirect"}]}).encode()
            self.send_response(200)
            self.send_header("Content-Length", str(len(answer)))
            self.end_headers()
            self.wfile.write(answer)
            return
        if self.path == "/redirect":
            self.send_response(302)
            self.send_header("Location", f"{base}/blob")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        lo, hi = map(int, re.fullmatch(r"bytes=(\d+)-(\d+)", self.headers["Range"]).groups())
        with store.lock:
            store.requests += 1
            first = store.requests == 1
            fresh = store.requests <= 3  # one request for each of the three ranges; after that not a byte
        self.send_response(206)
        self.send_header("Content-Length", str(hi + 1 - lo))
        self.send_header("Content-Range", f"bytes {lo}-{hi}/{len(store.body)}")
        self.end_headers()
        data, half = store.body[lo:hi + 1], (hi + 1 - lo) // 2
        if store.mode == "cut" and len(data) > 1 << 20:
            self.send(data[:half])
            self.close_connection = True
            self.connection.shutdown(socket.SHUT_RDWR)  # close() alone leaves it open: rfile holds it
        elif store.mode == "silent":
            if fresh:
                self.send(data[:half])
            store.closing.wait(60)
        elif store.mode == "trickle" and first:
            while data and not store.closing.wait(0.1):
                self.send(data[:512])
                data = data[512:]
        elif store.mode == "slow":
            while data and not store.closing.wait(0.1):
                self.send(data[:1 << 18])
                data = data[1 << 18:]
        else:
            self.send(data)

    def send(self, data: bytes) -> None:
        try:
            self.wfile.write(data)
            self.wfile.flush()
        except OSError:
            return
        with self.server.lock:
            self.server.served += len(data)


class Resume(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.payload, packed = os.urandom(40 << 20), io.BytesIO()
        with zipfile.ZipFile(packed, "w") as bundle:
            bundle.writestr("app.bin", cls.payload)
        cls.body = packed.getvalue()

    def setUp(self) -> None:
        self.store = Store(self.body)
        threading.Thread(target=self.store.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True).start()
        tmp = tempfile.TemporaryDirectory()
        self.root = Path(tmp.name)
        self.addCleanup(tmp.cleanup)
        self.addCleanup(self.store.server_close)
        self.addCleanup(self.store.shutdown)
        self.addCleanup(self.store.closing.set)

    def run_download(self, deadline: float = 60, out: str = "out") -> tuple[subprocess.CompletedProcess, float]:
        env = {**os.environ, "GITHUB_API_URL": f"http://127.0.0.1:{self.store.server_address[1]}", "GH_TOKEN": "t",
               "GITHUB_REPOSITORY": "o/r", "GH_TOKEN_SPARES": "", "CMUX_ARTIFACT_RANGE_STALL_SECONDS": "0.4",
               "CMUX_ARTIFACT_SILENCE_SECONDS": "1.0"}
        started = time.monotonic()
        done = subprocess.run(
            [sys.executable, str(SCRIPT), "--name", "app", "--run-id", "1", "--out", str(self.root / out),
             "--resume-dir", str(self.root / "kept"), "--deadline", str(deadline)],
            env=env, capture_output=True, text=True, timeout=120)
        return done, time.monotonic() - started

    def assert_arrived(self, done: subprocess.CompletedProcess, out: str = "out") -> None:
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual((self.root / out / "app.bin").read_bytes(), self.payload)
        self.assertFalse((self.root / "kept/artifact.zip").exists())  # nothing is left once the files are out

    def test_a_server_that_cuts_off_halfway_costs_no_byte_twice(self) -> None:
        self.store.mode = "cut"
        done, _ = self.run_download()
        self.assert_arrived(done)
        self.assertLess(self.store.served, len(self.body) * 1.1)

    def test_a_silent_server_ends_the_download_and_the_next_one_goes_on(self) -> None:
        self.store.mode = "silent"
        done, took = self.run_download()
        self.assertNotEqual(done.returncode, 0)
        self.assertIn("no data for", done.stderr)
        self.assertLess(took, 20)
        self.assertFalse((self.root / "out/app.bin").exists())
        self.store.mode, self.store.served = "good", 0
        done, _ = self.run_download()
        self.assert_arrived(done)
        self.assertLess(self.store.served, len(self.body) * 0.6)

    def test_one_trickling_connection_is_replaced(self) -> None:
        self.store.mode = "trickle"
        done, took = self.run_download()
        self.assert_arrived(done)
        self.assertLess(took, 20)

    def test_the_deadline_ends_a_moving_download_and_keeps_it(self) -> None:
        self.store.mode = "slow"
        done, took = self.run_download(deadline=0.7)
        self.assertNotEqual(done.returncode, 0)
        self.assertIn("deadline", done.stderr)
        self.assertLess(took, 15)
        self.store.mode, self.store.served = "good", 0
        done, _ = self.run_download()
        self.assert_arrived(done)
        self.assertLess(self.store.served, len(self.body))

    def test_damaged_kept_bytes_are_dropped_and_fetched_once_from_zero(self) -> None:
        self.store.mode = "silent"
        self.run_download()
        with open(self.root / "kept/artifact.zip", "r+b") as kept:
            kept.write(b"damaged")
        self.store.mode, self.store.served = "good", 0
        done, _ = self.run_download()
        self.assert_arrived(done)
        self.assertIn("once more from zero", done.stderr)
        self.assertGreaterEqual(self.store.served, len(self.body))

    def test_a_server_with_the_wrong_bytes_fails_after_two_downloads(self) -> None:
        self.store.digest = "0" * 64
        done, _ = self.run_download()
        self.assertNotEqual(done.returncode, 0)
        self.assertFalse((self.root / "out/app.bin").exists())
        self.assertEqual(self.store.served, 2 * len(self.body))
        self.assertFalse((self.root / "kept/artifact.zip").exists())

    def test_what_another_artifact_left_is_not_used(self) -> None:
        self.store.mode = "silent"
        self.run_download()
        self.store.mode, self.store.served, self.store.artifact_id = "good", 0, 8
        done, _ = self.run_download()
        self.assert_arrived(done)
        self.assertEqual(self.store.served, len(self.body))
        self.assertNotIn("from zero", done.stderr)


def _available_cpus() -> int:
    try:
        raw = Path("/sys/fs/cgroup/cpu.max").read_text(encoding="utf-8").strip().split()
        if len(raw) == 2 and raw[0] != "max":
            quota, period = int(raw[0]), int(raw[1])
            if quota > 0 and period > 0:
                return max(1, math.ceil(quota / period))
    except OSError:
        pass
    try:
        if hasattr(os, "sched_getaffinity"):
            return max(1, len(os.sched_getaffinity(0)))
    except OSError:
        pass
    return max(1, os.cpu_count() or 1)


_RESUME_PRIORITY = {
    "test_damaged_kept_bytes_are_dropped_and_fetched_once_from_zero": 0,
    "test_a_silent_server_ends_the_download_and_the_next_one_goes_on": 1,
    "test_what_another_artifact_left_is_not_used": 2,
    "test_the_deadline_ends_a_moving_download_and_keeps_it": 3,
    "test_one_trickling_connection_is_replaced": 4,
}


def _run_one_case(item: tuple[str, str]):
    cls_name, method_name = item
    cls = globals()[cls_name]
    result = unittest.TestResult()
    cls(method_name).run(result)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _maybe_run_parallel() -> None:
    if (
        not set(sys.argv[1:]).issubset({"-v", "--verbose"})
        or os.environ.get("TEST_DOWNLOAD_RUN_ARTIFACT_RESUME_SERIAL") == "1"
        or threading.active_count() != 1
        or multiprocessing.current_process().daemon
        or not hasattr(os, "fork")
    ):
        return
    loader = unittest.defaultTestLoader
    work: list[tuple[str, str]] = [
        ("Resume", method) for method in loader.getTestCaseNames(Resume)
    ]
    workers = min(_available_cpus(), 8, len(work))
    if workers <= 1 or len(work) < 2:
        return
    work.sort(key=lambda item: (_RESUME_PRIORITY.get(item[1], 99), item[1]))
    started = time.monotonic()
    # Generate the 40 MiB zip fixture once in the parent so forked workers share it via COW.
    Resume.setUpClass()
    total_run = 0
    all_failures: list[tuple[str, str]] = []
    all_errors: list[tuple[str, str]] = []
    total_skipped = 0
    total_xfail = 0
    total_xpass = 0
    try:
        ctx = multiprocessing.get_context("fork")
        with concurrent.futures.ProcessPoolExecutor(max_workers=workers, mp_context=ctx) as pool:
            for ran, fails, errs, sk, xf, xp in pool.map(_run_one_case, work):
                total_run += ran
                all_failures.extend(fails)
                all_errors.extend(errs)
                total_skipped += sk
                total_xfail += xf
                total_xpass += xp
    finally:
        try:
            Resume.tearDownClass()
        finally:
            Resume.doClassCleanups()
    elapsed = time.monotonic() - started
    out = sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"ERROR: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err + ("" if err.endswith("\n") else "\n"))
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"FAIL: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err + ("" if err.endswith("\n") else "\n"))
    out.write("-" * 70 + "\n")
    out.write(f"Ran {total_run} test{'' if total_run == 1 else 's'} in {elapsed:.3f}s\n\n")
    infos = []
    ok = not all_failures and not all_errors and not total_xpass
    out.write("OK" if ok else "FAILED")
    if all_failures:
        infos.append(f"failures={len(all_failures)}")
    if all_errors:
        infos.append(f"errors={len(all_errors)}")
    if total_skipped:
        infos.append(f"skipped={total_skipped}")
    if total_xfail:
        infos.append(f"expected failures={total_xfail}")
    if total_xpass:
        infos.append(f"unexpected successes={total_xpass}")
    if infos:
        out.write(f" ({', '.join(infos)})")
    out.write("\n")
    out.flush()
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    _maybe_run_parallel()
    unittest.main()
