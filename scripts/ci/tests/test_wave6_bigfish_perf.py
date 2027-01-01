#!/usr/bin/env python3
"""Unit tests for Track G Wave 6 CI hot-path optimizations:
1. Batched git cat-file --batch / --batch-check / git log in webviews_pr_shards, affected_tests_replay,
   head_compile, check-ios-loading-placeholders, and rebuild_mirror.
2. HTTP/1.1 keep-alive AF_UNIX session reuse across webviews_prism_cache, fast_gate_static_checks,
   fast_gate_cargo_locks, fast_gate_verify_local, react_doctor_gate, and web_bundle_matrix_prism_cache.
"""
from __future__ import annotations

import concurrent.futures
import http.server
import importlib.util
import json
import os
import socketserver
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from unittest import mock

CI_DIR = Path(__file__).resolve().parents[1]
if str(CI_DIR) not in sys.path:
    sys.path.insert(0, str(CI_DIR))


def _load_module(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    assert spec and spec.loader
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


def _git(repo: Path, *args: str) -> str:
    env = {
        **os.environ,
        "GIT_CONFIG_GLOBAL": os.devnull,
        "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_AUTHOR_NAME": "alice",
        "GIT_AUTHOR_EMAIL": "alice@example.com",
        "GIT_COMMITTER_NAME": "alice",
        "GIT_COMMITTER_EMAIL": "alice@example.com",
    }
    return subprocess.run(
        ["git", "-c", "core.hooksPath=/dev/null", "-C", str(repo), *args],
        check=True,
        capture_output=True,
        text=True,
        env=env,
    ).stdout


class _UnixKeepAliveHTTPServer(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
    daemon_threads = True
    allow_reuse_address = True

    def __init__(self, sock_path: str, handler_cls):
        self.accept_count = 0
        self.request_count = 0
        self.store: dict[str, bytes] = {}
        self.close_after_first = False
        self._lock = threading.Lock()
        super().__init__(sock_path, handler_cls)

    def get_request(self):
        conn, addr = super().get_request()
        with self._lock:
            self.accept_count += 1
        return conn, addr


def _make_prism_handler():
    class _Handler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, fmt, *args):  # noqa: ARG002
            return

        def _send_json(self, status: int, body: bytes) -> None:
            srv: _UnixKeepAliveHTTPServer = self.server  # type: ignore[assignment]
            with srv._lock:
                srv.request_count += 1
                req_num = srv.request_count
            if srv.close_after_first and req_num == 1:
                self.close_connection = True
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Connection", "close" if self.close_connection else "keep-alive")
            self.end_headers()
            self.wfile.write(body)

        def do_POST(self):
            length = int(self.headers.get("Content-Length", "0"))
            raw = self.rfile.read(length) if length > 0 else b"{}"
            if self.path == "/v1/ac/has":
                req = json.loads(raw.decode("utf-8"))
                keys = req.get("keys") or []
                srv: _UnixKeepAliveHTTPServer = self.server  # type: ignore[assignment]
                with srv._lock:
                    present = [k for k in keys if k in srv.store]
                self._send_json(200, json.dumps({"present": present}).encode("utf-8"))
                return
            self._send_json(404, b"{}")

        def do_GET(self):
            if self.path.startswith("/v1/ac/"):
                key = self.path[len("/v1/ac/"):]
                srv: _UnixKeepAliveHTTPServer = self.server  # type: ignore[assignment]
                with srv._lock:
                    val = srv.store.get(key)
                if val is not None:
                    self._send_json(200, val)
                    return
            self._send_json(404, b"{}")

        def do_PUT(self):
            length = int(self.headers.get("Content-Length", "0"))
            raw = self.rfile.read(length) if length > 0 else b""
            if self.path.startswith("/v1/ac/"):
                key = self.path[len("/v1/ac/"):]
                srv: _UnixKeepAliveHTTPServer = self.server  # type: ignore[assignment]
                with srv._lock:
                    srv.store[key] = raw
                self._send_json(200, b"{}")
                return
            self._send_json(404, b"{}")

    return _Handler


class WebviewsPrShardsBatchTests(unittest.TestCase):
    def test_fast_why_skips_git_show_for_non_comment_ext_and_batches_comment_files(self):
        mod = _load_module("wv_shards_w6", CI_DIR / "webviews_pr_shards.py")
        with tempfile.TemporaryDirectory(prefix="w6-wv-shards-") as tmp:
            repo = Path(tmp) / "repo"
            repo.mkdir()
            _git(repo, "init", "-q")
            for rel, body in [
                ("webviews/src/a.ts", "export const a = 1;\n"),
                ("webviews/src/b.ts", "export const b = 2;\n"),
                ("webviews/src/data.json", '{"x": 1}\n'),
            ]:
                p = repo / rel
                p.parent.mkdir(parents=True, exist_ok=True)
                p.write_text(body, encoding="utf-8")
            _git(repo, "add", ".")
            _git(repo, "commit", "-q", "-m", "base")
            base = _git(repo, "rev-parse", "HEAD").strip()

            (repo / "webviews/src/a.ts").write_text("// comment\nexport const a = 1;\n", encoding="utf-8")
            (repo / "webviews/src/b.ts").write_text("// comment\nexport const b = 2;\n", encoding="utf-8")
            (repo / "webviews/src/data.json").write_text('{"x": 2}\n', encoding="utf-8")
            _git(repo, "add", ".")
            _git(repo, "commit", "-q", "-m", "head")
            head = _git(repo, "rev-parse", "HEAD").strip()

            # Non-comment extension must never invoke git_show.
            with mock.patch.object(mod, "git_show", side_effect=AssertionError("should not call git_show")):
                self.assertEqual(mod.fast_why(repo, None, base, head, "webviews/src/data.json"), "")

            blobs = mod._git_show_many(repo, [f"{base}:webviews/src/a.ts", f"{head}:webviews/src/a.ts", f"{base}:webviews/src/b.ts", f"{head}:webviews/src/b.ts"])
            assert blobs is not None
            self.assertIn("only comments", mod.fast_why(repo, None, base, head, "webviews/src/a.ts", _blobs=blobs))
            self.assertIn("only comments", mod.fast_why(repo, None, base, head, "webviews/src/b.ts", _blobs=blobs))


class AffectedTestsReplayBatchTests(unittest.TestCase):
    def test_head_graph_batched_matches_unbatched(self):
        mod = _load_module("atr_w6", CI_DIR / "affected_tests_replay.py")
        with tempfile.TemporaryDirectory(prefix="w6-atr-") as tmp:
            repo = Path(tmp) / "repo"
            repo.mkdir()
            _git(repo, "init", "-q")
            for rel, body in [
                ("cmux-tui/Cargo.toml", '[workspace]\nmembers = ["crates/a", "crates/b", "crates/c"]\n\n[workspace.dependencies]\nb = { path = "crates/b" }\n'),
                ("cmux-tui/crates/a/Cargo.toml", '[package]\nname = "a"\nversion = "0.1.0"\n[dependencies]\nb = { workspace = true }\nc = { path = "../c" }\n'),
                ("cmux-tui/crates/b/Cargo.toml", '[package]\nname = "b"\nversion = "0.1.0"\n[dependencies]\nc = { path = "../c" }\n'),
                ("cmux-tui/crates/c/Cargo.toml", '[package]\nname = "c"\nversion = "0.1.0"\n'),
            ]:
                p = repo / rel
                p.parent.mkdir(parents=True, exist_ok=True)
                p.write_text(body, encoding="utf-8")
            _git(repo, "add", ".")
            _git(repo, "commit", "-q", "-m", "init")

            orig_root = mod.ROOT
            mod.ROOT = repo
            try:
                fast = mod.head_graph("HEAD", "cmux-tui")
                orig_git = mod.git
                mod.git = lambda *a, **kw: orig_git(*a, **kw)
                try:
                    slow = mod.head_graph("HEAD", "cmux-tui")
                finally:
                    mod.git = orig_git
            finally:
                mod.ROOT = orig_root
            self.assertEqual(fast, slow)
            self.assertEqual(fast, {"a": {"b", "c"}, "b": {"c"}, "c": set()})


class HeadCompileBatchedCandidatesTests(unittest.TestCase):
    def test_batched_candidates_matches_unbatched(self):
        mod = _load_module("hc_w6", CI_DIR / "head_compile.py")
        with tempfile.TemporaryDirectory(prefix="w6-hc-") as tmp:
            repo = Path(tmp) / "repo"
            repo.mkdir()
            _git(repo, "init", "-q")
            (repo / "README.md").write_text("hi\n", encoding="utf-8")
            _git(repo, "add", ".")
            _git(repo, "commit", "-q", "-m", "base")
            base = _git(repo, "rev-parse", "HEAD").strip()

            # Commit 1: docs only (ignored by plan)
            (repo / "docs").mkdir()
            (repo / "docs/a.md").write_text("doc\n", encoding="utf-8")
            _git(repo, "add", ".")
            _git(repo, "commit", "-q", "-m", "docs change (#100)")

            # Commit 2: Swift code (included by plan)
            swift = repo / "Packages/macOS/CmuxNext/Sources/A.swift"
            swift.parent.mkdir(parents=True)
            swift.write_text("struct A {}\n", encoding="utf-8")
            _git(repo, "add", ".")
            _git(repo, "commit", "-q", "-m", "swift change (#101)")

            # Commit 3: Rust code (included by plan)
            rs = repo / "cmux-tui/crates/foo/src/lib.rs"
            rs.parent.mkdir(parents=True)
            rs.write_text("pub fn x() {}\n", encoding="utf-8")
            _git(repo, "add", ".")
            _git(repo, "commit", "-q", "-m", "rust change (#102)")
            head = _git(repo, "rev-parse", "HEAD").strip()

            fast = mod.candidates(repo, base, head)
            orig_git = mod.git
            mod.git = lambda r, *a: orig_git(r, *a)
            try:
                slow = mod.candidates(repo, base, head)
            finally:
                mod.git = orig_git
            self.assertEqual(fast, slow)
            self.assertEqual([c.pr for c in fast], [101, 102])


class IosLoadingPlaceholdersBatchTests(unittest.TestCase):
    def test_file_lines_batch_matches_file_lines(self):
        mod = _load_module("lp_w6", CI_DIR / "check-ios-loading-placeholders.py")
        with tempfile.TemporaryDirectory(prefix="w6-lp-") as tmp:
            repo = Path(tmp) / "repo"
            repo.mkdir()
            _git(repo, "init", "-q")
            for rel, body in [
                ("cmux-next-ios/A.swift", "let a = 1\nlet b = 2\n"),
                ("cmux-next-ios/B.swift", "let c = 3\n"),
            ]:
                p = repo / rel
                p.parent.mkdir(parents=True, exist_ok=True)
                p.write_text(body, encoding="utf-8")
            _git(repo, "add", ".")
            _git(repo, "commit", "-q", "-m", "init")
            sha = _git(repo, "rev-parse", "HEAD").strip()

            old_cwd = os.getcwd()
            os.chdir(repo)
            try:
                batched = mod._file_lines_batch(sha, ["cmux-next-ios/A.swift", "cmux-next-ios/B.swift"])
                self.assertEqual(batched, {
                    "cmux-next-ios/A.swift": mod.file_lines(sha, "cmux-next-ios/A.swift"),
                    "cmux-next-ios/B.swift": mod.file_lines(sha, "cmux-next-ios/B.swift"),
                })
            finally:
                os.chdir(old_cwd)


class Wave6PrismKeepAliveTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="wave6-prism-")
        self.addCleanup(self.tmp.cleanup)
        self.sock_path = os.path.join(self.tmp.name, "prismd.sock")
        self.server = _UnixKeepAliveHTTPServer(self.sock_path, _make_prism_handler())
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True, kwargs={"poll_interval": 0.01})
        self.thread.start()
        self.addCleanup(self._stop_server)

    def _stop_server(self):
        self.server.shutdown()
        self.server.server_close()

    def test_webviews_prism_cache_pool_reuses_connections(self):
        mod = _load_module("wpc_w6", CI_DIR / "webviews_prism_cache.py")
        with mod._PrismUnixSessionPool(self.sock_path) as pool:
            def _put(idx: int) -> bool:
                return mod._prism_ac_put(
                    self.sock_path, f"a{idx:063x}", f"test/{idx}.test.ts", "unit", "ov1", f"pass {idx}\n",
                    session=pool.get(),
                )
            def _get(idx: int) -> str | None:
                return mod._prism_ac_get(
                    self.sock_path, f"a{idx:063x}", f"test/{idx}.test.ts", "unit", "ov1",
                    session=pool.get(),
                )
            with concurrent.futures.ThreadPoolExecutor(max_workers=2) as tp:
                self.assertTrue(all(tp.map(_put, range(20))))
                present = mod._prism_ac_has(self.sock_path, [f"a{i:063x}" for i in range(20)], session=pool.get())
                self.assertEqual(len(present), 20)
                got = list(tp.map(_get, range(20)))
            self.assertTrue(all(g == f"pass {i}\n" for i, g in enumerate(got)))
        # 20 PUT + 1 HAS + 20 GET = 41 HTTP requests over <= 3 keep-alive connections!
        self.assertLessEqual(self.server.accept_count, 3)
        self.assertEqual(self.server.request_count, 41)

    def test_static_checks_cargo_locks_verify_local_react_doctor_bundle_matrix_keepalive(self):
        sc = _load_module("sc_w6", CI_DIR / "fast_gate_static_checks.py")
        start = self.server.accept_count
        with sc._PrismUnixSession(self.sock_path) as sess:
            for i in range(6):
                self.assertTrue(sc._head_ac_put(self.sock_path, f"1{i:063x}", f"g{i}", (0, f"ok {i}", 0.1), "/repo", session=sess))
            pres = sc._prismd_ac_has(self.sock_path, sc.HEAD_CACHE_PRISM_SCOPE, [f"1{i:063x}" for i in range(6)], session=sess)
            self.assertEqual(len(pres or set()), 6)
            for i in range(6):
                res = sc._head_ac_get(self.sock_path, f"1{i:063x}", f"g{i}", "/repo", session=sess)
                self.assertIsNotNone(res)
                self.assertEqual(res[0], 0)
        self.assertEqual(self.server.accept_count - start, 1)

        vl = _load_module("vl_w6", CI_DIR / "fast_gate_verify_local.py")
        start = self.server.accept_count
        with vl._PrismUnixSession(self.sock_path) as sess:
            for i in range(5):
                self.assertTrue(vl._prism_ac_put(self.sock_path, f"2{i:063x}", f"c{i}", 0, f"out {i}", session=sess))
            pres = vl._prism_ac_has(self.sock_path, [f"2{i:063x}" for i in range(5)], session=sess)
            self.assertEqual(len(pres), 5)
            for i in range(5):
                self.assertEqual(vl._prism_ac_get(self.sock_path, f"2{i:063x}", f"c{i}", session=sess), (0, f"out {i}"))
        self.assertEqual(self.server.accept_count - start, 1)

        cl = _load_module("cl_w6", CI_DIR / "fast_gate_cargo_locks.py")
        start = self.server.accept_count
        with cl._PrismUnixSession(self.sock_path) as sess:
            self.assertTrue(cl._prism_ac_put(self.sock_path, f"3{'0'*63}", 0, set(), "clean", session=sess))
            self.assertEqual(cl._prism_ac_has(self.sock_path, [f"3{'0'*63}"], session=sess), {f"3{'0'*63}"})
            self.assertEqual(cl._prism_ac_get(self.sock_path, f"3{'0'*63}", session=sess), (0, set(), "clean"))
        self.assertEqual(self.server.accept_count - start, 1)

        wbm = _load_module("wbm_w6", CI_DIR / "web_bundle_matrix_prism_cache.py")
        start = self.server.accept_count
        with wbm._PrismUnixSession(self.sock_path) as sess:
            for i in range(5):
                self.assertTrue(wbm._prism_ac_put(self.sock_path, f"4{i:063x}", f"job{i}", "ov", session=sess))
            self.assertEqual(len(wbm._prism_ac_has(self.sock_path, [f"4{i:063x}" for i in range(5)], session=sess)), 5)
            for i in range(5):
                self.assertTrue(wbm._prism_ac_get(self.sock_path, f"4{i:063x}", f"job{i}", "ov", session=sess))
        self.assertEqual(self.server.accept_count - start, 1)

        rd = _load_module("rd_w6", CI_DIR / "react_doctor_gate.py")
        start = self.server.accept_count
        self.server.close_after_first = True
        with rd._PrismUnixSession(self.sock_path) as sess:
            self.assertTrue(rd._prism_ac_put_report_bytes(self.sock_path, f"5{'0'*63}", "webviews", "full", b'{"diagnostics":[]}', session=sess))
            self.assertEqual(rd._prism_ac_has(self.sock_path, [f"5{'0'*63}"], session=sess), {f"5{'0'*63}"})
            got = rd._prism_ac_get_report_bytes(self.sock_path, f"5{'0'*63}", "webviews", session=sess)
            self.assertIsNotNone(got)
        # Reconnected once after close_after_first -> 2 accepts for 3 requests!
        self.assertLessEqual(self.server.accept_count - start, 2)


if __name__ == "__main__":
    unittest.main()
