#!/usr/bin/env python3
"""Exercise the uploader CLI and headers received after urllib processing."""
from __future__ import annotations

import concurrent.futures
from concurrent.futures import ThreadPoolExecutor
import hashlib
import math
import multiprocessing
import http.server
import json
import os
from pathlib import Path
import shutil
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind, a macOS Local Network ask: tests/test_python_http_server_no_lookup.py
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind (Local Network prompt): tools/test_python_http_server_no_lookup.py


ROOT = Path(__file__).resolve().parents[1]
UPLOADER = ROOT / "scripts/ci/upload-r2-object.py"
APPCASTS = ("appcast-arm64.xml", "appcast-x86_64.xml", "appcast-universal.xml", "appcast.xml")
BODY = b'<?xml version="1.0"?><rss><channel><title>Nightly</title></channel></rss>\n'
CACHE_CONTROL = "no-cache, no-store, must-revalidate"


def _usable_cpus() -> int:
    ci_dir = str(ROOT / "scripts" / "ci")
    if ci_dir not in sys.path:
        sys.path.insert(0, ci_dir)
    try:
        import ci_process_tree  # by name: one module object per file (tests/test_script_module_loads.py)
        return ci_process_tree.usable_cpus()
    except (ImportError, AttributeError):
        return os.cpu_count() or 4


class R2UploadRequestsTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        tls = tempfile.TemporaryDirectory()
        cls.addClassCleanup(tls.cleanup)
        root = Path(tls.name)
        cls.cert = root / "localhost.pem"
        key = root / "localhost.key"
        config = root / "openssl.cnf"
        config.write_text(
            "[req]\nprompt = no\ndistinguished_name = dn\nx509_extensions = ext\n"
            "[dn]\nCN = 127.0.0.1\n[ext]\nsubjectAltName = IP:127.0.0.1\n"
            "basicConstraints = critical,CA:TRUE\n"
            "keyUsage = critical,digitalSignature,keyEncipherment,keyCertSign\n"
            "extendedKeyUsage = serverAuth\nsubjectKeyIdentifier = hash\n"
            "authorityKeyIdentifier = keyid:always\n"
        )
        subprocess.run(
            ["openssl", "req", "-x509", "-newkey", "rsa:2048", "-sha256", "-nodes",
             "-days", "1", "-keyout", str(key), "-out", str(cls.cert), "-config", str(config)],
            check=True, capture_output=True, timeout=30,
        )
        cls.tls_context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        cls.tls_context.load_cert_chain(cls.cert, key)
        cls._base_env = {k: v for k, v in os.environ.items() if not k.startswith("AWS_")}
        cls._base_env.update(
            AWS_ACCESS_KEY_ID="AKIDEXAMPLE",
            AWS_SECRET_ACCESS_KEY="wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY",
            AWS_DEFAULT_REGION="auto",
            CMUX_R2_UPLOAD_AMZ_DATE="20260102T030405Z",
            NO_PROXY="127.0.0.1",
            no_proxy="127.0.0.1",
            PYTHONDONTWRITEBYTECODE="1",
            SSL_CERT_FILE=str(cls.cert),
        )
        cls._slow_cases: dict[str, tuple] = {}

    @classmethod
    def _get_slow_case(cls, name: str):
        cached = cls._slow_cases.get(name)
        if cached is not None:
            return cached
        with tempfile.TemporaryDirectory(prefix=f"r2-upload-slow-{name}-") as tmp_dir:
            _, outcome = cls._run_slow_case(name, Path(tmp_dir))
        cls._slow_cases[name] = outcome
        return outcome

    @classmethod
    def _run_slow_case(cls, name: str, work: Path):
        if True:
            env = dict(cls._base_env)
            if name == "slow_large_put":
                env["CMUX_R2_UPLOAD_IDLE_SECONDS"] = "0.6"
                env["CMUX_R2_UPLOAD_ATTEMPTS"] = "1"
                paced = 1.5  # 2.5 idle timeouts
                received = []

                class Handler(http.server.BaseHTTPRequestHandler):
                    def do_PUT(self):
                        remaining = int(self.headers["Content-Length"])
                        received.append(self.headers.get("Transfer-Encoding"))
                        body_buf = bytearray()
                        until = time.monotonic() + paced
                        while remaining:
                            piece = self.rfile.read(min(remaining, 256 << 10))
                            if not piece:
                                break
                            body_buf += piece
                            remaining -= len(piece)
                            if time.monotonic() < until:
                                time.sleep(0.05)
                        received.append(bytes(body_buf))
                        self.send_response(200)
                        self.send_header("Content-Length", "0")
                        self.end_headers()

                    def log_message(self, *_args):
                        pass

                server = http.server.HTTPServer(("127.0.0.1", 0), Handler, bind_and_activate=False)
                server.socket.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 64 << 10)
                server.server_bind()
                server.server_activate()
                server.socket = cls.tls_context.wrap_socket(server.socket, server_side=True)
                thread = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True)
                thread.start()
                try:
                    body = os.urandom(12 << 20)
                    path = work / "cmux.dmg"
                    path.write_bytes(body)
                    started = time.monotonic()
                    result = subprocess.run(
                        [sys.executable, str(UPLOADER), "--file", str(path),
                         "--endpoint-url", f"https://127.0.0.1:{server.server_port}", "--bucket", "cmux-binaries",
                         "--key", "nightly/cmux.dmg", "--cache-control", CACHE_CONTROL],
                        env=env, capture_output=True, text=True, timeout=30, stdin=subprocess.DEVNULL,
                    )
                    return name, (result, time.monotonic() - started, received, body)
                finally:
                    server.shutdown()
                    thread.join()
                    server.server_close()

            if name == "download_trickles":
                env.update(CMUX_R2_UPLOAD_RETRY_DELAY="0", CMUX_R2_UPLOAD_ATTEMPTS="2",
                           CMUX_R2_DOWNLOAD_ATTEMPT_SECONDS="0.4", CMUX_R2_DOWNLOAD_MIN_BYTES_PER_SECOND=str(1 << 40))

                class Handler(http.server.BaseHTTPRequestHandler):
                    def do_GET(self):
                        self.send_response(200)
                        self.send_header("Content-Length", str(1 << 30))
                        self.end_headers()
                        try:
                            for _ in range(100):
                                self.wfile.write(b"x")
                                self.wfile.flush()
                                time.sleep(0.02)
                        except OSError:
                            pass

                    def log_message(self, *_args):
                        pass

                server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
                server.daemon_threads = True
                server.socket = cls.tls_context.wrap_socket(server.socket, server_side=True)
                thread = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True)
                thread.start()
                try:
                    target = work / "downloaded"
                    started = time.monotonic()
                    result = subprocess.run(
                        [sys.executable, str(UPLOADER), "--endpoint-url", f"https://127.0.0.1:{server.server_port}",
                         "--bucket", "cmux-binaries", "--key", "nightly/appcast.xml", "--download-to", str(target)],
                        env=env, capture_output=True, text=True, timeout=15, stdin=subprocess.DEVNULL,
                    )
                    return name, (result, time.monotonic() - started, target.exists(), target.with_name("downloaded.partial").exists())
                finally:
                    server.shutdown()
                    thread.join()
                    server.server_close()

            if name == "download_never_starts":
                env.update(CMUX_R2_UPLOAD_RETRY_DELAY="0", CMUX_R2_UPLOAD_ATTEMPTS="2",
                           CMUX_R2_DOWNLOAD_ATTEMPT_SECONDS="0.4")

                class Handler(http.server.BaseHTTPRequestHandler):
                    def do_GET(self):
                        time.sleep(2)  # sleep-ok: a server whose answer never starts within the 0.4 s attempt deadline

                    def log_message(self, *_args):
                        pass

                server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
                server.daemon_threads = True
                server.socket = cls.tls_context.wrap_socket(server.socket, server_side=True)
                thread = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True)
                thread.start()
                try:
                    target = work / "downloaded"
                    started = time.monotonic()
                    result = subprocess.run(
                        [sys.executable, str(UPLOADER), "--endpoint-url", f"https://127.0.0.1:{server.server_port}",
                         "--bucket", "cmux-binaries", "--key", "nightly/appcast.xml", "--download-to", str(target)],
                        env=env, capture_output=True, text=True, timeout=15, stdin=subprocess.DEVNULL,
                    )
                    return name, (result, time.monotonic() - started)
                finally:
                    server.shutdown()
                    thread.join()
                    server.server_close()

            if name == "write_once_trickles":
                env.update(CMUX_R2_UPLOAD_RETRY_DELAY="0", CMUX_R2_UPLOAD_ATTEMPTS="2",
                           CMUX_R2_DOWNLOAD_ATTEMPT_SECONDS="0.4")
                gets = []

                class Handler(http.server.BaseHTTPRequestHandler):
                    def do_HEAD(self):
                        self.send_response(200)
                        self.send_header("Content-Length", str(len(BODY)))
                        self.end_headers()

                    def do_GET(self):
                        gets.append(self.path)
                        self.send_response(200)
                        if len(gets) > 1:
                            self.send_header("Content-Length", str(len(BODY)))
                            self.end_headers()
                            self.wfile.write(BODY)
                            return
                        self.send_header("Content-Length", str(1 << 30))
                        self.end_headers()
                        try:
                            for _ in range(100):
                                self.wfile.write(b"x")
                                self.wfile.flush()
                                time.sleep(0.02)
                        except OSError:
                            pass

                    def do_PUT(self):
                        raise AssertionError("an identical object is never written again")

                    def log_message(self, *_args):
                        pass

                server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
                server.daemon_threads = True
                server.socket = cls.tls_context.wrap_socket(server.socket, server_side=True)
                thread = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True)
                thread.start()
                try:
                    path = work / "appcast.xml"
                    path.write_bytes(BODY)
                    started = time.monotonic()
                    result = subprocess.run(
                        [sys.executable, str(UPLOADER), "--file", str(path),
                         "--endpoint-url", f"https://127.0.0.1:{server.server_port}", "--bucket", "cmux-binaries",
                         "--key", "nightly/appcast.xml", "--cache-control", CACHE_CONTROL, "--write-once"],
                        env=env, capture_output=True, text=True, timeout=15, stdin=subprocess.DEVNULL,
                    )
                    return name, (result, time.monotonic() - started, len(gets))
                finally:
                    server.shutdown()
                    thread.join()
                    server.server_close()

            raise AssertionError(f"unknown slow case {name}")



    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.env = dict(self._base_env)

    def upload(self, name="appcast.xml", *flags, endpoint="https://example.invalid", body=BODY):
        path = self.root / name
        path.write_bytes(body)
        return subprocess.run(
            [sys.executable, str(UPLOADER), "--file", str(path),
             "--endpoint-url", endpoint, "--bucket", "cmux-binaries",
             "--key", f"nightly/{name}", "--cache-control", CACHE_CONTROL, *flags],
            env=self.env, capture_output=True, text=True, timeout=10,
        )

    def dry_run(self, name, *flags):
        result = self.upload(name, "--dry-run-json", *flags)
        self.assertEqual(result.returncode, 0, result.stderr)
        request = json.loads(result.stdout)
        return request, {k.lower(): v for k, v in request["headers"].items()}

    def assert_upload_headers(self, headers, content_type):
        self.assertEqual(headers.get("content-type"), content_type)
        self.assertEqual(headers["cache-control"], CACHE_CONTROL)
        signed = headers["authorization"].split("SignedHeaders=", 1)[1].split(",", 1)[0].split(";")
        self.assertIn("content-type", signed)
        self.assertEqual(signed, sorted(signed))

    def _open_endpoint(self, existing=False, *, tls=True, redirects=None, put_status=200, read_statuses=None):
        requests = []
        pending = {method: list(codes) for method, codes in (read_statuses or {}).items()}

        class Handler(http.server.BaseHTTPRequestHandler):
            def record(self):
                body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
                requests.append((self.command, self.path, dict(self.headers.items()), body))
                if redirects and self.command in redirects and self.path != "/redirect-target":
                    code, target = redirects[self.command]
                    self.send_response(code)
                    self.send_header("Location", target)
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return
                status = 404 if self.command == "HEAD" and not existing else 200
                if self.command == "PUT":
                    status = put_status
                elif pending.get(self.command):
                    status = pending[self.command].pop(0)
                response = BODY if self.command == "GET" and status == 200 else b""
                self.send_response(status)
                self.send_header("ETag", '"etag-1"')
                self.send_header("Content-Length", str(len(response)))
                self.end_headers()
                self.wfile.write(response)

            do_PUT = do_GET = do_HEAD = record

            def log_message(self, *_args):
                pass

        server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
        if tls:
            server.socket = self.tls_context.wrap_socket(server.socket, server_side=True)
        thread = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True)
        thread.start()

        def stop():
            server.shutdown()
            thread.join()
            server.server_close()

        scheme = "https" if tls else "http"
        return f"{scheme}://127.0.0.1:{server.server_port}", requests, stop

    def start_endpoint(self, existing=False, *, tls=True, redirects=None, put_status=200, read_statuses=None):
        url, requests, stop = self._open_endpoint(
            existing=existing, tls=tls, redirects=redirects, put_status=put_status, read_statuses=read_statuses,
        )
        self.addCleanup(stop)
        return url, requests

    def start_flaky_endpoint(self, failures):
        """A bucket whose first PUTs fail: "503", "drop" (the connection closes
        with no answer, as a stalled write that timed out), or "lost" (the
        object is stored, then the connection closes before the answer)."""
        requests, stored, pending = [], {}, list(failures)

        class Handler(http.server.BaseHTTPRequestHandler):
            def record(self):
                body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
                requests.append((self.command, self.path))
                if self.command == "PUT" and pending:
                    failure = pending.pop(0)
                    if failure == "lost":
                        stored[self.path] = body
                    if failure == "other":
                        # Another publisher's bytes land, and this PUT's answer is lost.
                        stored[self.path] = b"other publisher\n"
                    if failure in ("drop", "lost", "other"):
                        self.close_connection = True
                        self.connection.close()
                        return
                    status, response = int(failure), b""
                elif self.command == "PUT":
                    if self.headers.get("If-None-Match") == "*" and self.path in stored:
                        status, response = 412, b""
                    else:
                        stored[self.path] = body
                        status, response = 200, b""
                elif self.path in stored:
                    status, response = 200, stored[self.path] if self.command == "GET" else b""
                else:
                    status, response = 404, b""
                self.send_response(status)
                self.send_header("ETag", '"etag-1"')
                self.send_header("Content-Length", str(len(response)))
                self.end_headers()
                self.wfile.write(response)

            do_PUT = do_GET = do_HEAD = record

            def log_message(self, *_args):
                pass

        server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
        server.socket = self.tls_context.wrap_socket(server.socket, server_side=True)
        thread = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True)
        thread.start()

        def stop():
            server.shutdown()
            thread.join()
            server.server_close()

        self.addCleanup(stop)
        return f"https://127.0.0.1:{server.server_port}", requests, stored

    def test_remote_preflight_needs_no_local_file_or_upload_metadata(self):
        endpoint, requests = self.start_endpoint(existing=True)
        expected = hashlib.sha256(BODY).hexdigest()
        base = [sys.executable, str(UPLOADER), "--endpoint-url", endpoint,
                "--bucket", "cmux-binaries", "--key", "nightly/appcast.xml",
                "--preflight-only", "--expected-sha256", expected]
        for extra in ([], ["--file", str(self.root / "missing-local.dmg")]):
            with self.subTest(extra=extra):
                requests.clear()
                result = subprocess.run(base + extra, env=self.env, capture_output=True, text=True, timeout=10)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(json.loads(result.stdout)["present"], True)
                self.assertEqual([r[0] for r in requests], ["HEAD", "GET"])

    def test_remote_preflight_retries_transient_reads_without_writing(self):
        self.env.update(CMUX_R2_UPLOAD_ATTEMPTS="3", CMUX_R2_UPLOAD_RETRY_DELAY="0")
        digest = hashlib.sha256(BODY).hexdigest()
        cases = (
            ({"HEAD": [503]}, digest, True, ["HEAD", "HEAD", "GET"], True),
            ({"GET": [429]}, digest, True, ["HEAD", "GET", "HEAD", "GET"], True),
            ({"HEAD": [503, 503, 503]}, digest, False, ["HEAD"] * 3, None),
            ({"HEAD": [403]}, digest, False, ["HEAD"], None),
            ({"HEAD": [404]}, digest, True, ["HEAD"], False),
            ({}, "0" * 64, False, ["HEAD", "GET"], None),
        )
        prepared = [(*case, *self.start_endpoint(existing=True, read_statuses=case[0])) for case in cases]

        def run_case(item):
            statuses, expected, success, methods, present, endpoint, requests = item
            result = subprocess.run(
                [sys.executable, str(UPLOADER), "--endpoint-url", endpoint,
                 "--bucket", "cmux-binaries", "--key", "nightly/appcast.xml",
                 "--preflight-only", "--expected-sha256", expected],
                env=self.env, capture_output=True, text=True, timeout=10, stdin=subprocess.DEVNULL,
            )
            return statuses, expected, success, methods, present, result, requests

        workers = min(4, max(2, _usable_cpus()))
        with ThreadPoolExecutor(max_workers=workers) as pool:
            outcomes = list(pool.map(run_case, prepared))
        for statuses, expected, success, methods, present, result, requests in outcomes:
            with self.subTest(statuses=statuses, expected=expected):
                self.assertEqual(result.returncode == 0, success, result.stderr)
                self.assertEqual([r[0] for r in requests], methods)
                if success:
                    self.assertEqual(json.loads(result.stdout)["present"], present)
                elif expected == digest:
                    self.assertEqual(result.stdout, "")
                else:
                    self.assertIn("immutable-r2-conflict", result.stdout)

    def test_readback_hashes_in_bounded_chunks_and_rejects_truncation(self):
        import importlib.util
        import io
        spec = importlib.util.spec_from_file_location("upload_r2_object", UPLOADER)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)

        class Response(io.BytesIO):
            def __init__(self, body, length):
                super().__init__(body)
                self.headers = {"Content-Length": str(length)}
                self.read_sizes = []

            def read(self, size=-1):
                self.read_sizes.append(size)
                if not 0 < size <= 1 << 20:
                    raise AssertionError("unbounded response read")
                return super().read(size)

        body = b"abcd" * ((3 << 20) // 4 + 1)
        response = Response(body, len(body))
        self.assertEqual(module._response_digest(response), hashlib.sha256(body).hexdigest())
        self.assertGreater(len(response.read_sizes), 3)
        with self.assertRaises(ConnectionError):
            module._response_digest(Response(body[:-1], len(body)))

    def test_readback_deadline_extends_only_for_size_and_measured_progress(self):
        import importlib.util
        from unittest import mock

        spec = importlib.util.spec_from_file_location("upload_r2_object", UPLOADER)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)

        # Virtual time: 100 bytes at a 4 B/s floor allow 25 seconds.
        # The initial 10-second alarm must still cut a trickle.
        for length, first, extends in (("100", 50, True), ("100", 1, False),
                                       (None, 50, False)):
            with self.subTest(length=length, first=first):
                clock = [0.0]
                handler = []
                alarms = []

                def install(_sig, callback):
                    handler[:] = [callback]
                    return None

                class Response:
                    headers = {} if length is None else {"Content-Length": length}

                    def __init__(self):
                        self.chunks = iter([b"x" * first, b"x" * (100 - first), b""])
                        self.reads = 0

                    def read1(self, size):
                        if not 0 < size <= 1 << 20:
                            raise AssertionError("unbounded read")
                        self.reads += 1
                        if self.reads == 2:
                            clock[0] = 10.0
                            handler[0](None, None)
                        return next(self.chunks)

                    read = read1

                with mock.patch.dict(os.environ, {
                        "CMUX_R2_DOWNLOAD_ATTEMPT_SECONDS": "10",
                        "CMUX_R2_DOWNLOAD_MIN_BYTES_PER_SECOND": "4",
                }), mock.patch.object(module.time, "monotonic", side_effect=lambda: clock[0]), \
                        mock.patch.object(module.signal, "signal", side_effect=install), \
                        mock.patch.object(module.signal, "setitimer",
                                          side_effect=lambda _kind, delay: alarms.append(delay)):
                    with module._read_back_deadline() as budget:
                        if extends:
                            self.assertEqual(module._response_digest(Response(), budget=budget),
                                             hashlib.sha256(b"x" * 100).hexdigest())
                        else:
                            with self.assertRaises(module.DownloadDeadline):
                                module._response_digest(Response(), budget=budget)
                self.assertEqual(alarms, [10.0, 10.0, 0] if extends else [10.0, 0])

    def test_transient_failures_are_retried(self):
        # Run 40629788539: one PUT's "write operation timed out" failed the
        # whole cmux-tui tree publication.
        self.env["CMUX_R2_UPLOAD_RETRY_DELAY"] = "0"
        cases = [(failures, flags) for failures in (["503"], ["drop"], ["drop", "503", "429"])
                 for flags in ((), ("--write-once",))]
        path = self.root / "appcast.xml"
        path.write_bytes(BODY)

        prepared = [
            (failures, flags, *self.start_flaky_endpoint(failures))
            for failures, flags in cases
        ]

        def run_case(item):
            failures, flags, endpoint, requests, stored = item
            result = subprocess.run(
                [sys.executable, str(UPLOADER), "--file", str(path),
                 "--endpoint-url", endpoint, "--bucket", "cmux-binaries",
                 "--key", "nightly/appcast.xml", "--cache-control", CACHE_CONTROL, *flags],
                env=self.env, capture_output=True, text=True, timeout=10, stdin=subprocess.DEVNULL,
            )
            return failures, flags, result, requests, stored

        workers = min(4, max(2, _usable_cpus()))
        with ThreadPoolExecutor(max_workers=workers) as pool:
            outcomes = list(pool.map(run_case, prepared))
        for failures, flags, result, requests, stored in outcomes:
            with self.subTest(failures=failures, flags=flags):
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn("Uploaded", result.stdout)
                self.assertEqual(stored, {"/cmux-binaries/nightly/appcast.xml": BODY})
                self.assertEqual([r[0] for r in requests].count("PUT"), len(failures) + 1)
                self.assertIn(f"attempt 1 of 4 failed", result.stderr)

    def test_dmg_put_timing_separates_setup_socket_and_response(self):
        import importlib.util
        import io
        from unittest import mock

        spec = importlib.util.spec_from_file_location("upload_r2_object", UPLOADER)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        clock = [0.0]
        args = mock.Mock(write_once=True, key="nightly-next/cmux-nightly-next-macos-arm64-10.dmg",
                         endpoint_url="https://example.invalid", bucket="bucket",
                         cache_control=CACHE_CONTROL, content_type="application/x-apple-diskimage")
        body = b"a" * (1 << 20) + b"b"

        def absent(*_args, **_kwargs):
            clock[0] += 1
            return False

        def send(request, *, timeout):
            clock[0] += 2
            chunks = iter(request.data)
            self.assertEqual(next(chunks), body[:-1])
            clock[0] += 3
            self.assertEqual(next(chunks), body[-1:])
            clock[0] += 4
            self.assertEqual(list(chunks), [])
            clock[0] += 5
            return mock.MagicMock()

        log = io.StringIO()
        with mock.patch.dict(os.environ, self.env), mock.patch.object(sys, "stdout", io.StringIO()), \
                mock.patch.object(sys, "stderr", log), \
                mock.patch.object(module.time, "monotonic", side_effect=lambda: clock[0]), \
                mock.patch.object(module, "_read_existing_object", side_effect=absent), \
                mock.patch.object(module, "_open_signed_request", side_effect=send):
            timing = module._DmgPutTiming()
            module._upload_once(args, body, self.env["CMUX_R2_UPLOAD_AMZ_DATE"], hashlib.sha256(body).hexdigest(), timing)
            timing.report(args.key, 1, len(body))
        self.assertEqual(log.getvalue(), f"R2 DMG {args.key} attempt=1 preflight=1.000s setup=2.000s "
                         "send=7.000s response=5.000s sent=1048577/1048577 slowest_completed_chunk=4.000s\n")

    def test_dmg_put_timing_reports_lost_response_then_only_preflight(self):
        self.env["CMUX_R2_UPLOAD_RETRY_DELAY"] = "0"
        endpoint, requests, stored = self.start_flaky_endpoint(["503", "lost"])
        name = "cmux-nightly-next-macos-arm64-10.dmg"
        result = self.upload(name, "--write-once", endpoint=endpoint)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([r[0] for r in requests], ["HEAD", "PUT", "HEAD", "PUT", "HEAD", "GET"])
        self.assertEqual(stored, {f"/cmux-binaries/nightly/{name}": BODY})
        lines = [line for line in result.stderr.splitlines() if line.startswith("R2 DMG ")]
        self.assertEqual(len(lines), 3, result.stderr)
        for attempt, line in enumerate(lines, 1):
            self.assertIn(f"attempt={attempt} preflight=", line)
            self.assertIn(f"sent={len(BODY) if attempt < 3 else 0}/{len(BODY)} ", line)
            self.assertEqual(" response=" in line, attempt < 3)
        self.assertNotIn(self.env["AWS_ACCESS_KEY_ID"], result.stderr)
        self.assertNotIn(self.env["AWS_SECRET_ACCESS_KEY"], result.stderr)
        self.assertNotIn("R2 DMG ", self.upload(name + ".signature.json", "--write-once", endpoint=endpoint).stderr)

    def test_a_slow_large_put_is_bounded_by_idle_gaps_not_total_time(self):
        result, elapsed, received, body = self._get_slow_case("slow_large_put")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertGreater(elapsed, 2 * 0.6)
        self.assertEqual(received, [None, body])

    def test_a_write_once_put_that_landed_unanswered_reads_as_present(self):
        self.env["CMUX_R2_UPLOAD_RETRY_DELAY"] = "0"
        endpoint, requests, stored = self.start_flaky_endpoint(["lost"])
        result = self.upload("appcast.xml", "--write-once", endpoint=endpoint)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Already present with matching digest", result.stdout)
        self.assertEqual([r[0] for r in requests], ["HEAD", "PUT", "HEAD", "GET"])

    def test_a_write_once_retry_never_accepts_another_publishers_bytes(self):
        self.env["CMUX_R2_UPLOAD_RETRY_DELAY"] = "0"
        for flags, code in (((), 1), (("--conflict-exit-code", "75"), 75)):
            with self.subTest(flags=flags):
                endpoint, requests, stored = self.start_flaky_endpoint(["other"])
                result = self.upload("appcast.xml", "--write-once", *flags, endpoint=endpoint)
                self.assertEqual(result.returncode, code, result.stderr)
                self.assertEqual(stored, {"/cmux-binaries/nightly/appcast.xml": b"other publisher\n"})
                self.assertEqual([r[0] for r in requests].count("PUT"), 1)
                if not flags:
                    self.assertIn("immutable-r2-conflict", result.stdout)

    def test_a_download_that_trickles_is_cut_at_its_deadline(self):
        result, elapsed, target_exists, partial_exists = self._get_slow_case("download_trickles")
        self.assertNotEqual(result.returncode, 0)
        self.assertLess(elapsed, 8)
        self.assertIn("too slow", result.stderr)
        self.assertFalse(target_exists)
        self.assertFalse(partial_exists)

    def test_a_download_whose_answer_never_starts_is_cut_at_its_deadline(self):
        result, elapsed = self._get_slow_case("download_never_starts")
        self.assertNotEqual(result.returncode, 0)
        self.assertLess(elapsed, 5)
        self.assertIn("too slow", result.stderr)

    def test_a_write_once_read_back_that_trickles_is_cut_and_retried(self):
        result, elapsed, get_count = self._get_slow_case("write_once_trickles")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertLess(elapsed, 8)
        self.assertIn("too slow", result.stderr)
        self.assertIn("Already present with matching digest", result.stdout)
        self.assertEqual(get_count, 2)

    def test_the_deadline_is_not_swallowed_by_a_connect_over_several_addresses(self):
        # socket.create_connection tries each resolved address and catches
        # OSError between them: a deadline raised as one would be lost there.
        import importlib.util
        import socket
        import unittest.mock

        spec = importlib.util.spec_from_file_location("upload_r2_object", UPLOADER)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        self.assertFalse(issubclass(module.DownloadDeadline, OSError))
        addresses = [(socket.AF_INET, socket.SOCK_STREAM, 6, "", ("127.0.0.1", 1))] * 2
        tried = []

        def connect(_self, _address):
            tried.append(_address)
            raise module.DownloadDeadline("deadline")

        with unittest.mock.patch("socket.getaddrinfo", return_value=addresses), \
                unittest.mock.patch("socket.socket.connect", connect):
            with self.assertRaises(module.DownloadDeadline):
                socket.create_connection(("r2.invalid", 443), timeout=1)
        self.assertEqual(len(tried), 1, "the deadline stops the connect at the first address")

    def test_a_failed_download_keeps_the_destination(self):
        self.env["CMUX_R2_UPLOAD_RETRY_DELAY"] = "0"
        endpoint, requests, stored = self.start_flaky_endpoint([])
        target = self.root / "downloaded"
        target.write_bytes(b"earlier\n")
        result, _ = self.download(endpoint, key="nightly/missing.xml")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(target.read_bytes(), b"earlier\n")

    def test_retries_are_bounded_and_permanent_errors_are_not_retried(self):
        self.env["CMUX_R2_UPLOAD_RETRY_DELAY"] = "0"
        endpoint, requests, stored = self.start_flaky_endpoint(["503"] * 6)
        result = self.upload("appcast.xml", endpoint=endpoint)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual([r[0] for r in requests].count("PUT"), 4)
        self.assertIn("R2 upload failed: HTTP 503", result.stderr)
        endpoint, requests, stored = self.start_flaky_endpoint(["403"])
        result = self.upload("appcast.xml", endpoint=endpoint)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual([r[0] for r in requests].count("PUT"), 1)
        self.assertIn("R2 upload failed: HTTP 403", result.stderr)

    def download(self, endpoint, key="nightly/appcast.xml"):
        target = self.root / "downloaded"
        result = subprocess.run(
            [sys.executable, str(UPLOADER), "--endpoint-url", endpoint, "--bucket", "cmux-binaries",
             "--key", key, "--download-to", str(target)],
            env=self.env, capture_output=True, text=True, timeout=10,
        )
        return result, target

    def test_download_reads_the_object_from_r2_whole_or_not_at_all(self):
        # Run 40637082673: files.cmux.com served a kept publication's 31 MB
        # binary at 4-35 KB/s and the publish job failed after 20 minutes.
        self.env["CMUX_R2_UPLOAD_RETRY_DELAY"] = "0"
        endpoint, requests, stored = self.start_flaky_endpoint([])
        stored["/cmux-binaries/nightly/appcast.xml"] = BODY
        result, target = self.download(endpoint)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(target.read_bytes(), BODY)
        self.assertEqual([r[0] for r in requests], ["GET"])
        result, target = self.download(endpoint, key="nightly/missing.xml")
        self.assertEqual(result.returncode, 22, "a missing object exits like curl --fail")
        self.assertFalse(target.with_name("downloaded.partial").exists())
        self.assertEqual([r[0] for r in requests], ["GET", "GET"], "a 404 is not retried")

    def test_download_retries_a_dropped_read(self):
        self.env["CMUX_R2_UPLOAD_RETRY_DELAY"] = "0"
        drops = []

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                drops.append(self.path)
                self.send_response(200)
                self.send_header("Content-Length", str(len(BODY)))
                self.end_headers()
                # The first answer stops halfway, as a stalled transfer does.
                self.wfile.write(BODY if len(drops) > 1 else BODY[: len(BODY) // 2])
                if len(drops) == 1:
                    self.close_connection = True

            def log_message(self, *_args):
                pass

        server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
        server.socket = self.tls_context.wrap_socket(server.socket, server_side=True)
        thread = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True)
        thread.start()
        self.addCleanup(lambda: (server.shutdown(), thread.join(), server.server_close()))
        result, target = self.download(f"https://127.0.0.1:{server.server_port}")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(target.read_bytes(), BODY)
        self.assertEqual(len(drops), 2)
        self.assertIn("attempt 1 of 4 failed", result.stderr)

    def test_plaintext_endpoints_are_rejected_before_sending_credentials(self):
        endpoint, requests = self.start_endpoint(tls=False)
        self.env["AWS_SESSION_TOKEN"] = "example-session-token"
        for flags in ((), ("--write-once",), ("--dry-run-json",)):
            with self.subTest(flags=flags):
                result = self.upload("appcast.xml", *flags, endpoint=endpoint)
                self.assertEqual(requests, [], "No signed request may reach a plaintext endpoint")
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("HTTPS", result.stderr)

    def test_signed_requests_never_follow_redirects(self):
        self.env["AWS_SESSION_TOKEN"] = "example-session-token"
        path = self.root / "appcast.xml"
        path.write_bytes(BODY)
        env = dict(self.env)
        cases = [
            (target_kind, method, code)
            for target_kind in ("https", "http", "same-origin")
            for method in ("HEAD", "GET", "PUT")
            for code in (301, 302, 303, 307, 308)
        ]

        def run_case(case):
            target_kind, method, code = case
            collector, collected, stop_collector = self._open_endpoint(existing=True, tls=target_kind != "http")
            try:
                target = "/redirect-target" if target_kind == "same-origin" else collector + "/redirect-target"
                endpoint, requests, stop_endpoint = self._open_endpoint(
                    existing=True, redirects={method: (code, target)},
                )
                try:
                    flags = () if method == "PUT" else ("--write-once",)
                    result = subprocess.run(
                        [sys.executable, str(UPLOADER), "--file", str(path),
                         "--endpoint-url", endpoint, "--bucket", "cmux-binaries",
                         "--key", "nightly/appcast.xml", "--cache-control", CACHE_CONTROL, *flags],
                        env=env, capture_output=True, text=True, timeout=15, stdin=subprocess.DEVNULL,
                    )
                finally:
                    stop_endpoint()
                return case, result, requests, collected
            finally:
                stop_collector()

        workers = min(4, max(2, _usable_cpus()))
        with ThreadPoolExecutor(max_workers=workers) as pool:
            outcomes = list(pool.map(run_case, cases))

        for (target_kind, method, code), result, requests, collected in outcomes:
            with self.subTest(target=target_kind, method=method, code=code):
                expected = ["HEAD", "GET"] if method == "GET" else [method]
                self.assertEqual(collected, [], "Redirect must not forward signed headers to another origin")
                self.assertEqual([r[0] for r in requests], expected)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(f"HTTP {code}", result.stderr)
                headers = {k.lower(): v for k, v in requests[-1][2].items()}
                self.assertIn("authorization", headers)
                self.assertEqual(headers["x-amz-security-token"], self.env["AWS_SESSION_TOKEN"])

    def test_repair_reader_rejects_plaintext_and_redirects(self):
        self.env["AWS_SESSION_TOKEN"] = "example-session-token"
        collector, collected = self.start_endpoint(tls=False)
        endpoint, requests = self.start_endpoint(redirects={"GET": (302, collector)})
        for url, expected in ((collector, []), (endpoint, ["GET"])):
            with self.subTest(endpoint=url):
                result = subprocess.run(
                    [sys.executable, str(UPLOADER.with_name("repair-nightly-appcast-content-types.py")),
                     "--endpoint-url", url],
                    env=self.env, capture_output=True, text=True, timeout=10,
                )
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(collected, [])
                self.assertEqual([r[0] for r in requests], expected)
                self.assertIn("HTTPS" if url == collector else "HTTP Error 302", result.stderr)

    def test_all_nightly_appcasts_explicit_xml_dry_run(self):
        for name in APPCASTS:
            with self.subTest(name=name):
                request, headers = self.dry_run(name, "--content-type", "application/xml")
                self.assert_upload_headers(headers, "application/xml")
                self.assertEqual(request["url"], f"https://example.invalid/cmux-binaries/nightly/{name}")
                self.assertEqual(request["body_sha256"], hashlib.sha256(BODY).hexdigest())
                self.assertEqual(headers["x-amz-content-sha256"], request["body_sha256"])

    def test_inferred_xml_is_sent_and_signed_on_the_wire(self):
        endpoint, requests = self.start_endpoint()
        result = self.upload(endpoint=endpoint)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(requests), 1)
        method, path, headers, body = requests[0]
        self.assertEqual((method, path, body), ("PUT", "/cmux-binaries/nightly/appcast.xml", BODY))
        headers = {k.lower(): v for k, v in headers.items()}
        self.assertIn(headers.get("content-type"), {"application/xml", "text/xml"})
        self.assert_upload_headers(headers, headers["content-type"])

    def test_explicit_type_overrides_extension_on_the_wire(self):
        endpoint, requests = self.start_endpoint()
        result = self.upload("appcast.xml", "--content-type", "application/rss+xml; charset=utf-8", endpoint=endpoint)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(requests), 1)
        headers = {k.lower(): v for k, v in requests[0][2].items()}
        self.assert_upload_headers(headers, "application/rss+xml; charset=utf-8")

    def test_non_xml_defaults(self):
        for name, expected in (("manifest.json", "application/json"),
                               ("cmux-tui-darwin-arm64", "application/octet-stream"),
                               ("appcast.xml.gz", "application/octet-stream")):
            with self.subTest(name=name):
                _, headers = self.dry_run(name)
                self.assert_upload_headers(headers, expected)

    def test_explicit_non_xml_type_and_signature(self):
        _, binary = self.dry_run("artifact", "--content-type", "application/octet-stream")
        _, archive = self.dry_run("artifact", "--content-type", "application/gzip")
        self.assert_upload_headers(binary, "application/octet-stream")
        self.assert_upload_headers(archive, "application/gzip")
        self.assertNotEqual(binary["authorization"], archive["authorization"])

    def test_write_once_put_keeps_condition_and_content_type_signed(self):
        endpoint, requests = self.start_endpoint()
        result = self.upload("manifest.json", "--write-once", endpoint=endpoint)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([r[0] for r in requests], ["HEAD", "PUT"])
        headers = {k.lower(): v for k, v in requests[1][2].items()}
        self.assert_upload_headers(headers, "application/json")
        self.assertEqual(headers["if-none-match"], "*")
        self.assertIn(";if-none-match;", headers["authorization"])

    def test_write_once_existing_object_still_uses_bodyless_reads(self):
        endpoint, requests = self.start_endpoint(existing=True)
        result = self.upload("manifest.json", "--write-once", endpoint=endpoint)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([r[0] for r in requests], ["HEAD", "GET"])
        for _, _, headers, body in requests:
            headers = {k.lower(): v for k, v in headers.items()}
            self.assertEqual(body, b"")
            self.assertNotIn("content-type", headers)
            self.assertNotIn("content-type", headers["authorization"])

    def test_write_once_conflict_is_a_named_hard_failure(self):
        # A different immutable object is never retried: the run's retry
        # workflow reads this annotation title and leaves the run red.
        endpoint, requests = self.start_endpoint(existing=True)
        result = self.upload("manifest.json", "--write-once", endpoint=endpoint, body=BODY + b"changed")
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertEqual([r[0] for r in requests], ["HEAD", "GET"])
        self.assertIn("::error title=immutable-r2-conflict::", result.stdout)
        self.assertIn("nightly/manifest.json", result.stdout)
        self.assertIn("immutable R2 object already exists with a different SHA-256", result.stderr)

    def test_write_once_conflict_with_a_conflict_exit_code_is_quiet(self):
        # A caller that waits for the other publisher's upload and keeps it
        # (two runs of one commit at once, cx-a1q4d) asks for its own exit
        # code: no annotation, so the run's retry workflow is not told to
        # leave it red, and the existing object is never overwritten.
        endpoint, requests = self.start_endpoint(existing=True)
        result = self.upload("manifest.json", "--write-once", "--conflict-exit-code", "75",
                             endpoint=endpoint, body=BODY + b"changed")
        self.assertEqual(result.returncode, 75, result.stderr)
        self.assertEqual([r[0] for r in requests], ["HEAD", "GET"])
        self.assertNotIn("immutable-r2-conflict", result.stdout + result.stderr)
        self.assertIn("another publisher wrote it first", result.stderr)

    def test_replace_writes_with_if_match_on_the_planned_object(self):
        # nightly-next-rollback.yml: the feed is written only while it still
        # holds the bytes the pull was planned from.
        endpoint, requests = self.start_endpoint(existing=True)
        planned = hashlib.sha256(BODY).hexdigest()
        result = self.upload("appcast-arm64.xml", "--replace-sha256", planned, endpoint=endpoint, body=b"<rss/>")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([r[0] for r in requests], ["GET", "PUT"])
        headers = {k.lower(): v for k, v in requests[1][2].items()}
        self.assertEqual(headers["if-match"], '"etag-1"')
        self.assertIn(";if-match;", headers["authorization"])
        self.assertEqual(requests[1][3], b"<rss/>")

    def test_replace_refuses_an_object_that_changed_before_the_read(self):
        endpoint, requests = self.start_endpoint(existing=True)
        result = self.upload("appcast-arm64.xml", "--replace-sha256", "0" * 64, "--conflict-exit-code", "3",
                             endpoint=endpoint, body=b"<rss/>")
        self.assertEqual(result.returncode, 3, result.stderr)
        self.assertEqual([r[0] for r in requests], ["GET"])
        self.assertIn("changed since it was read", result.stderr)

    def test_replace_refuses_an_object_that_changed_before_the_write(self):
        endpoint, requests = self.start_endpoint(existing=True, put_status=412)
        planned = hashlib.sha256(BODY).hexdigest()
        result = self.upload("appcast-arm64.xml", "--replace-sha256", planned, "--conflict-exit-code", "3",
                             endpoint=endpoint, body=b"<rss/>")
        self.assertEqual(result.returncode, 3, result.stderr)
        self.assertEqual([r[0] for r in requests], ["GET", "PUT"])
        self.assertIn("changed before the write", result.stderr)

    def test_replace_and_write_once_are_exclusive(self):
        result = self.upload("appcast-arm64.xml", "--replace-sha256", "0" * 64, "--write-once")
        self.assertEqual(result.returncode, 2)



    def start_multipart_endpoint(self, *, fail_part_once=None,
                                 fail_part_fatal=None,
                                 complete_412_stored=None,
                                 throttle_mbps=0.0):
        import urllib.parse as _up
        import xml.etree.ElementTree as _ET

        state = {
            "uploads": {},
            "stored": {},
            "aborted": [],
            "requests": [],
            "part_attempts": {},
            "lock": threading.Lock(),
            "upload_seq": 0,
        }
        if complete_412_stored is not None:
            state["complete_412_stored"] = complete_412_stored

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def _read_body(self) -> bytes:
                length = int(self.headers.get("Content-Length") or "0")
                if not length:
                    return b""
                if throttle_mbps > 0:
                    chunks = []
                    rem = length
                    while rem > 0:
                        chunk = self.rfile.read(min(65536, rem))
                        if not chunk:
                            break
                        chunks.append(chunk)
                        rem -= len(chunk)
                        time.sleep(len(chunk) / (throttle_mbps * 1024 * 1024))
                    return b"".join(chunks)
                return self.rfile.read(length)

            def _send(self, code, body=b"", headers=None):
                self.send_response(code)
                # One Content-Length: a HEAD names its object's size, and an answer with two different ones is malformed
                # (newer Pythons' http.client refuses it).
                for k, v in {"Content-Length": str(len(body)), "Connection": "close", **(headers or {})}.items():
                    self.send_header(k, v)
                self.end_headers()
                if body:
                    if throttle_mbps > 0 and self.command == "GET":
                        off = 0
                        while off < len(body):
                            piece = body[off:off + 65536]
                            self.wfile.write(piece)
                            self.wfile.flush()
                            off += len(piece)
                            time.sleep(len(piece) / (throttle_mbps * 1024 * 1024))
                    else:
                        try:
                            self.wfile.write(body)
                        except (BrokenPipeError, ConnectionResetError):
                            pass

            def do_HEAD(self):
                parsed = _up.urlsplit(self.path)
                with state["lock"]:
                    state["requests"].append(("HEAD", self.path, dict(self.headers.items())))
                    obj = state["stored"].get(parsed.path)
                if obj is None:
                    self._send(404)
                    return
                self._send(200, b"", {
                    "Content-Length": str(len(obj)),
                    "Accept-Ranges": "bytes",
                    "ETag": f'"{hashlib.md5(obj).hexdigest()}"',
                })

            def do_GET(self):
                parsed = _up.urlsplit(self.path)
                with state["lock"]:
                    state["requests"].append(("GET", self.path, dict(self.headers.items())))
                    obj = state["stored"].get(parsed.path)
                if obj is None:
                    self._send(404)
                    return
                etag = f'"{hashlib.md5(obj).hexdigest()}"'
                rng = self.headers.get("Range")
                if rng and rng.startswith("bytes="):
                    s_str, e_str = rng[6:].split("-", 1)
                    start, end = int(s_str), int(e_str)
                    with state["lock"]:
                        cnt = state["part_attempts"].get(rng, 0) + 1
                        state["part_attempts"][rng] = cnt
                    if fail_part_once is not None and start > 0 and cnt == 1 and fail_part_once == -1:
                        self._send(503, b"retry range")
                        return
                    piece = obj[start:end + 1]
                    self._send(206, piece, {
                        "Accept-Ranges": "bytes",
                        "Content-Range": f"bytes {start}-{end}/{len(obj)}",
                        "ETag": etag,
                    })
                    return
                self._send(200, obj, {"Accept-Ranges": "bytes", "ETag": etag})

            def do_POST(self):
                parsed = _up.urlsplit(self.path)
                qs = _up.parse_qs(parsed.query, keep_blank_values=True)
                body = self._read_body()
                with state["lock"]:
                    state["requests"].append(("POST", self.path, dict(self.headers.items())))
                if "uploads" in qs:
                    with state["lock"]:
                        state["upload_seq"] += 1
                        uid = f"upload-{state['upload_seq']}"
                        state["uploads"][uid] = {"path": parsed.path, "parts": {}, "headers": dict(self.headers.items())}
                    xml = f"<InitiateMultipartUploadResult><UploadId>{uid}</UploadId></InitiateMultipartUploadResult>".encode()
                    self._send(200, xml, {"Content-Type": "application/xml"})
                    return
                if "uploadId" in qs:
                    uid = qs["uploadId"][0]
                    if "complete_412_stored" in state:
                        with state["lock"]:
                            state["stored"][parsed.path] = state["complete_412_stored"]
                            state["uploads"].pop(uid, None)
                        self._send(412, b"<Error><Code>PreconditionFailed</Code></Error>")
                        return
                    root = _ET.fromstring(body)
                    assembled = bytearray()
                    with state["lock"]:
                        up = state["uploads"].pop(uid)
                        for part_el in root.findall("Part"):
                            num = int(part_el.find("PartNumber").text)
                            etag = part_el.find("ETag").text
                            p_bytes, p_etag = up["parts"][num]
                            if p_etag != etag:
                                self._send(400, b"etag mismatch")
                                return
                            assembled.extend(p_bytes)
                        state["stored"][parsed.path] = bytes(assembled)
                    self._send(200, b"<CompleteMultipartUploadResult/>", {"Content-Type": "application/xml"})
                    return
                self._send(400)

            def do_PUT(self):
                parsed = _up.urlsplit(self.path)
                qs = _up.parse_qs(parsed.query, keep_blank_values=True)
                body = self._read_body()
                with state["lock"]:
                    state["requests"].append(("PUT", self.path, dict(self.headers.items())))
                if "uploadId" in qs and "partNumber" in qs:
                    uid = qs["uploadId"][0]
                    num = int(qs["partNumber"][0])
                    with state["lock"]:
                        cnt = state["part_attempts"].get(num, 0) + 1
                        state["part_attempts"][num] = cnt
                    if fail_part_fatal == num:
                        self._send(403, b"forbidden")
                        return
                    if fail_part_once == num and cnt == 1:
                        self._send(503, b"transient")
                        return
                    etag = f'"{hashlib.md5(body).hexdigest()}"'
                    with state["lock"]:
                        state["uploads"][uid]["parts"][num] = (body, etag)
                    self._send(200, b"", {"ETag": etag})
                    return
                with state["lock"]:
                    state["stored"][parsed.path] = body
                self._send(200, b"", {"ETag": f'"{hashlib.md5(body).hexdigest()}"'})

            def do_DELETE(self):
                parsed = _up.urlsplit(self.path)
                qs = _up.parse_qs(parsed.query, keep_blank_values=True)
                with state["lock"]:
                    state["requests"].append(("DELETE", self.path, dict(self.headers.items())))
                    if "uploadId" in qs:
                        uid = qs["uploadId"][0]
                        state["aborted"].append(uid)
                        state["uploads"].pop(uid, None)
                self._send(204)

            def log_message(self, *_args):
                pass

        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        server.daemon_threads = True
        server.socket = self.tls_context.wrap_socket(server.socket, server_side=True)
        thread = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True)
        thread.start()
        self.addCleanup(lambda: (server.shutdown(), thread.join(), server.server_close()))
        return f"https://127.0.0.1:{server.server_port}", state

    def test_multipart_upload_reassembles_and_signs_write_once_condition(self):
        payload = bytes((i * 31) % 256 for i in range(600 * 1024))
        endpoint, state = self.start_multipart_endpoint()
        self.env.update(
            CMUX_R2_MULTIPART_MIN_BYTES=str(128 * 1024),
            CMUX_R2_MULTIPART_PART_BYTES=str(128 * 1024),
            CMUX_R2_MULTIPART_WORKERS="4",
            CMUX_R2_UPLOAD_RETRY_DELAY="0",
        )
        result = self.upload("cmux-nightly-next-macos-arm64-1.dmg", "--write-once", endpoint=endpoint, body=payload)
        self.assertEqual(result.returncode, 0, result.stderr)
        key_path = "/cmux-binaries/nightly/cmux-nightly-next-macos-arm64-1.dmg"
        self.assertEqual(state["stored"].get(key_path), payload)
        posts = [r for r in state["requests"] if r[0] == "POST"]
        self.assertEqual(len(posts), 2, "expected CreateMultipartUpload and CompleteMultipartUpload")
        self.assertIn("uploads=", posts[0][1])
        self.assertIn("uploadId=", posts[1][1])
        complete_headers = {k.lower(): v for k, v in posts[1][2].items()}
        self.assertEqual(complete_headers.get("if-none-match"), "*")
        self.assertIn("if-none-match", complete_headers.get("authorization", ""))
        puts = [r for r in state["requests"] if r[0] == "PUT"]
        self.assertEqual(len(puts), 5, "600 KiB / 128 KiB = 5 parts")
        self.assertEqual(state["aborted"], [])

    def test_multipart_upload_retries_transient_part_without_restarting(self):
        payload = bytes((i * 17) % 256 for i in range(400 * 1024))
        endpoint, state = self.start_multipart_endpoint(fail_part_once=2)
        self.env.update(
            CMUX_R2_MULTIPART_MIN_BYTES=str(100 * 1024),
            CMUX_R2_MULTIPART_PART_BYTES=str(100 * 1024),
            CMUX_R2_MULTIPART_WORKERS="3",
            CMUX_R2_UPLOAD_RETRY_DELAY="0",
        )
        result = self.upload("cmux-nightly.dmg", endpoint=endpoint, body=payload)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(state["stored"]["/cmux-binaries/nightly/cmux-nightly.dmg"], payload)
        self.assertEqual(state["part_attempts"][2], 2, "part 2 should retry once")
        self.assertEqual(state["upload_seq"], 1, "should complete in one multipart session")

    def test_multipart_upload_aborts_on_fatal_part_failure(self):
        payload = b"z" * (300 * 1024)
        endpoint, state = self.start_multipart_endpoint(fail_part_fatal=2)
        self.env.update(
            CMUX_R2_MULTIPART_MIN_BYTES=str(100 * 1024),
            CMUX_R2_MULTIPART_PART_BYTES=str(100 * 1024),
            CMUX_R2_MULTIPART_WORKERS="3",
            CMUX_R2_UPLOAD_RETRY_DELAY="0",
            CMUX_R2_UPLOAD_ATTEMPTS="1",
        )
        result = self.upload("cmux-nightly.dmg", endpoint=endpoint, body=payload)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(state["aborted"], ["upload-1"], "failed multipart must send AbortMultipartUpload")

    def test_multipart_write_once_412_race_accepts_identical_and_rejects_conflict(self):
        payload = bytes((i * 29) % 256 for i in range(300 * 1024))
        self.env.update(
            CMUX_R2_MULTIPART_MIN_BYTES=str(100 * 1024),
            CMUX_R2_MULTIPART_PART_BYTES=str(100 * 1024),
            CMUX_R2_MULTIPART_WORKERS="3",
            CMUX_R2_UPLOAD_RETRY_DELAY="0",
        )
        endpoint_same, _ = self.start_multipart_endpoint(complete_412_stored=payload)
        res_same = self.upload("race.dmg", "--write-once", endpoint=endpoint_same, body=payload)
        self.assertEqual(res_same.returncode, 0, res_same.stderr)
        self.assertIn("Already present with matching digest", res_same.stdout)

        endpoint_diff, _ = self.start_multipart_endpoint(complete_412_stored=b"other" * (60 * 1024))
        res_diff = self.upload("race.dmg", "--write-once", endpoint=endpoint_diff, body=payload)
        self.assertEqual(res_diff.returncode, 1)
        self.assertIn("immutable-r2-conflict", res_diff.stdout)

    def test_parallel_range_download_reassembles_and_retries_transient_range(self):
        payload = bytes((i * 41) % 256 for i in range(600 * 1024))
        endpoint, state = self.start_multipart_endpoint(fail_part_once=-1)
        state["stored"]["/cmux-binaries/nightly/large.dmg"] = payload
        self.env.update(
            CMUX_R2_DOWNLOAD_MIN_BYTES=str(128 * 1024),
            CMUX_R2_DOWNLOAD_PART_BYTES=str(128 * 1024),
            CMUX_R2_DOWNLOAD_WORKERS="4",
            CMUX_R2_UPLOAD_RETRY_DELAY="0",
        )
        result, target = self.download(endpoint, key="nightly/large.dmg")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(target.read_bytes(), payload)
        gets = [r for r in state["requests"] if r[0] == "GET"]
        range_gets = [r for r in gets if "Range" in r[2] or "range" in {k.lower() for k in r[2]}]
        self.assertGreaterEqual(len(range_gets), 4, "expected parallel Range GETs for parts 1..N-1")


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


_R2_PRIORITY = {
    "test_a_slow_large_put_is_bounded_by_idle_gaps_not_total_time": 0,
    "test_a_download_that_trickles_is_cut_at_its_deadline": 1,
    "test_a_download_whose_answer_never_starts_is_cut_at_its_deadline": 2,
    "test_a_write_once_read_back_that_trickles_is_cut_and_retried": 3,
    "test_signed_requests_never_follow_redirects": 4,
}


def _run_one_case(item: tuple[str, str]):
    cls_name, method_name = item
    cls = globals()[cls_name]
    result = unittest.TestResult()
    cls(method_name).run(result)
    return (
        method_name,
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
        or os.environ.get("TEST_R2_UPLOAD_REQUESTS_SERIAL") == "1"
        or threading.active_count() != 1
        or multiprocessing.current_process().daemon
        or not hasattr(os, "fork")
    ):
        return
    loader = unittest.defaultTestLoader
    work: list[tuple[str, str]] = [
        ("R2UploadRequestsTests", method)
        for method in loader.getTestCaseNames(R2UploadRequestsTests)
    ]
    workers = min(_available_cpus(), 8, len(work))
    if workers <= 1 or len(work) < 4:
        return
    work.sort(key=lambda item: (_R2_PRIORITY.get(item[1], 99), item[1]))
    started = time.monotonic()
    # Generate TLS cert once in the parent so forked workers share it and overlap slow cases with all others.
    R2UploadRequestsTests.setUpClass()
    total_run = 0
    all_failures: list[tuple[str, str]] = []
    all_errors: list[tuple[str, str]] = []
    total_skipped = 0
    total_xfail = 0
    total_xpass = 0
    try:
        ctx = multiprocessing.get_context("fork")
        with concurrent.futures.ProcessPoolExecutor(max_workers=workers, mp_context=ctx) as pool:
            for _name, ran, fails, errs, sk, xf, xp in pool.map(_run_one_case, work):
                total_run += ran
                all_failures.extend(fails)
                all_errors.extend(errs)
                total_skipped += sk
                total_xfail += xf
                total_xpass += xp
    finally:
        try:
            R2UploadRequestsTests.tearDownClass()
        finally:
            R2UploadRequestsTests.doClassCleanups()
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
    unittest.main(verbosity=2)
