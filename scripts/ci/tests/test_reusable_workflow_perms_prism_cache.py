#!/usr/bin/env python3
"""Unit + real prismd integration tests for reusable_workflow_perms_prism_cache."""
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

import check_reusable_workflow_permissions as checker  # noqa: E402
import reusable_workflow_perms_prism_cache as cache  # noqa: E402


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
    (wf / "callee.yml").write_text(
        "name: Callee\non:\n  workflow_call:\npermissions:\n  contents: read\njobs:\n  run:\n    runs-on: self-hosted\n    steps:\n      - run: echo ok\n",
        encoding="utf-8",
    )
    (wf / "caller.yml").write_text(
        "name: Caller\non: push\npermissions:\n  contents: read\njobs:\n  call:\n    uses: ./.github/workflows/callee.yml\n",
        encoding="utf-8",
    )
    subprocess.run(["git", "add", "."], cwd=root, check=True)
    subprocess.run(["git", "commit", "-q", "-m", "init"], cwd=root, check=True)


class ReusableWorkflowPermsPrismCacheTests(unittest.TestCase):
    def test_yield_if_set_and_disable_flags(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            fake_sock = Path(td) / "prismd.sock"
            fake_sock.touch()
            self.assertEqual(cache.resolve_prism_socket({"PRISM_DAEMON_SOCKET": ""}), "")
            self.assertEqual(cache.resolve_prism_socket({"PRISM_DAEMON_SOCKET": str(fake_sock)}), str(fake_sock))
            self.assertEqual(
                cache.resolve_prism_socket({"PRISM_DAEMON_SOCKET": str(fake_sock), "CMUX_PRISMD_DISABLE": "1"}),
                "",
            )
            self.assertEqual(
                cache.resolve_prism_socket({"PRISM_DAEMON_SOCKET": str(fake_sock), "CMUX_PRISM_DAEMON": "off"}),
                "",
            )
            self.assertEqual(
                cache.resolve_prism_socket(
                    {"PRISM_DAEMON_SOCKET": str(fake_sock), "CMUX_REUSABLE_WORKFLOW_PERMS_NO_PRISM_CACHE": "1"}
                ),
                "",
            )

    def test_ac_hit_cross_commit_invalidation_verbose_and_failure_bypass(self) -> None:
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
                    "CMUX_REUSABLE_WORKFLOW_PERMS_NO_PRISM_CACHE": "0",
                }
                with mock.patch.dict(os.environ, env, clear=False):
                    # 1. Cold run populates cache
                    buf1 = io.StringIO()
                    with contextlib.redirect_stdout(buf1):
                        rc1 = checker.main(["--workflows-dir", str(wf)])
                    self.assertEqual(rc1, 0)
                    self.assertIn("1 call site(s) in 1 caller workflow(s)", buf1.getvalue())
                    self.assertEqual(srv.gets, 1)
                    self.assertEqual(srv.puts, 1)

                    # 2. Warm run hits cache and skips check_workflows_dir
                    buf2 = io.StringIO()
                    with (
                        mock.patch.object(checker, "check_workflows_dir", side_effect=AssertionError("should hit AC")),
                        contextlib.redirect_stdout(buf2),
                    ):
                        rc2 = checker.main(["--workflows-dir", str(wf)])
                    self.assertEqual(rc2, 0)
                    self.assertEqual(buf2.getvalue(), buf1.getvalue())
                    self.assertEqual(srv.gets, 2)
                    self.assertEqual(srv.puts, 1)

                    # 3. Cross-commit O(1) reuse when an unrelated file changes
                    (repo / "README.md").write_text("unrelated\n", encoding="utf-8")
                    subprocess.run(["git", "add", "README.md"], cwd=repo, check=True)
                    subprocess.run(["git", "commit", "-q", "-m", "unrelated"], cwd=repo, check=True)
                    buf3 = io.StringIO()
                    with (
                        mock.patch.object(checker, "check_workflows_dir", side_effect=AssertionError("cross-commit hit")),
                        contextlib.redirect_stdout(buf3),
                    ):
                        rc3 = checker.main(["--workflows-dir", str(wf)])
                    self.assertEqual(rc3, 0)
                    self.assertEqual(buf3.getvalue(), buf1.getvalue())

                    # 4. --verbose bypasses cache
                    buf_v = io.StringIO()
                    with contextlib.redirect_stdout(buf_v):
                        rc_v = checker.main(["--workflows-dir", str(wf), "--verbose"])
                    self.assertEqual(rc_v, 0)
                    self.assertIn("job 'call' -> callee.yml", buf_v.getvalue())

                    # 5. Different --default-workflow-permissions misses prior key and stores new key
                    buf_r = io.StringIO()
                    with contextlib.redirect_stdout(buf_r):
                        rc_r = checker.main(["--workflows-dir", str(wf), "--default-workflow-permissions", "read"])
                    self.assertEqual(rc_r, 0)
                    self.assertEqual(srv.puts, 2)

                    # 6. Untracked file in workflows dir invalidates and bypasses cache (no put)
                    (wf / "untracked.yml").write_text(
                        "name: Bad\non: push\npermissions:\n  contents: none\njobs:\n  call:\n    uses: ./.github/workflows/callee.yml\n",
                        encoding="utf-8",
                    )
                    buf_fail = io.StringIO()
                    err_fail = io.StringIO()
                    with contextlib.redirect_stdout(buf_fail), contextlib.redirect_stderr(err_fail):
                        rc_fail = checker.main(["--workflows-dir", str(wf)])
                    self.assertEqual(rc_fail, 1)
                    self.assertEqual(srv.puts, 2)
                    (wf / "untracked.yml").unlink()

                    # 7. Committed failing workflow is never cached
                    (wf / "bad.yml").write_text(
                        "name: Bad\non: push\npermissions:\n  contents: none\njobs:\n  call:\n    uses: ./.github/workflows/callee.yml\n",
                        encoding="utf-8",
                    )
                    subprocess.run(["git", "add", ".github/workflows/bad.yml"], cwd=repo, check=True)
                    subprocess.run(["git", "commit", "-q", "-m", "bad"], cwd=repo, check=True)
                    err_bad = io.StringIO()
                    with contextlib.redirect_stderr(err_bad):
                        rc_bad = checker.main(["--workflows-dir", str(wf)])
                    self.assertEqual(rc_bad, 1)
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
                env.pop("CMUX_REUSABLE_WORKFLOW_PERMS_NO_PRISM_CACHE", None)
                cmd = [sys.executable, "-B", str(CI_DIR / "check_reusable_workflow_permissions.py"), "--workflows-dir", str(wf)]
                r1 = subprocess.run(cmd, env=env, capture_output=True, text=True, check=True)
                r2 = subprocess.run(cmd, env=env, capture_output=True, text=True, check=True)
                self.assertEqual(r1.stdout, r2.stdout)
                self.assertIn("PASS: every local reusable-workflow call stays within its caller's permissions", r2.stdout)
            finally:
                proc.terminate()
                try:
                    proc.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    proc.kill()


if __name__ == "__main__":
    unittest.main()
