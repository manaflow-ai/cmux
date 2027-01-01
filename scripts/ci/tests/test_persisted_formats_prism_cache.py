#!/usr/bin/env python3
"""Unit + real prismd integration tests for persisted_formats_prism_cache."""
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

import persisted_formats as pf  # noqa: E402
import persisted_formats_prism_cache as cache  # noqa: E402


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


def _init_pf_repo(root: Path) -> None:
    subprocess.run(["git", "init", "-q"], cwd=root, check=True)
    subprocess.run(["git", "config", "user.email", "test@example.com"], cwd=root, check=True)
    subprocess.run(["git", "config", "user.name", "Test"], cwd=root, check=True)
    (root / "cmux-tui" / "persisted-formats").mkdir(parents=True, exist_ok=True)
    (root / "cmux-tui" / "persisted-formats" / "formats.toml").write_text("unreviewed_max = 0\n", encoding="utf-8")
    (root / "persisted-formats").mkdir(parents=True, exist_ok=True)
    (root / "persisted-formats" / "formats.toml").write_text("unreviewed_max = 0\n", encoding="utf-8")
    subprocess.run(["git", "add", "."], cwd=root, check=True)
    subprocess.run(["git", "commit", "-q", "-m", "init"], cwd=root, check=True)


class PersistedFormatsPrismCacheTests(unittest.TestCase):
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
                        {"PRISM_DAEMON_SOCKET": str(sock), "CMUX_PERSISTED_FORMATS_NO_PRISM_CACHE": "1"}
                    ),
                    "",
                )
                self.assertEqual(
                    cache.resolve_prism_socket({"PRISM_DAEMON_SOCKET": str(sock), "CMUX_PRISM_DAEMON": "off"}),
                    "",
                )
            finally:
                srv.shutdown()
                srv.server_close()

    def test_roundtrip_cross_commit_dirty_invalidation_and_no_failure_caching(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tdp = Path(td)
            repo = tdp / "repo"
            repo.mkdir()
            _init_pf_repo(repo)
            sock = tdp / "prismd.sock"
            srv = _FakePrismACServer(str(sock))
            t = threading.Thread(target=srv.serve_forever, daemon=True, kwargs={"poll_interval": 0.01})
            t.start()
            try:
                env = {
                    "PRISM_DAEMON_SOCKET": str(sock),
                    "CMUX_PRISMD_DISABLE": "0",
                    "CMUX_PERSISTED_FORMATS_NO_PRISM_CACHE": "0",
                }
                with mock.patch.dict(os.environ, env, clear=False):
                    # 1. Cold miss populates AC
                    buf1 = io.StringIO()
                    with contextlib.redirect_stdout(buf1):
                        rc1 = pf.main(["--root", str(repo)])
                    self.assertEqual(rc1, 0, buf1.getvalue())
                    self.assertIn("persisted-formats: ok", buf1.getvalue())
                    self.assertEqual(srv.puts, 1)

                    # 2. Warm hit skips check() completely
                    buf2 = io.StringIO()
                    with mock.patch.object(pf, "check", side_effect=AssertionError("should hit AC")):
                        with contextlib.redirect_stdout(buf2):
                            rc2 = pf.main(["--root", str(repo)])
                    self.assertEqual(rc2, 0)
                    self.assertEqual(buf2.getvalue(), buf1.getvalue())

                    # 3. Commit touching unrelated file gets cross-commit hit (7 subtrees unchanged!)
                    (repo / "README.md").write_text("unrelated\n", encoding="utf-8")
                    subprocess.run(["git", "add", "README.md"], cwd=repo, check=True)
                    subprocess.run(["git", "commit", "-q", "-m", "docs"], cwd=repo, check=True)
                    # Pass --base "" or check with same base_present=False by running without base
                    buf3 = io.StringIO()
                    with mock.patch.dict(os.environ, {"GITHUB_BASE_SHA": ""}, clear=False):
                        with contextlib.redirect_stdout(buf3):
                            rc3 = pf.main(["--root", str(repo)])
                    self.assertEqual(rc3, 0)
                    # Commit 2 now has HEAD^1 as base, so it put a second key (base_present=True)
                    self.assertEqual(srv.puts, 2)
                    # A third unrelated commit has IDENTICAL head_subtrees AND base_subtrees -> cross-commit hit!
                    (repo / "README.md").write_text("unrelated 2\n", encoding="utf-8")
                    subprocess.run(["git", "add", "README.md"], cwd=repo, check=True)
                    subprocess.run(["git", "commit", "-q", "-m", "docs 2"], cwd=repo, check=True)
                    buf4 = io.StringIO()
                    with mock.patch.object(pf, "check", side_effect=AssertionError("should hit cross-commit AC")):
                        with contextlib.redirect_stdout(buf4):
                            rc4 = pf.main(["--root", str(repo)])
                    self.assertEqual(rc4, 0)
                    self.assertIn("persisted-formats: ok (base ", buf4.getvalue())

                    # 4. Dirty untracked file inside one of the 7 subtrees invalidates cleanly
                    (repo / "persisted-formats" / "dirty.txt").write_text("x\n", encoding="utf-8")
                    d_dirty, _ = cache.compute_ac_key(root=repo, base=None, script_paths=[Path(pf.__file__)])
                    self.assertIsNone(d_dirty)
                    (repo / "persisted-formats" / "dirty.txt").unlink()

                    # 5. Failing check (corrupt formats.toml) is NEVER cached
                    (repo / "cmux-tui" / "persisted-formats" / "formats.toml").unlink()
                    subprocess.run(["git", "add", "-A"], cwd=repo, check=True)
                    subprocess.run(["git", "commit", "-q", "-m", "remove registry"], cwd=repo, check=True)
                    with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                        rc_fail = pf.main(["--root", str(repo)])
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
            _init_pf_repo(repo)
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
                env.pop("CMUX_PERSISTED_FORMATS_NO_PRISM_CACHE", None)
                cmd = [sys.executable, "-B", str(CI_DIR / "persisted_formats.py"), "--root", str(repo)]
                r1 = subprocess.run(cmd, env=env, capture_output=True, text=True, check=True)
                r2 = subprocess.run(cmd, env=env, capture_output=True, text=True, check=True)
                self.assertEqual(r1.stdout, r2.stdout)
                self.assertIn("persisted-formats: ok", r2.stdout)
            finally:
                proc.terminate()
                try:
                    proc.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    proc.kill()


if __name__ == "__main__":
    unittest.main()
