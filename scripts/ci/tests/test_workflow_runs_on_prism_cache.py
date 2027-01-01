#!/usr/bin/env python3
"""Unit + real prismd integration tests for workflow_runs_on_prism_cache."""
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

import check_no_hosted_runs_on as hosted  # noqa: E402
import check_runs_on_pools as pools  # noqa: E402
import workflow_runs_on_prism_cache as cache  # noqa: E402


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


def _init_git_repo(root: Path) -> None:
    subprocess.run(["git", "init", "-q"], cwd=root, check=True)
    subprocess.run(["git", "config", "user.email", "test@example.com"], cwd=root, check=True)
    subprocess.run(["git", "config", "user.name", "Test"], cwd=root, check=True)
    wf = root / ".github" / "workflows"
    wf.mkdir(parents=True, exist_ok=True)
    (wf / "ci.yml").write_text(
        "name: CI\non: push\njobs:\n  build:\n    runs-on: ${{ fromJSON(vars.RUNNER_POOLS).linux }}\n    steps:\n      - run: echo ok\n",
        encoding="utf-8",
    )
    subprocess.run(["git", "add", "."], cwd=root, check=True)
    subprocess.run(["git", "commit", "-q", "-m", "init"], cwd=root, check=True)


class WorkflowRunsOnPrismCacheTests(unittest.TestCase):
    def test_yield_if_set_and_disable_flags(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            fake_sock = Path(td) / "prismd.sock"
            fake_sock.touch()
            self.assertEqual(cache.resolve_prism_socket("CMUX_RUNS_ON_POOLS_NO_PRISM_CACHE", {"PRISM_DAEMON_SOCKET": ""}), "")
            self.assertEqual(
                cache.resolve_prism_socket("CMUX_RUNS_ON_POOLS_NO_PRISM_CACHE", {"PRISM_DAEMON_SOCKET": str(fake_sock)}),
                str(fake_sock),
            )
            self.assertEqual(
                cache.resolve_prism_socket(
                    "CMUX_RUNS_ON_POOLS_NO_PRISM_CACHE",
                    {"PRISM_DAEMON_SOCKET": str(fake_sock), "CMUX_PRISMD_DISABLE": "1"},
                ),
                "",
            )
            self.assertEqual(
                cache.resolve_prism_socket(
                    "CMUX_RUNS_ON_POOLS_NO_PRISM_CACHE",
                    {"PRISM_DAEMON_SOCKET": str(fake_sock), "CMUX_PRISM_DAEMON": "false"},
                ),
                "",
            )
            self.assertEqual(
                cache.resolve_prism_socket(
                    "CMUX_RUNS_ON_POOLS_NO_PRISM_CACHE",
                    {"PRISM_DAEMON_SOCKET": str(fake_sock), "CMUX_RUNS_ON_POOLS_NO_PRISM_CACHE": "1"},
                ),
                "",
            )
            self.assertEqual(
                cache.resolve_prism_socket(
                    "CMUX_NO_HOSTED_RUNS_ON_NO_PRISM_CACHE",
                    {"PRISM_DAEMON_SOCKET": str(fake_sock), "CMUX_NO_HOSTED_RUNS_ON_NO_PRISM_CACHE": "1"},
                ),
                "",
            )

    def test_both_checkers_ac_hit_cross_commit_count_dirty_and_failure_bypass(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tdp = Path(td)
            repo = tdp / "repo"
            repo.mkdir()
            _init_git_repo(repo)
            wf = repo / ".github" / "workflows"
            sock = str(tdp / "prismd.sock")
            srv = _FakePrismACServer(sock)
            t = threading.Thread(target=srv.serve_forever, daemon=True, kwargs={"poll_interval": 0.01})
            t.start()
            try:
                env = {
                    "PRISM_DAEMON_SOCKET": sock,
                    "CMUX_PRISMD_DISABLE": "0",
                    "CMUX_PRISM_DAEMON": "1",
                    "CMUX_RUNS_ON_POOLS_NO_PRISM_CACHE": "0",
                    "CMUX_NO_HOSTED_RUNS_ON_NO_PRISM_CACHE": "0",
                }
                with mock.patch.dict(os.environ, env, clear=False):
                    # 1. Cold runs populate both scopes
                    self.assertEqual(pools.main([str(wf)]), 0)
                    self.assertEqual(hosted.main([str(wf)]), 0)
                    self.assertEqual(srv.puts, 2)
                    self.assertTrue(any(k.startswith("/v1/ac/ci-runs-on-pools/") for k in srv.store))
                    self.assertTrue(any(k.startswith("/v1/ac/ci-no-hosted-runs-on/") for k in srv.store))

                    # 2. Warm runs hit AC and skip hits() completely
                    with mock.patch.object(pools, "hits", side_effect=AssertionError("pools should hit AC")):
                        self.assertEqual(pools.main([str(wf)]), 0)
                    with mock.patch.object(hosted, "hits", side_effect=AssertionError("hosted should hit AC")):
                        self.assertEqual(hosted.main([str(wf)]), 0)

                    # 3. Cross-commit O(1) reuse when an unrelated file changes
                    (repo / "README.md").write_text("unrelated\n", encoding="utf-8")
                    subprocess.run(["git", "add", "README.md"], cwd=repo, check=True)
                    subprocess.run(["git", "commit", "-q", "-m", "unrelated"], cwd=repo, check=True)
                    with mock.patch.object(pools, "hits", side_effect=AssertionError("pools cross-commit hit")):
                        self.assertEqual(pools.main([str(wf)]), 0)
                    with mock.patch.object(hosted, "hits", side_effect=AssertionError("hosted cross-commit hit")):
                        self.assertEqual(hosted.main([str(wf)]), 0)

                    # 4. --count bypasses cache
                    buf = io.StringIO()
                    with contextlib.redirect_stdout(buf):
                        self.assertEqual(pools.main(["--count", str(wf)]), 0)
                    self.assertIn("0 jobs in 0 files", buf.getvalue())

                    # 5. Untracked failing workflow invalidates & bypasses cache (no put)
                    (wf / "bad.yml").write_text(
                        "name: Bad\non: push\njobs:\n  b:\n    runs-on: ubuntu-24.04\n    steps: []\n",
                        encoding="utf-8",
                    )
                    with contextlib.redirect_stdout(io.StringIO()):
                        self.assertEqual(pools.main([str(wf)]), 1)
                        self.assertEqual(hosted.main([str(wf)]), 1)
                    self.assertEqual(srv.puts, 2)

                    # 6. Committed failing workflow is never cached
                    subprocess.run(["git", "add", ".github/workflows/bad.yml"], cwd=repo, check=True)
                    subprocess.run(["git", "commit", "-q", "-m", "bad"], cwd=repo, check=True)
                    with contextlib.redirect_stdout(io.StringIO()):
                        self.assertEqual(pools.main([str(wf)]), 1)
                        self.assertEqual(hosted.main([str(wf)]), 1)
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
            _init_git_repo(repo)
            wf = repo / ".github" / "workflows"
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
                for script_name in ("check_runs_on_pools.py", "check_no_hosted_runs_on.py"):
                    cmd = [sys.executable, "-B", str(CI_DIR / script_name), str(wf)]
                    r1 = subprocess.run(cmd, env=env, capture_output=True, text=True, check=True)
                    r2 = subprocess.run(cmd, env=env, capture_output=True, text=True, check=True)
                    self.assertEqual(r1.stdout, "")
                    self.assertEqual(r2.stdout, "")
            finally:
                proc.terminate()
                try:
                    proc.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    proc.kill()


if __name__ == "__main__":
    unittest.main()
