#!/usr/bin/env python3
"""Hermetic + real-prismd tests for swift_acpmux_protocol_prism_cache.py + check-swift-acpmux-protocol.py."""
from __future__ import annotations

import http.server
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

CI_DIR = Path(__file__).resolve().parents[1]
if str(CI_DIR) not in sys.path:
    sys.path.insert(0, str(CI_DIR))

import swift_acpmux_protocol_prism_cache as sppc  # noqa: E402


class _ThreadingUnixHTTPServer(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
    daemon_threads = True
    allow_reuse_address = True


class _FakePrismd:
    def __init__(self, sock_path: Path, *, fail_status: int | None = None) -> None:
        self.sock_path = sock_path
        self.fail_status = fail_status
        self.store: dict[str, bytes] = {}
        self.put_calls: list[str] = []
        self._lock = threading.Lock()
        parent = self

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, fmt: str, *args) -> None:
                return

            def _send(self, code: int, body: bytes) -> None:
                self.send_response(code)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.send_header("Connection", "close")
                self.end_headers()
                self.wfile.write(body)

            def do_GET(self) -> None:
                if parent.fail_status is not None:
                    self._send(parent.fail_status, b'{"error":"injected"}')
                    return
                if not self.path.startswith("/v1/ac/"):
                    self._send(404, b'{"error":"not found"}')
                    return
                key = self.path[len("/v1/ac/") :]
                with parent._lock:
                    val = parent.store.get(key)
                if val is None:
                    self._send(404, b'{"error":"miss"}')
                    return
                self._send(200, val)

            def do_PUT(self) -> None:
                length = int(self.headers.get("Content-Length") or 0)
                raw = self.rfile.read(length) if length > 0 else b""
                if parent.fail_status is not None:
                    self._send(parent.fail_status, b'{"error":"injected"}')
                    return
                if not self.path.startswith("/v1/ac/"):
                    self._send(404, b'{"error":"not found"}')
                    return
                key = self.path[len("/v1/ac/") :]
                with parent._lock:
                    parent.put_calls.append(key)
                    parent.store[key] = raw
                self._send(200, b'{"ok":true}')

        self._server = _ThreadingUnixHTTPServer(str(sock_path), Handler)
        self._thread = threading.Thread(target=self._server.serve_forever, daemon=True, kwargs={"poll_interval": 0.01})
        self._thread.start()

    def close(self) -> None:
        self._server.shutdown()
        self._server.server_close()
        try:
            self.sock_path.unlink(missing_ok=True)
        except OSError:
            pass


def _git(repo: Path, *args: str) -> None:
    subprocess.run(
        ["git", "-C", str(repo), *args],
        env={**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"},
        capture_output=True,
        check=True,
    )


def _make_fake_repo(base: Path) -> Path:
    repo = base / "repo"
    for rel in (
        "scripts/ci",
        "cmux-tui/crates/acpmux/spec",
        "Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane",
        "docs",
    ):
        (repo / rel).mkdir(parents=True)

    shutil.copy2(CI_DIR / "check-swift-acpmux-protocol.py", repo / "scripts/ci/check-swift-acpmux-protocol.py")
    shutil.copy2(CI_DIR / "swift_acpmux_protocol_prism_cache.py", repo / "scripts/ci/swift_acpmux_protocol_prism_cache.py")
    (repo / "scripts/ci/swift-acpmux-protocol-allowlist.txt").write_text("# empty\n", encoding="utf-8")
    (repo / "cmux-tui/crates/acpmux/spec/acpmux-protocol.json").write_text(
        json.dumps(
            {
                "version": 1,
                "methods": [{"kind": "request", "name": "session/prompt", "params": True, "result": True}],
                "types": {"AcpmuxRequestMeta": {"type": "object", "additionalProperties": False, "properties": {"promptId": {}}}},
            }
        )
        + "\n",
        encoding="utf-8",
    )
    (repo / "Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/AcpmuxPaneMethods.swift").write_text(
        'enum AcpmuxPaneMethods { static let requests: Set<String> = ["session/prompt"] }\n',
        encoding="utf-8",
    )
    (repo / "docs/note.md").write_text("v1\n", encoding="utf-8")

    _git(repo, "init", "-q")
    _git(repo, "add", "-A")
    _git(repo, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "init")
    return repo


class SwiftAcpmuxProtocolPrismCacheTests(unittest.TestCase):
    def test_cross_commit_hit_invalidation_no_cache_on_fail_and_opt_outs(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp", prefix="sap-prism-") as td:
            base = Path(td)
            repo = _make_fake_repo(base)
            srv = _FakePrismd(base / "prismd.sock")
            self.addCleanup(srv.close)

            def run_cli(**extra: str) -> subprocess.CompletedProcess[str]:
                env = {
                    **os.environ,
                    "PRISM_DAEMON_SOCKET": str(srv.sock_path),
                    "GIT_CONFIG_GLOBAL": os.devnull,
                    "GIT_CONFIG_NOSYSTEM": "1",
                    **extra,
                }
                return subprocess.run(
                    [sys.executable, "-I", str(repo / "scripts/ci/check-swift-acpmux-protocol.py"), "--root", str(repo)],
                    env=env,
                    capture_output=True,
                    text=True,
                    check=False,
                )

            # 1. Cold run passes and records in prismd L1 AC.
            r1 = run_cli()
            self.assertEqual(r1.returncode, 0, r1.stdout + r1.stderr)
            self.assertEqual(len(srv.put_calls), 1)
            self.assertNotIn("prismd L1 AC", r1.stdout)

            # 2. Unrelated commit in docs/ hits cross-commit via HEAD:Packages/macOS/CmuxNext/Sources tree OID!
            (repo / "docs/note.md").write_text("v2\n", encoding="utf-8")
            _git(repo, "add", "docs/note.md")
            _git(repo, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "docs edit")
            r2 = run_cli()
            self.assertEqual(r2.returncode, 0, r2.stdout + r2.stderr)
            self.assertIn("prismd L1 AC", r2.stdout)

            # 3. Rule #0 / opt-outs / HTTP 500 bypass prismd cleanly and still pass.
            bad_srv = _FakePrismd(base / "bad.sock", fail_status=500)
            self.addCleanup(bad_srv.close)
            for opt in (
                {"PRISM_DAEMON_SOCKET": ""},
                {"CMUX_SWIFT_ACPMUX_NO_PRISM_CACHE": "1"},
                {"CMUX_PRISMD_DISABLE": "1"},
                {"PRISM_DAEMON_SOCKET": str(bad_srv.sock_path)},
            ):
                ro = run_cli(**opt)
                self.assertEqual(ro.returncode, 0, opt)
                self.assertNotIn("prismd L1 AC", ro.stdout)

            # 4. Introducing an unknown Swift method invalidates the key, fails exit 1, and NEVER caches!
            (repo / "Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/Bad.swift").write_text(
                'let bad = "_acpmux/nonexistent_method"\n',
                encoding="utf-8",
            )
            before_puts = len(srv.put_calls)
            rf = run_cli()
            self.assertEqual(rf.returncode, 1)
            self.assertEqual(len(srv.put_calls), before_puts)

    def test_real_prismd_end_to_end_when_installed(self) -> None:
        real_prismd = Path("/opt/cmux/prism/prismd")
        if not (real_prismd.is_file() and os.access(real_prismd, os.X_OK)):
            self.skipTest("real /opt/cmux/prism/prismd not installed on this host")

        with tempfile.TemporaryDirectory(dir="/tmp", prefix="sap-real-") as td:
            base = Path(td)
            repo = _make_fake_repo(base)
            cas, ac = base / "cas", base / "ac"
            cas.mkdir(); ac.mkdir()
            sock = base / "prismd.sock"
            proc = subprocess.Popen(
                [str(real_prismd), "serve", str(cas), "--read-only", "--socket", str(sock), "--ac-cache-dir", str(ac), "--ac-cache-mb", "16"],
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            )
            self.addCleanup(lambda: (proc.terminate(), proc.wait(timeout=5)))
            for _ in range(50):
                if sock.exists() and sppc.probe_socket(str(sock)):
                    break
                time.sleep(0.05)

            env = {**os.environ, "PRISM_DAEMON_SOCKET": str(sock)}
            p1 = sppc.check_cached_pass(repo, env=env)
            self.assertFalse(p1["hit"])
            ok = sppc.record_pass(
                repo,
                expected_input_key=p1["input_key"],
                expected_protocol_sha=p1["protocol_sha256"],
                sock_path=str(sock),
                env=env,
            )
            self.assertTrue(ok)
            p2 = sppc.check_cached_pass(repo, env=env)
            self.assertTrue(p2["hit"], p2)


if __name__ == "__main__":
    unittest.main()
