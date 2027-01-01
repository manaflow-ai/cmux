#!/usr/bin/env python3
"""Unit + real prismd integration tests for short_timeouts_prism_cache."""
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

import check_short_timeouts as checker  # noqa: E402
import short_timeouts_prism_cache as cache  # noqa: E402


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


def _init_st_repo(root: Path) -> Path:
    subprocess.run(["git", "init", "-q"], cwd=root, check=True)
    subprocess.run(["git", "config", "user.email", "test@example.com"], cwd=root, check=True)
    subprocess.run(["git", "config", "user.name", "Test"], cwd=root, check=True)
    src = root / "cmux-tui" / "crates" / "acpmux" / "src"
    src.mkdir(parents=True, exist_ok=True)
    (src / "lib.rs").write_text("pub fn ok() -> u64 { 60_000 }\n", encoding="utf-8")
    allowlist = root / "tests" / "short-timeout-allowlist.json"
    allowlist.parent.mkdir(parents=True, exist_ok=True)
    allowlist.write_text(json.dumps({"about": "test", "allow": {}}), encoding="utf-8")
    subprocess.run(["git", "add", "."], cwd=root, check=True)
    subprocess.run(["git", "commit", "-q", "-m", "init"], cwd=root, check=True)
    return allowlist


class ShortTimeoutsPrismCacheTests(unittest.TestCase):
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
                        {"PRISM_DAEMON_SOCKET": str(sock), "CMUX_SHORT_TIMEOUTS_NO_PRISM_CACHE": "1"}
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

    def test_roundtrip_cross_commit_dirty_invalidation_and_update_bypass(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tdp = Path(td)
            repo = tdp / "repo"
            repo.mkdir()
            allowlist = _init_st_repo(repo)
            sock = tdp / "prismd.sock"
            srv = _FakePrismACServer(str(sock))
            t = threading.Thread(target=srv.serve_forever, daemon=True, kwargs={"poll_interval": 0.01})
            t.start()
            try:
                env = {
                    "PRISM_DAEMON_SOCKET": str(sock),
                    "CMUX_PRISMD_DISABLE": "0",
                    "CMUX_SHORT_TIMEOUTS_NO_PRISM_CACHE": "0",
                }
                argv = ["check_short_timeouts.py", "--root", str(repo), "--allowlist", str(allowlist)]
                with mock.patch.dict(os.environ, env, clear=False):
                    # 1. Cold miss populates AC
                    buf1 = io.StringIO()
                    with mock.patch.object(sys, "argv", argv):
                        with contextlib.redirect_stdout(buf1):
                            rc1 = checker.main()
                    self.assertEqual(rc1, 0, buf1.getvalue())
                    self.assertIn("short timeout guard passed (0 retained hits in 0 file:pattern entries)", buf1.getvalue())
                    self.assertEqual(srv.puts, 1)

                    # 2. Warm hit skips scan_tree_lines completely
                    buf2 = io.StringIO()
                    with mock.patch.object(sys, "argv", argv):
                        with mock.patch.object(checker, "scan_tree_lines", side_effect=AssertionError("should hit AC")):
                            with contextlib.redirect_stdout(buf2):
                                rc2 = checker.main()
                    self.assertEqual(rc2, 0)
                    self.assertEqual(buf2.getvalue(), buf1.getvalue())

                    # 3. Unrelated commit outside the 6 PATH_PREFIXES gets cross-commit hit!
                    (repo / "README.md").write_text("docs\n", encoding="utf-8")
                    subprocess.run(["git", "add", "README.md"], cwd=repo, check=True)
                    subprocess.run(["git", "commit", "-q", "-m", "docs"], cwd=repo, check=True)
                    buf3 = io.StringIO()
                    with mock.patch.object(sys, "argv", argv):
                        with mock.patch.object(checker, "scan_tree_lines", side_effect=AssertionError("cross-commit AC hit")):
                            with contextlib.redirect_stdout(buf3):
                                rc3 = checker.main()
                    self.assertEqual(rc3, 0)
                    self.assertEqual(buf3.getvalue(), buf1.getvalue())

                    # 4. --update bypasses cache
                    buf_u = io.StringIO()
                    with mock.patch.object(sys, "argv", [*argv, "--update"]):
                        with contextlib.redirect_stdout(buf_u):
                            self.assertEqual(checker.main(), 0)
                    self.assertEqual(srv.puts, 1)

                    # 5. Dirty untracked file inside PATH_PREFIXES invalidates cleanly
                    bad_rs = repo / "cmux-tui" / "crates" / "acpmux" / "src" / "bad.rs"
                    bad_rs.write_text("const T: u64 = 1;\nfn f() { tokio::time::timeout(Duration::from_secs(5), g()); }\n", encoding="utf-8")
                    d_dirty, _ = cache.compute_ac_key(
                        root=repo, prefixes=checker.PATH_PREFIXES, allowlist_path=allowlist, script_paths=[Path(checker.__file__)]
                    )
                    self.assertIsNone(d_dirty)

                    # 6. Committed short-timeout violation fails and is NEVER cached
                    subprocess.run(["git", "add", "."], cwd=repo, check=True)
                    subprocess.run(["git", "commit", "-q", "-m", "bad timeout"], cwd=repo, check=True)
                    buf_f = io.StringIO()
                    with mock.patch.object(sys, "argv", argv):
                        with contextlib.redirect_stdout(buf_f):
                            rc_fail = checker.main()
                    self.assertEqual(rc_fail, 1)
                    self.assertEqual(srv.puts, 1)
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
            allowlist = _init_st_repo(repo)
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
                env.pop("CMUX_SHORT_TIMEOUTS_NO_PRISM_CACHE", None)
                cmd = [
                    sys.executable,
                    "-B",
                    str(CI_DIR / "check_short_timeouts.py"),
                    "--root",
                    str(repo),
                    "--allowlist",
                    str(allowlist),
                ]
                r1 = subprocess.run(cmd, env=env, capture_output=True, text=True, check=True)
                r2 = subprocess.run(cmd, env=env, capture_output=True, text=True, check=True)
                self.assertEqual(r1.stdout, r2.stdout)
                self.assertIn("short timeout guard passed", r2.stdout)
            finally:
                proc.terminate()
                try:
                    proc.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    proc.kill()


if __name__ == "__main__":
    unittest.main()
