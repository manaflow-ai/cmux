#!/usr/bin/env python3
"""Unit + real prismd integration tests for test_execution_registry_prism_cache."""
from __future__ import annotations

import contextlib
import http.server
import io
import os
from pathlib import Path
import shutil
import socketserver
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock

CI_DIR = Path(__file__).resolve().parents[1]
if str(CI_DIR) not in sys.path:
    sys.path.insert(0, str(CI_DIR))

import test_execution_registry_prism_cache as cache  # noqa: E402
import validate_test_execution_registry as validator  # noqa: E402


class _FakePrismACServer(socketserver.UnixStreamServer):
    allow_reuse_address = True

    def __init__(self, sock_path: str) -> None:
        self.store: dict[str, bytes] = {}
        self.gets = 0
        self.puts = 0
        super().__init__(sock_path, _FakePrismACHandler)


class _FakePrismACHandler(http.server.BaseHTTPRequestHandler):
    def log_message(self, format: str, *args: object) -> None:  # noqa: A002
        return

    def do_GET(self) -> None:  # noqa: N802
        self.server.gets += 1  # type: ignore[attr-defined]
        body = self.server.store.get(self.path)  # type: ignore[attr-defined]
        if body is None:
            self.send_response(404)
            self.end_headers()
            return
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_PUT(self) -> None:  # noqa: N802
        self.server.puts += 1  # type: ignore[attr-defined]
        length = int(self.headers.get("Content-Length", "0"))
        self.server.store[self.path] = self.rfile.read(length)  # type: ignore[attr-defined]
        self.send_response(200)
        self.end_headers()


def _init_registry_repo(root: Path, unregistered: bool = False) -> None:
    subprocess.run(["git", "init", "-q"], cwd=root, check=True)
    subprocess.run(["git", "config", "user.email", "test@example.com"], cwd=root, check=True)
    subprocess.run(["git", "config", "user.name", "Test"], cwd=root, check=True)
    (root / ".github" / "workflows").mkdir(parents=True, exist_ok=True)
    (root / "tests" / "test-execution.d").mkdir(parents=True, exist_ok=True)
    (root / "tests" / "test_demo.py").write_text("assert True\n", encoding="utf-8")
    (root / ".github" / "workflows" / "ci.yml").write_text(
        "name: CI\non: push\njobs:\n  g:\n    runs-on: cmux-fleet-linux-x64\n    steps:\n      - run: python3 tests/test_demo.py\n",
        encoding="utf-8",
    )
    if not unregistered:
        (root / "tests" / "test-execution.d" / "demo.toml").write_text(
            "[[test]]\npath = \"tests/test_demo.py\"\nlane = \"linux-guard\"\n",
            encoding="utf-8",
        )
    subprocess.run(["git", "add", "."], cwd=root, check=True)
    subprocess.run(["git", "commit", "-q", "-m", "init"], cwd=root, check=True)


class TestExecutionRegistryPrismCacheTests(unittest.TestCase):
    def test_yield_if_set_and_disable_flags(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            sock = Path(td) / "prismd.sock"
            srv = _FakePrismACServer(str(sock))
            t = threading.Thread(target=srv.serve_forever, daemon=True, kwargs={"poll_interval": 0.01})
            t.start()
            try:
                self.assertEqual(cache.resolve_prism_socket({"PRISM_DAEMON_SOCKET": ""}), "")
                self.assertEqual(cache.resolve_prism_socket({"PRISM_DAEMON_SOCKET": str(sock)}), str(sock))
                self.assertEqual(
                    cache.resolve_prism_socket({"PRISM_DAEMON_SOCKET": str(sock), "CMUX_PRISMD_DISABLE": "1"}),
                    "",
                )
                self.assertEqual(
                    cache.resolve_prism_socket(
                        {"PRISM_DAEMON_SOCKET": str(sock), "CMUX_TEST_EXECUTION_REGISTRY_NO_PRISM_CACHE": "1"}
                    ),
                    "",
                )
                self.assertEqual(
                    cache.resolve_prism_socket({"PRISM_DAEMON_SOCKET": str(sock), "CMUX_PRISM_DAEMON": "no"}),
                    "",
                )
            finally:
                srv.shutdown()
                srv.server_close()

    def test_tree_key_cross_commit_commit_key_warnings_and_invalidation(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tdp = Path(td)
            repo = tdp / "repo"
            repo.mkdir()
            _init_registry_repo(repo, unregistered=False)
            sock = tdp / "prismd.sock"
            srv = _FakePrismACServer(str(sock))
            t = threading.Thread(target=srv.serve_forever, daemon=True, kwargs={"poll_interval": 0.01})
            t.start()
            try:
                env = {
                    "PRISM_DAEMON_SOCKET": str(sock),
                    "CMUX_PRISMD_DISABLE": "0",
                    "CMUX_TEST_EXECUTION_REGISTRY_NO_PRISM_CACHE": "0",
                }
                with mock.patch.dict(os.environ, env, clear=False):
                    # 1. Zero-warning clean pass populates tree_key
                    buf1 = io.StringIO()
                    with contextlib.redirect_stdout(buf1):
                        rc1 = validator.main(["--repo-root", str(repo)])
                    self.assertEqual(rc1, 0, buf1.getvalue())
                    self.assertIn("Python test execution registry valid: 1 tests (linux-guard=1)", buf1.getvalue())
                    self.assertEqual(srv.puts, 1)

                    # 2. Warm hit skips registry_findings completely
                    buf2 = io.StringIO()
                    with mock.patch.object(validator, "registry_findings", side_effect=AssertionError("should hit tree AC")):
                        with contextlib.redirect_stdout(buf2):
                            rc2 = validator.main(["--repo-root", str(repo)])
                    self.assertEqual(rc2, 0)
                    self.assertEqual(buf2.getvalue(), buf1.getvalue())

                    # 3. New commit with IDENTICAL tree (empty commit) hits tree_key across commits!
                    subprocess.run(["git", "commit", "-q", "--allow-empty", "-m", "empty"], cwd=repo, check=True)
                    buf3 = io.StringIO()
                    with mock.patch.object(validator, "registry_findings", side_effect=AssertionError("should hit cross-commit tree AC")):
                        with contextlib.redirect_stdout(buf3):
                            rc3 = validator.main(["--repo-root", str(repo)])
                    self.assertEqual(rc3, 0)
                    self.assertEqual(buf3.getvalue(), buf1.getvalue())

                    # 4. --write bypasses cache
                    with mock.patch.object(validator, "register_derivable", return_value=[]):
                        with mock.patch.object(validator, "rederive_lanes", return_value=[]):
                            buf_w = io.StringIO()
                            with contextlib.redirect_stdout(buf_w):
                                self.assertEqual(validator.main(["--repo-root", str(repo), "--write"]), 0)
                    self.assertEqual(srv.puts, 1)

                    # 5. Dirty untracked file invalidates cleanly
                    (repo / "tests" / "test_untracked.py").write_text("assert True\n", encoding="utf-8")
                    tk, ck = cache.compute_ac_keys(
                        root=repo, base_sha="", pr_lanes="", warn_only=False, script_paths=[Path(validator.__file__)]
                    )
                    self.assertIsNone(tk)
                    self.assertIsNone(ck)
                    (repo / "tests" / "test_untracked.py").unlink()

                    # 6. Add unregistered test (produces warning, exits 0) -> populates commit_key (NOT tree_key)
                    # and replays warnings + GITHUB_STEP_SUMMARY dynamically on hit!
                    (repo / "tests" / "test_extra.py").write_text("assert True\n", encoding="utf-8")
                    subprocess.run(["git", "add", "."], cwd=repo, check=True)
                    subprocess.run(["git", "commit", "-q", "-m", "add unregistered test"], cwd=repo, check=True)
                    buf_warn1 = io.StringIO()
                    with contextlib.redirect_stdout(buf_warn1):
                        rc_w1 = validator.main(["--repo-root", str(repo)])
                    self.assertEqual(rc_w1, 0, buf_warn1.getvalue())
                    self.assertIn("warning: tests/test_extra.py", buf_warn1.getvalue())
                    self.assertEqual(srv.puts, 2)

                    summary_file = tdp / "step_summary.md"
                    with mock.patch.dict(os.environ, {"GITHUB_STEP_SUMMARY": str(summary_file), "GITHUB_ACTIONS": "true"}):
                        buf_warn2 = io.StringIO()
                        with mock.patch.object(validator, "registry_findings", side_effect=AssertionError("should hit commit AC")):
                            with contextlib.redirect_stdout(buf_warn2):
                                rc_w2 = validator.main(["--repo-root", str(repo)])
                    self.assertEqual(rc_w2, 0)
                    self.assertIn("::warning file=tests/test_extra.py::", buf_warn2.getvalue())
                    self.assertTrue(summary_file.exists())
                    self.assertIn("tests/test_extra.py", summary_file.read_text(encoding="utf-8"))

                    # 7. Failing validation (invalid lane) is NEVER cached
                    (repo / "tests" / "test-execution.d" / "demo.toml").write_text(
                        "[[test]]\npath = \"tests/test_missing_file.py\"\nlane = \"linux-guard\"\n",
                        encoding="utf-8",
                    )
                    subprocess.run(["git", "add", "."], cwd=repo, check=True)
                    subprocess.run(["git", "commit", "-q", "-m", "bad lane"], cwd=repo, check=True)
                    buf_err = io.StringIO()
                    with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(buf_err):
                        rc_err = validator.main(["--repo-root", str(repo)])
                    self.assertEqual(rc_err, 1)
                    self.assertEqual(srv.puts, 2)
            finally:
                srv.shutdown()
                srv.server_close()

    def test_real_prismd_end_to_end_when_installed(self) -> None:
        prismd = shutil.which("prismd") or "/opt/cmux/prism/prismd"
        if not os.path.exists(prismd):
            self.skipTest("prismd not installed")
        with tempfile.TemporaryDirectory() as td:
            tdp = Path(td)
            repo = tdp / "repo"
            repo.mkdir()
            _init_registry_repo(repo, unregistered=False)
            cas = tdp / "cas"
            ac = tdp / "ac"
            sock = tdp / "prismd.sock"
            cas.mkdir()
            ac.mkdir()
            proc = subprocess.Popen(
                [prismd, "serve", str(cas), "--read-only", "--socket", str(sock), "--ac-cache-dir", str(ac), "--ac-cache-mb", "16"],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            try:
                for _ in range(100):
                    if sock.exists():
                        break
                    time.sleep(0.02)
                self.assertTrue(sock.exists(), "prismd socket did not start")
                env = os.environ.copy()
                env["PRISM_DAEMON_SOCKET"] = str(sock)
                env.pop("CMUX_PRISMD_DISABLE", None)
                env.pop("CMUX_TEST_EXECUTION_REGISTRY_NO_PRISM_CACHE", None)
                cmd = [sys.executable, "-B", str(CI_DIR / "validate_test_execution_registry.py"), "--repo-root", str(repo)]
                r1 = subprocess.run(cmd, env=env, capture_output=True, text=True, check=True)
                r2 = subprocess.run(cmd, env=env, capture_output=True, text=True, check=True)
                self.assertEqual(r1.stdout, r2.stdout)
                self.assertIn("Python test execution registry valid: 1 tests (linux-guard=1)", r2.stdout)
            finally:
                proc.terminate()
                try:
                    proc.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    proc.kill()


    def test_large_warnings_use_bounded_zlib_compression(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            sock = Path(td) / "prismd.sock"
            srv = _FakePrismACServer(str(sock))
            t = threading.Thread(target=srv.serve_forever, daemon=True, kwargs={"poll_interval": 0.01})
            t.start()
            try:
                digest = "c" * 64
                meta = {
                    "base_commit_oid": "",
                    "comparison_commit_oid": "",
                    "head_commit_oid": "d" * 40,
                    "head_tree_oid": "e" * 40,
                    "kind": "commit",
                    "pr_lanes": "feat-cmux-next",
                    "pyyaml_available": True,
                    "schema": cache.PRISM_AC_SCHEMA,
                    "scripts": [],
                    "warn_only": True,
                }
                big_warnings = [f"tests/test_mod_{i}.py: warning text line for compression test" for i in range(2500)]
                self.assertTrue(
                    cache.ac_put_verdict(
                        str(sock), digest, meta, warnings=big_warnings, discovered=2500, lane_counts={"linux-guard": 2500}
                    )
                )
                got = cache.ac_get_verdict(str(sock), digest, meta)
                self.assertIsNotNone(got)
                self.assertEqual(got["warnings"], big_warnings)
            finally:
                srv.shutdown()
                srv.server_close()

if __name__ == "__main__":
    unittest.main()
