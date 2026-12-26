#!/usr/bin/env python3
"""Parity and mock-safety tests for cmux-tui/scripts Wave 1 optimizations."""

from __future__ import annotations

import hashlib
import http.server
import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from unittest import mock

import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind, a macOS Local Network ask: tests/test_python_http_server_no_lookup.py


SCRIPTS_DIR = Path(__file__).resolve().parent


def _load(name: str, filename: str):
    spec = importlib.util.spec_from_file_location(name, SCRIPTS_DIR / filename)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


SDK_SINGLE = _load("_tsw1_sdk_single", "check-sdk-single-source.py")
SPEC_INV = _load("_tsw1_spec_inv", "check-spec-inventory.py")
VERIFY_MAN = _load("_tsw1_verify_man", "verify_published_manifest.py")
BENCH_TC = _load("_tsw1_bench_tc", "bench-terminal-create.py")
BENCH_SCALE = _load("_tsw1_bench_scale", "bench-scale.py")


class CheckSdkSingleSourceTests(unittest.TestCase):
    def test_git_blob_id_matches_git_hash_object(self) -> None:
        payload = b'{"protocol":"v2","operations":[{"name":"ping"}]}\n'
        with tempfile.TemporaryDirectory() as tmp:
            f = Path(tmp) / "sample.json"
            f.write_bytes(payload)
            out = subprocess.check_output(["git", "hash-object", str(f)], text=True).strip()
            self.assertEqual(SDK_SINGLE._git_blob_id(payload), out)

    def test_package_list_mock_fallback(self) -> None:
        calls: list[tuple[str, ...]] = []

        def fake_git(root: Path, *args: str) -> subprocess.CompletedProcess[bytes]:
            calls.append(args)
            return subprocess.CompletedProcess(["git", *args], 0, b"a.py\0b.py\0", b"")

        with mock.patch.object(SDK_SINGLE, "_git", side_effect=fake_git):
            problems = SDK_SINGLE.package_list_copies(Path("."))
        self.assertEqual(len(problems), 2)
        self.assertEqual(calls, [("grep", "-l", "-z", "-E", "-e", SDK_SINGLE.SDK_PACKAGE_LIST_RE)])


class CheckSpecInventoryLexerTests(unittest.TestCase):
    def test_strip_comments_nested_raw_and_strings(self) -> None:
        sample = (
            'const A: &str = "keep // not comment /* nope */";\n'
            'const B: &str = r#"raw // keep /* keep */"#;\n'
            'const C: &str = r###"triple // keep"###;\n'
            "// line comment\n"
            "/* outer /* nested */ still comment\n"
            "end */ fn f() { let c = '\''; let x = 1; }\n"
        )
        stripped = SPEC_INV.strip_rust_comments(sample)
        self.assertEqual(len(stripped), len(sample))
        self.assertEqual(stripped.count("\n"), sample.count("\n"))
        self.assertIn("keep // not comment /* nope */", stripped)
        self.assertIn("raw // keep /* keep */", stripped)
        self.assertIn("triple // keep", stripped)
        self.assertNotIn("line comment", stripped)
        self.assertNotIn("nested", stripped)
        self.assertIn("fn f()", stripped)

    def test_token_spans_raw_triple_hash_and_identifiers(self) -> None:
        for src in (
            'const X: &str = r#"a "b" c"#; json!({"event": "tree-changed"});',
            'const Y: &str = r###"a "## b"###; let r#type = 1; let b = b"hi";',
        ):
            spans = SPEC_INV.rust_token_spans(src)
            for tok, start, end in spans:
                self.assertEqual(src[start:end], tok)
            self.assertEqual(SPEC_INV.rust_tokens(src), [t for t, _, _ in spans])

    def test_strip_rust_test_modules_preserves_newlines_and_prod(self) -> None:
        src = (
            'pub fn prod() { let _ = json!({"event": "real-event"}); }\n'
            "#[cfg(test)]\n"
            "mod tests {\n"
            '    fn t() { let _ = json!({"event": "fake-event"}); }\n'
            "}\n"
            'pub fn after() { let _ = json!({"event": "after-event"}); }\n'
        )
        out = SPEC_INV.strip_rust_test_modules(src)
        self.assertEqual(len(out), len(src))
        self.assertEqual(out.count("\n"), src.count("\n"))
        self.assertIn("real-event", out)
        self.assertIn("after-event", out)
        self.assertNotIn("fake-event", out)
        # No cfg(test) fast-path returns identical object
        plain = "pub fn x() { let cfg = 1; let test = 2; mod y {} }"
        self.assertEqual(SPEC_INV.strip_rust_test_modules(plain), plain)

    def test_rust_function_body_handles_braces_in_strings_and_raw_strings(self) -> None:
        src = (
            "fn demo<T>(x: T) -> &'static str {\n"
            '    let a = "}}}";\n'
            '    let b = r#"{{{}}} "#;\n'
            '    if true { return "ok"; }\n'
            "}\n"
            "fn next_fn() {}\n"
        )
        body = SPEC_INV.rust_function_body(src, "demo")
        self.assertIn('let a = "}}}";', body)
        self.assertIn('let b = r#"{{{}}} "#;', body)
        self.assertNotIn("next_fn", body)


class VerifyPublishedManifestTests(unittest.TestCase):
    def test_file_size_and_sha256_streaming_and_limit(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            f = Path(tmp) / "bin.dat"
            data = b"cmux-release-bytes-" * 1024
            f.write_bytes(data)
            size, digest = VERIFY_MAN._file_size_and_sha256(f, max_bytes=len(data))
            self.assertEqual(size, len(data))
            self.assertEqual(digest, hashlib.sha256(data).hexdigest())
            with self.assertRaises(VERIFY_MAN.ManifestError):
                VERIFY_MAN._file_size_and_sha256(f, max_bytes=len(data) - 1)

    def test_keepalive_reuses_single_tcp_connection(self) -> None:
        accept_count = 0
        payload = b"hello-keepalive-artifact"

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, fmt: str, *args: object) -> None:
                return

            def do_GET(self) -> None:
                self.send_response(200)
                self.send_header("Content-Length", str(len(payload)))
                self.send_header("Connection", "keep-alive")
                self.end_headers()
                self.wfile.write(payload)

        class CountingServer(http.server.HTTPServer):
            def get_request(self):
                nonlocal accept_count
                accept_count += 1
                return super().get_request()

        srv = CountingServer(("127.0.0.1", 0), Handler)
        port = srv.server_address[1]
        t = threading.Thread(target=srv.serve_forever, daemon=True)
        t.start()
        try:
            url = f"http://127.0.0.1:{port}/a"
            with mock.patch.dict(os.environ, {k: "" for k in VERIFY_MAN._PROXY_ENV_KEYS}, clear=False):
                for _ in range(5):
                    got = VERIFY_MAN._read_url(url, max_bytes=1024)
                    self.assertEqual(got, payload)
            self.assertEqual(accept_count, 1)
        finally:
            VERIFY_MAN._close_keepalive_pool()
            srv.shutdown()
            srv.server_close()


class BenchProcMockSafetyTests(unittest.TestCase):
    def test_bench_terminal_create_mock_fallback(self) -> None:
        fake_res = subprocess.CompletedProcess(["ps"], 0, "100\n200\n", "")
        with mock.patch.object(BENCH_TC.subprocess, "run", return_value=fake_res) as m:
            self.assertEqual(BENCH_TC.rss_kb([1, 2]), 300)
            self.assertEqual(m.call_count, 1)
        fake_pgrep = subprocess.CompletedProcess(["pgrep"], 0, "42\n99\n", "")
        with mock.patch.object(BENCH_TC.subprocess, "run", return_value=fake_pgrep) as m:
            self.assertEqual(BENCH_TC.host_pids(123), [42, 99])
            self.assertEqual(m.call_count, 1)

    def test_bench_scale_user_process_count_mock_fallback(self) -> None:
        with mock.patch.object(BENCH_SCALE.subprocess, "check_output", return_value="1\n2\n3\n") as m:
            self.assertEqual(BENCH_SCALE.user_process_count(), 3)
            self.assertEqual(m.call_count, 1)

    def test_linux_proc_parity_when_on_linux(self) -> None:
        if not sys.platform.startswith("linux"):
            return
        self.assertGreater(BENCH_TC.rss_kb([os.getpid()]), 0)
        self.assertGreater(BENCH_SCALE.user_process_count(), 0)
        sample = BENCH_SCALE.LinuxProcs().sample(os.getpid(), detail=False)
        self.assertIsNotNone(sample)
        assert sample is not None
        self.assertGreater(sample["rss"], 0)
        self.assertGreater(sample["fds"], 0)


if __name__ == "__main__":
    unittest.main()
