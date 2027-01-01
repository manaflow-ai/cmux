#!/usr/bin/env python3
"""Unit + real prismd integration tests for vacuous_tests_prism_cache."""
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

import vacuous_tests as vt  # noqa: E402
import vacuous_tests_prism_cache as cache  # noqa: E402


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


def _init_vt_repo(root: Path) -> None:
    subprocess.run(["git", "init", "-q"], cwd=root, check=True)
    subprocess.run(["git", "config", "user.email", "test@example.com"], cwd=root, check=True)
    subprocess.run(["git", "config", "user.name", "Test"], cwd=root, check=True)
    tests = root / "tests"
    tests.mkdir(parents=True, exist_ok=True)
    (tests / "test_good.py").write_text(
        "import unittest\nclass T(unittest.TestCase):\n    def test_ok(self):\n        self.assertEqual(1 + 1, 2)\n",
        encoding="utf-8",
    )
    subprocess.run(["git", "add", "."], cwd=root, check=True)
    subprocess.run(["git", "commit", "-q", "-m", "init"], cwd=root, check=True)


class VacuousTestsPrismCacheTests(unittest.TestCase):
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
                        {"PRISM_DAEMON_SOCKET": str(sock), "CMUX_VACUOUS_TESTS_NO_PRISM_CACHE": "1"}
                    ),
                    "",
                )
            finally:
                srv.shutdown()
                srv.server_close()

    def test_roundtrip_cross_commit_output_replay_dirty_and_strict_failure(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tdp = Path(td)
            repo = tdp / "repo"
            repo.mkdir()
            _init_vt_repo(repo)
            sock = tdp / "prismd.sock"
            srv = _FakePrismACServer(str(sock))
            t = threading.Thread(target=srv.serve_forever, daemon=True, kwargs={"poll_interval": 0.01})
            t.start()
            try:
                env = {
                    "PRISM_DAEMON_SOCKET": str(sock),
                    "CMUX_PRISMD_DISABLE": "0",
                    "CMUX_VACUOUS_TESTS_NO_PRISM_CACHE": "0",
                }
                with mock.patch.dict(os.environ, env, clear=False):
                    # 1. Cold miss populates AC
                    out1, err1 = io.StringIO(), io.StringIO()
                    with contextlib.redirect_stdout(out1), contextlib.redirect_stderr(err1):
                        rc1 = vt.main(["--repo", str(repo), "--root", "tests", "--strict"])
                    self.assertEqual(rc1, 0)
                    self.assertEqual(srv.puts, 1)

                    # 2. Warm hit skips scan(), replays stdout, stderr, AND --output file!
                    out_file = tdp / "report.json"
                    out2, err2 = io.StringIO(), io.StringIO()
                    with mock.patch.object(vt, "scan", side_effect=AssertionError("should hit AC")):
                        with contextlib.redirect_stdout(out2), contextlib.redirect_stderr(err2):
                            rc2 = vt.main(["--repo", str(repo), "--root", "tests", "--strict", "--output", str(out_file)])
                    self.assertEqual(rc2, 0)
                    self.assertEqual(out2.getvalue(), out1.getvalue())
                    self.assertEqual(err2.getvalue(), err1.getvalue())
                    self.assertEqual(out_file.read_text(encoding="utf-8"), out1.getvalue())

                    # 3. Unrelated commit outside tests/ gets cross-commit hit!
                    (repo / "README.md").write_text("docs\n", encoding="utf-8")
                    subprocess.run(["git", "add", "README.md"], cwd=repo, check=True)
                    subprocess.run(["git", "commit", "-q", "-m", "docs"], cwd=repo, check=True)
                    out3, err3 = io.StringIO(), io.StringIO()
                    with mock.patch.object(vt, "scan", side_effect=AssertionError("cross-commit AC hit")):
                        with contextlib.redirect_stdout(out3), contextlib.redirect_stderr(err3):
                            rc3 = vt.main(["--repo", str(repo), "--root", "tests", "--strict"])
                    self.assertEqual(rc3, 0)
                    self.assertEqual(out3.getvalue(), out1.getvalue())

                    # 4. Dirty untracked test file invalidates cleanly
                    (repo / "tests" / "test_bad.py").write_text(
                        "import unittest\nclass B(unittest.TestCase):\n    def test_empty(self):\n        pass\n",
                        encoding="utf-8",
                    )
                    d_dirty, _ = cache.compute_ac_key(
                        root=repo, roots=["tests"], diff_base=None, diff_head="HEAD",
                        min_confidence="low", strict=True, script_paths=[Path(vt.__file__)],
                    )
                    self.assertIsNone(d_dirty)

                    # 5. Committed vacuous test under --strict fails (rc=1) and is NEVER cached
                    subprocess.run(["git", "add", "."], cwd=repo, check=True)
                    subprocess.run(["git", "commit", "-q", "-m", "vacuous test"], cwd=repo, check=True)
                    with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                        rc_fail = vt.main(["--repo", str(repo), "--root", "tests", "--strict"])
                    self.assertEqual(rc_fail, 1)
                    self.assertEqual(srv.puts, 1)
            finally:
                srv.shutdown()
                srv.server_close()

    def test_large_report_uses_bounded_zlib_compression(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            sock = Path(td) / "prismd.sock"
            srv = _FakePrismACServer(str(sock))
            t = threading.Thread(target=srv.serve_forever, daemon=True, kwargs={"poll_interval": 0.01})
            t.start()
            try:
                digest = "f" * 64
                meta = {
                    "diff": None,
                    "min_confidence": "low",
                    "schema": cache.PRISM_AC_SCHEMA,
                    "scripts": [],
                    "strict": False,
                    "subtrees": [["tests", "a" * 40]],
                }
                big_report = json.dumps({"findings": [{"file": f"tests/test_{i}.py"} for i in range(3000)]}, indent=1)
                self.assertTrue(cache.ac_put_verdict(str(sock), digest, meta, report_text=big_report, summary_line="{}"))
                got = cache.ac_get_verdict(str(sock), digest, meta)
                self.assertIsNotNone(got)
                self.assertEqual(got["report_text"], big_report)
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
            _init_vt_repo(repo)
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
                env.pop("CMUX_VACUOUS_TESTS_NO_PRISM_CACHE", None)
                cmd = [sys.executable, "-B", str(CI_DIR / "vacuous_tests.py"), "--repo", str(repo), "--root", "tests", "--strict"]
                r1 = subprocess.run(cmd, env=env, capture_output=True, text=True, check=True)
                r2 = subprocess.run(cmd, env=env, capture_output=True, text=True, check=True)
                self.assertEqual(r1.stdout, r2.stdout)
                self.assertEqual(r1.stderr, r2.stderr)
            finally:
                proc.terminate()
                try:
                    proc.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    proc.kill()


if __name__ == "__main__":
    unittest.main()
