#!/usr/bin/env python3
"""Unit + real prismd integration tests for workflow_paths_cover_inputs_prism_cache."""
from __future__ import annotations

import contextlib
import http.server
import io
import json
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

import workflow_paths_cover_inputs as checker  # noqa: E402
import workflow_paths_cover_inputs_prism_cache as cache  # noqa: E402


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


def _init_git_repo(root: Path, with_gap: bool = False) -> None:
    subprocess.run(["git", "init", "-q"], cwd=root, check=True)
    subprocess.run(["git", "config", "user.email", "test@example.com"], cwd=root, check=True)
    subprocess.run(["git", "config", "user.name", "Test"], cwd=root, check=True)
    wf = root / ".github" / "workflows"
    wf.mkdir(parents=True, exist_ok=True)
    tests = root / "tests"
    tests.mkdir(parents=True, exist_ok=True)
    (tests / "helper.txt").write_text("ok\n", encoding="utf-8")
    (tests / "test_demo.py").write_text(
        "from pathlib import Path\n(Path(__file__).resolve().parent / 'helper.txt').read_text()\n",
        encoding="utf-8",
    )
    paths_block = "      - tests/test_demo.py\n" if with_gap else "      - tests/**\n"
    (wf / "demo.yml").write_text(
        f"name: Demo\non:\n  pull_request:\n    paths:\n{paths_block}jobs:\n  t:\n    runs-on: cmux-fleet-linux-x64\n    steps:\n      - run: python3 tests/test_demo.py\n",
        encoding="utf-8",
    )
    subprocess.run(["git", "add", "."], cwd=root, check=True)
    subprocess.run(["git", "commit", "-q", "-m", "init"], cwd=root, check=True)


class WorkflowPathsCoverInputsPrismCacheTests(unittest.TestCase):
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
                        {"PRISM_DAEMON_SOCKET": str(sock), "CMUX_WORKFLOW_PATHS_COVER_INPUTS_NO_PRISM_CACHE": "1"}
                    ),
                    "",
                )
                self.assertEqual(
                    cache.resolve_prism_socket({"PRISM_DAEMON_SOCKET": str(sock), "CMUX_PRISM_DAEMON": "false"}),
                    "",
                )
            finally:
                srv.shutdown()
                srv.server_close()

    def test_roundtrip_modes_dirty_invalidation_and_no_failure_caching(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tdp = Path(td)
            repo = tdp / "repo"
            repo.mkdir()
            _init_git_repo(repo, with_gap=False)
            sock = tdp / "prismd.sock"
            srv = _FakePrismACServer(str(sock))
            t = threading.Thread(target=srv.serve_forever, daemon=True, kwargs={"poll_interval": 0.01})
            t.start()
            try:
                env = {
                    "PRISM_DAEMON_SOCKET": str(sock),
                    "CMUX_PRISMD_DISABLE": "0",
                    "CMUX_WORKFLOW_PATHS_COVER_INPUTS_NO_PRISM_CACHE": "0",
                }
                with mock.patch.dict(os.environ, env, clear=False):
                    # 1. Cold miss -> runs find_gaps and caches pass verdict + stdout
                    buf1 = io.StringIO()
                    with contextlib.redirect_stdout(buf1):
                        rc1 = checker.main(["--root", str(repo)])
                    self.assertEqual(rc1, 0)
                    self.assertIn("0 gap(s) in 1 path-filtered workflow(s)", buf1.getvalue())
                    self.assertEqual(srv.puts, 1)

                    # 2. Warm hit skips find_gaps completely and replays exact stdout
                    buf2 = io.StringIO()
                    with mock.patch.object(checker, "find_gaps", side_effect=AssertionError("should hit AC")):
                        with contextlib.redirect_stdout(buf2):
                            rc2 = checker.main(["--root", str(repo)])
                    self.assertEqual(rc2, 0)
                    self.assertEqual(buf2.getvalue(), buf1.getvalue())

                    # 3. --json mode uses distinct key and caches valid JSON output
                    buf_j1 = io.StringIO()
                    with contextlib.redirect_stdout(buf_j1):
                        self.assertEqual(checker.main(["--root", str(repo), "--json"]), 0)
                    self.assertEqual(srv.puts, 2)
                    parsed = json.loads(buf_j1.getvalue())
                    self.assertEqual(parsed["gaps"], [])
                    buf_j2 = io.StringIO()
                    with mock.patch.object(checker, "find_gaps", side_effect=AssertionError("should hit json AC")):
                        with contextlib.redirect_stdout(buf_j2):
                            self.assertEqual(checker.main(["--root", str(repo), "--json"]), 0)
                    self.assertEqual(buf_j2.getvalue(), buf_j1.getvalue())

                    # 4. Non-repo-root subdir skips caching cleanly
                    sub = repo / "tests"
                    d_sub, m_sub = cache.compute_ac_key(
                        root=sub, json_mode=False, unknown_mode=False, script_paths=[Path(checker.__file__)]
                    )
                    self.assertIsNone(d_sub)
                    self.assertIsNone(m_sub)

                    # 5. Dirty untracked file invalidates cleanly (does not hit AC)
                    (repo / "untracked.txt").write_text("dirty\n", encoding="utf-8")
                    d_dirty, _ = cache.compute_ac_key(
                        root=repo, json_mode=False, unknown_mode=False, script_paths=[Path(checker.__file__)]
                    )
                    self.assertIsNone(d_dirty)
                    (repo / "untracked.txt").unlink()

                    # 6. Failing repo (gap present) is NEVER cached
                    (repo / ".github" / "workflows" / "demo.yml").write_text(
                        "name: Demo\non:\n  pull_request:\n    paths:\n      - tests/test_demo.py\njobs:\n  t:\n    runs-on: cmux-fleet-linux-x64\n    steps:\n      - run: python3 tests/test_demo.py\n",
                        encoding="utf-8",
                    )
                    subprocess.run(["git", "add", "."], cwd=repo, check=True)
                    subprocess.run(["git", "commit", "-q", "-m", "introduce gap"], cwd=repo, check=True)
                    buf_fail = io.StringIO()
                    with contextlib.redirect_stdout(buf_fail):
                        rc_fail = checker.main(["--root", str(repo)])
                    self.assertEqual(rc_fail, 1)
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
            _init_git_repo(repo, with_gap=False)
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
                env.pop("CMUX_WORKFLOW_PATHS_COVER_INPUTS_NO_PRISM_CACHE", None)
                cmd = [sys.executable, "-B", str(CI_DIR / "workflow_paths_cover_inputs.py"), "--root", str(repo)]
                r1 = subprocess.run(cmd, env=env, capture_output=True, text=True, check=True)
                r2 = subprocess.run(cmd, env=env, capture_output=True, text=True, check=True)
                self.assertEqual(r1.stdout, r2.stdout)
                self.assertIn("0 gap(s) in 1 path-filtered workflow(s)", r2.stdout)
            finally:
                proc.terminate()
                try:
                    proc.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    proc.kill()


    def test_large_stdout_uses_bounded_zlib_compression(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            sock = Path(td) / "prismd.sock"
            srv = _FakePrismACServer(str(sock))
            t = threading.Thread(target=srv.serve_forever, daemon=True, kwargs={"poll_interval": 0.01})
            t.start()
            try:
                digest = "a" * 64
                meta = {
                    "json_mode": True,
                    "schema": cache.PRISM_AC_SCHEMA,
                    "scripts": [],
                    "tree_oid": "b" * 40,
                    "unknown_mode": False,
                }
                big_out = ("0 gap(s) in workflow check line\n") * 3000  # ~93KB uncompressed
                self.assertTrue(cache.ac_put_verdict(str(sock), digest, meta, big_out))
                got = cache.ac_get_verdict(str(sock), digest, meta)
                self.assertIsNotNone(got)
                self.assertEqual(got["stdout"], big_out)
            finally:
                srv.shutdown()
                srv.server_close()

if __name__ == "__main__":
    unittest.main()
