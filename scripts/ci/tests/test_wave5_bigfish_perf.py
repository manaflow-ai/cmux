#!/usr/bin/env python3
"""Unit tests for Track G Wave 5 CI hot-path optimizations:
1. Batched git cat-file --batch / --batch-check in ios_link_ffi_key.py
2. Batched git cat-file --batch in egress_new_sites.py and ui_proof_verdict.py
3. HTTP/1.1 keep-alive AF_UNIX session reuse across prismd AC clients
4. Parallel 2-level worktree teardown + core.fsync=none across 7 CI shell scripts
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
import types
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
        "GIT_AUTHOR_NAME": "t",
        "GIT_AUTHOR_EMAIL": "t@example.com",
        "GIT_COMMITTER_NAME": "t",
        "GIT_COMMITTER_EMAIL": "t@example.com",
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
        self.force_http10 = False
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
            if srv.force_http10:
                self.protocol_version = "HTTP/1.0"
                self.close_connection = True
            elif srv.close_after_first and req_num == 1:
                self.close_connection = True
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            if self.close_connection:
                self.send_header("Connection", "close")
            else:
                self.send_header("Connection", "keep-alive")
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


class IosLinkFfiKeyBatchTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="wave5-ffi-key-")
        self.addCleanup(self.tmp.cleanup)
        self.repo = Path(self.tmp.name) / "repo"
        self.repo.mkdir()
        _git(self.repo, "init", "-q")

        def write(rel: str, text: str) -> None:
            p = self.repo / rel
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_text(text, encoding="utf-8")

        write(
            "cmux-tui/Cargo.toml",
            '[workspace]\nmembers = ["crates/a", "crates/b"]\n\n'
            '[workspace.dependencies]\ncrate-b = { path = "crates/b" }\n\n'
            '[patch.crates-io]\npatched-c = { path = "vendor/c" }\n',
        )
        write("cmux-tui/Cargo.lock", "# lock\n")
        write("cmux-tui/rust-toolchain.toml", '[toolchain]\nchannel = "1.85.0"\n')
        write(
            "cmux-next-ios/rust/crates/cmux-mobile-link-ffi/Cargo.toml",
            '[package]\nname = "cmux-mobile-link-ffi"\nversion = "0.1.0"\n'
            'workspace = "../../../../cmux-tui"\n\n'
            '[dependencies]\ncrate-a = { path = "../../../../cmux-tui/crates/a" }\n',
        )
        write(
            "cmux-tui/crates/a/Cargo.toml",
            '[package]\nname = "crate-a"\nversion = "0.1.0"\n\n'
            '[dependencies]\ncrate-b = { workspace = true }\n',
        )
        write("cmux-tui/crates/b/Cargo.toml", '[package]\nname = "crate-b"\nversion = "0.1.0"\n')
        write("cmux-tui/vendor/c/Cargo.toml", '[package]\nname = "patched-c"\nversion = "0.1.0"\n')
        write("cmux-next-ios/rust/scripts/build-xcframework.sh", "#!/bin/sh\n")
        write("cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileLinkFFI/CmuxMobileLinkFFI.swift", "// swift\n")
        _git(self.repo, "add", ".")
        _git(self.repo, "commit", "-q", "-m", "init")

    def test_batched_matches_unbatched_exactly(self):
        mod = _load_module("ios_link_ffi_key_t", CI_DIR / "ios_link_ffi_key.py")
        mod.REPO = str(self.repo)
        fast_inputs = mod.identified_inputs("HEAD")
        fast_paths = mod.input_paths("HEAD")

        orig_git = mod.git
        mod.git = lambda ref, *args: orig_git(ref, *args)
        try:
            slow_inputs = mod.identified_inputs("HEAD")
            slow_paths = mod.input_paths("HEAD")
        finally:
            mod.git = orig_git

        self.assertEqual(fast_paths, slow_paths)
        self.assertEqual(fast_inputs, slow_inputs)
        pkg_names = set(fast_paths[0])
        self.assertIn("cmux-next-ios/rust/crates/cmux-mobile-link-ffi", pkg_names)
        self.assertIn("cmux-tui/crates/a", pkg_names)
        self.assertIn("cmux-tui/crates/b", pkg_names)
        self.assertIn("cmux-tui/vendor/c", pkg_names)
        input_keys = {p for p, _ in fast_inputs}
        self.assertNotIn("cmux-tui/.cargo/config.toml", input_keys)
        self.assertIn("cmux-tui/Cargo.lock", input_keys)

    def test_missing_fixed_file_raises(self):
        mod = _load_module("ios_link_ffi_key_t2", CI_DIR / "ios_link_ffi_key.py")
        _git(self.repo, "rm", "-q", "cmux-tui/rust-toolchain.toml")
        _git(self.repo, "commit", "-q", "-m", "rm toolchain")
        mod.REPO = str(self.repo)
        with self.assertRaises(subprocess.CalledProcessError):
            mod.identified_inputs("HEAD")


class EgressNewSitesBatchTests(unittest.TestCase):
    def _load_egress_with_stubs(self):
        fake_egress = types.ModuleType("test_egress_gate")
        fake_egress.COMPILED = {".rs", ".swift"}
        fake_egress.GATES = ("cmux-tui/crates/cmux-egress/",)
        fake_egress.sites_in = (
            lambda text, rel: {"reqwest": text.count("reqwest::Client")} if "reqwest::Client" in text else {}
        )

        fake_outbound = types.ModuleType("test_outbound_hosts")
        fake_outbound.SCAN = ("cmux-tui/",)

        fake_routes = types.ModuleType("test_classic_cloud_routes")
        fake_routes.in_scope = lambda rel, prefixes: any(rel.startswith(p) for p in prefixes)

        with mock.patch.dict(
            sys.modules,
            {
                "test_egress_gate": fake_egress,
                "test_outbound_hosts": fake_outbound,
                "test_classic_cloud_routes": fake_routes,
            },
        ):
            return _load_module("egress_new_sites_t", CI_DIR / "egress_new_sites.py")

    def test_batched_matches_unbatched_on_add_modify_rename(self):
        mod = self._load_egress_with_stubs()
        with tempfile.TemporaryDirectory(prefix="wave5-egress-") as tmp:
            repo = Path(tmp) / "repo"
            repo.mkdir()
            _git(repo, "init", "-q")
            for rel, body in [
                ("cmux-tui/src/existing.rs", "let a = reqwest::Client::new();\n"),
                ("cmux-tui/src/clean.rs", "fn ok() {}\n"),
                ("cmux-tui/src/renamed_old.rs", "let r = reqwest::Client::new();\n"),
            ]:
                p = repo / rel
                p.parent.mkdir(parents=True, exist_ok=True)
                p.write_text(body, encoding="utf-8")
            _git(repo, "add", ".")
            _git(repo, "commit", "-q", "-m", "base")
            base = _git(repo, "rev-parse", "HEAD").strip()

            (repo / "cmux-tui/src/existing.rs").write_text(
                "let a = reqwest::Client::new();\nlet b = reqwest::Client::new();\n", encoding="utf-8"
            )
            (repo / "cmux-tui/src/clean.rs").write_text("fn ok2() {}\n", encoding="utf-8")
            (repo / "cmux-tui/src/renamed_old.rs").rename(repo / "cmux-tui/src/renamed_new.rs")
            (repo / "cmux-tui/src/brand_new.rs").write_text(
                "reqwest::Client::new(); reqwest::Client::new();\n", encoding="utf-8"
            )
            _git(repo, "add", "-A")
            _git(repo, "commit", "-q", "-m", "head")
            head = _git(repo, "rev-parse", "HEAD").strip()

            fast = mod.new_sites(repo, base, head)
            orig_git = mod.git
            mod.git = lambda r, *a: orig_git(r, *a)
            try:
                slow = mod.new_sites(repo, base, head)
            finally:
                mod.git = orig_git

            self.assertEqual(fast, slow)
            self.assertEqual(len(fast), 2)
            self.assertTrue(any("existing.rs: 1 new reqwest" in s for s in fast))
            self.assertTrue(any("brand_new.rs: 2 new reqwest" in s for s in fast))


class UiProofVerdictBatchTests(unittest.TestCase):
    def test_base_source_reads_multiple_files_via_single_cat_file_batch(self):
        mod = _load_module("ui_proof_verdict_t", CI_DIR / "ui_proof_verdict.py")
        with tempfile.TemporaryDirectory(prefix="wave5-uiproof-") as tmp:
            repo = Path(tmp) / "repo"
            repo.mkdir()
            _git(repo, "init", "-q")
            for rel, body in [
                ("webviews/src/A.tsx", "export const A = 1;\n"),
                ("webviews/src/B.tsx", "export const B = 2;\n"),
            ]:
                p = repo / rel
                p.parent.mkdir(parents=True, exist_ok=True)
                p.write_text(body, encoding="utf-8")
            _git(repo, "add", ".")
            _git(repo, "commit", "-q", "-m", "parent")
            (repo / "webviews/src/A.tsx").write_text("export const A = 10;\n", encoding="utf-8")
            (repo / "webviews/src/B.tsx").write_text("export const B = 20;\n", encoding="utf-8")
            (repo / "webviews/src/NewView.tsx").write_text("export const NewView = () => null;\n", encoding="utf-8")
            _git(repo, "add", ".")
            _git(repo, "commit", "-q", "-m", "head")

            old_cwd = os.getcwd()
            os.chdir(repo)
            try:
                calls = []
                orig_run = mod.run_bounded

                def spy(cmd, *args, **kwargs):
                    calls.append(list(cmd))
                    return orig_run(cmd, *args, **kwargs)

                with mock.patch.object(mod, "run_bounded", side_effect=spy):
                    text = mod.base_source(["webviews/src/NewView.tsx"])
            finally:
                os.chdir(old_cwd)

            self.assertIn("export const A = 1;", text)
            self.assertIn("export const B = 2;", text)
            self.assertEqual(len(calls), 1)
            self.assertEqual(calls[0][:3], ["git", "cat-file", "--batch"])


class PrismKeepAliveSessionTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="wave5-prism-")
        self.addCleanup(self.tmp.cleanup)
        self.sock_path = os.path.join(self.tmp.name, "prismd.sock")
        self.server = _UnixKeepAliveHTTPServer(self.sock_path, _make_prism_handler())
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True, kwargs={"poll_interval": 0.01})
        self.thread.start()
        self.addCleanup(self._stop_server)

    def _stop_server(self):
        self.server.shutdown()
        self.server.server_close()

    def test_reuse_package_results_keepalive_reuses_single_connection(self):
        mod = _load_module("reuse_pkg_t", CI_DIR / "reuse_package_results.py")
        keys = {f"Pkg{i}": f"key{i:04d}" for i in range(12)}
        written = mod.prism_record_passes(self.sock_path, keys, list(keys.keys()), overlay_digest="ov1")
        self.assertEqual(written, 12)
        accepts_after_put = self.server.accept_count
        self.assertEqual(accepts_after_put, 1, f"expected 1 keep-alive conn for 12 PUTs, got {accepts_after_put}")

        found = mod.prism_lookup_passes(self.sock_path, list(keys.keys()), keys, overlay_digest="ov1")
        self.assertEqual(len(found), 12)
        accepts_after_get = self.server.accept_count
        self.assertEqual(accepts_after_get, 2, f"expected 1 keep-alive conn for HAS+12 GETs, got {accepts_after_get - accepts_after_put}")
        self.assertEqual(self.server.request_count, 12 + 1 + 12)

    def test_run_python_test_lane_session_reconnects_after_server_close_and_http10(self):
        mod = _load_module("rpl_t", CI_DIR / "run_python_test_lane.py")
        self.server.close_after_first = True
        with mod._PrismUnixSession(self.sock_path) as sess:
            for i in range(5):
                ok = mod._prism_ac_put(
                    self.sock_path,
                    f"{i:064x}",
                    {"schema": mod._PRISM_LANE_AC_SCHEMA, "ok": True, "output": f"out-{i}"},
                    session=sess,
                )
                self.assertTrue(ok)
            present = mod._prism_ac_has_batch(self.sock_path, [f"{i:064x}" for i in range(5)], session=sess)
            self.assertEqual(len(present or set()), 5)
            for i in range(5):
                doc = mod._prism_ac_get(self.sock_path, f"{i:064x}", session=sess)
                self.assertIsNotNone(doc)
                self.assertEqual(doc["output"], f"out-{i}")
        self.assertEqual(self.server.accept_count, 2)

        self.server.close_after_first = False
        self.server.force_http10 = True
        with mod._PrismUnixSession(self.sock_path) as sess:
            doc = mod._prism_ac_get(self.sock_path, f"{0:064x}", session=sess)
            self.assertIsNotNone(doc)
            self.assertEqual(doc["output"], "out-0")

    def test_shell_guards_and_run_ci_guards_keepalive_sessions(self):
        sg = _load_module("sg_t", CI_DIR / "shell_guards_reading_changes.py")
        with sg._PrismUnixSession(self.sock_path) as sess:
            for i in range(8):
                self.assertTrue(
                    sg._prism_ac_put(
                        self.sock_path,
                        f"a{i:063x}",
                        {"schema": sg._PRISM_SHELL_AC_SCHEMA, "ok": True, "guard": f"g{i}", "output": f"ok-{i}"},
                        session=sess,
                    )
                )
            present = sg._prism_ac_has(self.sock_path, [f"a{i:063x}" for i in range(8)], session=sess)
            self.assertEqual(len(present), 8)
            for i in range(8):
                doc = sg._prism_ac_get(self.sock_path, f"a{i:063x}", session=sess)
                self.assertEqual(doc["output"], f"ok-{i}")
        self.assertEqual(self.server.accept_count, 1)

        rcg = _load_module("rcg_t", CI_DIR / "run_ci_guards.py")
        before_accepts = self.server.accept_count
        with rcg._PrismUnixSessionPool(self.sock_path) as pool:
            def _worker(idx: int) -> bool:
                s = pool.get()
                dk = f"b{idx:063x}"
                ok = rcg._prism_ac_put(
                    self.sock_path,
                    dk,
                    {"schema": rcg._PRISM_GUARDS_AC_SCHEMA, "ok": True, "output": f"g-{idx}", "checks": {}},
                    session=s,
                )
                doc = rcg._prism_ac_get(self.sock_path, dk, session=s)
                return ok and doc is not None and doc["output"] == f"g-{idx}"

            with concurrent.futures.ThreadPoolExecutor(max_workers=2) as tp:
                results = list(tp.map(_worker, range(16)))
        self.assertTrue(all(results))
        self.assertLessEqual(self.server.accept_count - before_accepts, 2)


class ParallelWorktreeTeardownScriptTests(unittest.TestCase):
    SCRIPTS = (
        "cmux-next-ios-sim.sh",
        "react-apps-check-fleet.sh",
        "webviews-tests-new-reds.sh",
        "lint-ios-conventions-diff.sh",
        "mobile-old-phones.sh",
        "nightly-next-car-guard.sh",
        "web-perf-bootstrap.sh",
    )

    def test_scripts_use_parallel_teardown_and_fsync_none_and_parse(self):
        for name in self.SCRIPTS:
            p = CI_DIR / name
            txt = p.read_text(encoding="utf-8")
            with self.subTest(script=name):
                self.assertNotIn("worktree remove --force", txt)
                self.assertIn("core.fsync", txt)
                self.assertIn("xargs -0 -P 8", txt)
                self.assertIn("worktree prune", txt)
                proc = subprocess.run(["bash", "-n", str(p)], capture_output=True, text=True)
                self.assertEqual(proc.returncode, 0, proc.stderr)


if __name__ == "__main__":
    unittest.main()
