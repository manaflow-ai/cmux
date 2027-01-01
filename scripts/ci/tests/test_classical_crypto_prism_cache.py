#!/usr/bin/env python3
"""Hermetic + live prismd tests for scripts/ci/classical_crypto_prism_cache.py."""
from __future__ import annotations

import http.server
import json
import os
from pathlib import Path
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

import check_classical_crypto as ccc  # noqa: E402
import classical_crypto_prism_cache as cache  # noqa: E402


class _FakePrismdServer(socketserver.UnixStreamServer):
    allow_reuse_address = True

    def __init__(self, sock_path: str) -> None:
        self.ac_store: dict[str, bytes] = {}
        self.requests: list[tuple[str, str]] = []
        super().__init__(sock_path, _FakePrismdHandler)


class _FakePrismdHandler(http.server.BaseHTTPRequestHandler):
    def log_message(self, fmt: str, *args: object) -> None:
        pass

    def do_GET(self) -> None:
        self.server.requests.append(("GET", self.path))  # type: ignore[attr-defined]
        body = self.server.ac_store.get(self.path)  # type: ignore[attr-defined]
        if body is None:
            self.send_response(404)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_PUT(self) -> None:
        self.server.requests.append(("PUT", self.path))  # type: ignore[attr-defined]
        length = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(length)
        self.server.ac_store[self.path] = body  # type: ignore[attr-defined]
        self.send_response(200)
        self.send_header("Content-Length", "0")
        self.end_headers()


def _init_clean_repo(repo: Path) -> Path:
    (repo / "src").mkdir(parents=True)
    (repo / "scripts" / "ci").mkdir(parents=True)
    (repo / "src" / "clean.rs").write_text("pub fn pq_sign() -> bool { true }\n", encoding="utf-8")
    allowlist = repo / "scripts" / "ci" / "classical-crypto-allowlist.json"
    allowlist.write_text(json.dumps({"files": {}}, indent=1) + "\n", encoding="utf-8")
    git_env = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
    subprocess.run(["git", "init", "-q"], cwd=str(repo), env=git_env, check=True)
    subprocess.run(["git", "config", "user.email", "test@example.com"], cwd=str(repo), env=git_env, check=True)
    subprocess.run(["git", "config", "user.name", "Test"], cwd=str(repo), env=git_env, check=True)
    subprocess.run(["git", "add", "."], cwd=str(repo), env=git_env, check=True)
    subprocess.run(["git", "commit", "-q", "-m", "init"], cwd=str(repo), env=git_env, check=True)
    return allowlist


class ClassicalCryptoPrismCacheTest(unittest.TestCase):
    def test_rule0_clean_hit_date_and_dirty_invalidation(self) -> None:
        self.assertEqual(cache.resolve_prismd_socket({"PRISM_DAEMON_SOCKET": ""}), "")
        self.assertTrue(cache.is_cache_disabled({"CMUX_PRISMD_DISABLE": "1"}))
        self.assertTrue(cache.is_cache_disabled({"CMUX_PRISM_DAEMON": "off"}))
        self.assertTrue(cache.is_cache_disabled({"CMUX_CLASSICAL_CRYPTO_NO_PRISM_CACHE": "1"}))

        with tempfile.TemporaryDirectory() as td:
            p = Path(td)
            sock_path = str(p / "prismd.sock")
            srv = _FakePrismdServer(sock_path)
            t = threading.Thread(target=srv.serve_forever, daemon=True, kwargs={"poll_interval": 0.01})
            t.start()
            self.addCleanup(srv.shutdown)
            self.addCleanup(srv.server_close)

            repo = p / "repo"
            allowlist = _init_clean_repo(repo)
            env = {"PRISM_DAEMON_SOCKET": sock_path}
            script_path = Path(ccc.__file__).resolve()

            p1 = cache.probe_verdict(
                repo_root=repo,
                script_path=script_path,
                allowlist_path=allowlist,
                deadlines=False,
                today_iso="2026-12-30",
                env=env,
            )
            self.assertFalse(p1["hit"])
            self.assertEqual(len(p1["digest"]), 64)
            self.assertTrue(
                cache.publish_pass(
                    digest=p1["digest"],
                    lines=["classical crypto: 0 files, 0 uses, all on the allowlist"],
                    env=env,
                )
            )

            p2 = cache.probe_verdict(
                repo_root=repo,
                script_path=script_path,
                allowlist_path=allowlist,
                deadlines=False,
                today_iso="2026-12-30",
                env=env,
            )
            self.assertTrue(p2["hit"], p2)
            self.assertEqual(p2["lines"], ["classical crypto: 0 files, 0 uses, all on the allowlist"])

            # Next day changes digest (deadline accuracy).
            p_next = cache.probe_verdict(
                repo_root=repo,
                script_path=script_path,
                allowlist_path=allowlist,
                deadlines=False,
                today_iso="2026-12-31",
                env=env,
            )
            self.assertFalse(p_next["hit"])
            self.assertNotEqual(p_next["digest"], p1["digest"])

            # Untracked files (e.g. __pycache__) do not bust the tracked-file key.
            (repo / "src" / "untracked.tmp").write_text("ignored\n", encoding="utf-8")
            p_untracked = cache.probe_verdict(
                repo_root=repo,
                script_path=script_path,
                allowlist_path=allowlist,
                deadlines=False,
                today_iso="2026-12-30",
                env=env,
            )
            self.assertTrue(p_untracked["hit"], p_untracked)

            # Modifying a tracked file skips AC cleanly.
            (repo / "src" / "clean.rs").write_text("use ed25519_dalek;\n", encoding="utf-8")
            p_dirty = cache.probe_verdict(
                repo_root=repo,
                script_path=script_path,
                allowlist_path=allowlist,
                deadlines=False,
                today_iso="2026-12-30",
                env=env,
            )
            self.assertFalse(p_dirty["hit"])
            self.assertEqual(p_dirty["reason"], "dirty_or_non_git")

    def test_real_prismd_end_to_end_when_available(self) -> None:
        prismd_bin = "/opt/cmux/prism/prismd"
        if not os.access(prismd_bin, os.X_OK):
            self.skipTest("real /opt/cmux/prism/prismd not installed on this host")

        with tempfile.TemporaryDirectory() as td:
            p = Path(td)
            cas_dir = p / "prismd-cas"
            ac_dir = p / "prismd-ac"
            cas_dir.mkdir()
            ac_dir.mkdir()
            sock_path = str(p / "prismd.sock")
            proc = subprocess.Popen(
                [
                    prismd_bin,
                    "serve",
                    str(cas_dir),
                    "--read-only",
                    "--socket",
                    sock_path,
                    "--ac-cache-dir",
                    str(ac_dir),
                    "--ac-cache-mb",
                    "32",
                ],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            self.addCleanup(lambda: (proc.terminate(), proc.wait(timeout=5)))
            deadline = time.monotonic() + 5.0
            while time.monotonic() < deadline:
                if cache.probe_socket(sock_path):
                    break
                time.sleep(0.05)
            self.assertTrue(cache.probe_socket(sock_path), "isolated prismd did not start")

            repo = p / "repo"
            allowlist = _init_clean_repo(repo)
            env = {"PRISM_DAEMON_SOCKET": sock_path}
            script_path = Path(ccc.__file__).resolve()

            p1 = cache.probe_verdict(
                repo_root=repo,
                script_path=script_path,
                allowlist_path=allowlist,
                deadlines=False,
                today_iso="2026-12-30",
                env=env,
            )
            self.assertFalse(p1["hit"])
            self.assertTrue(
                cache.publish_pass(
                    digest=p1["digest"],
                    lines=["classical crypto: 0 files, 0 uses, all on the allowlist"],
                    env=env,
                )
            )
            p2 = cache.probe_verdict(
                repo_root=repo,
                script_path=script_path,
                allowlist_path=allowlist,
                deadlines=False,
                today_iso="2026-12-30",
                env=env,
            )
            self.assertTrue(p2["hit"], p2)
            self.assertEqual(p2["lines"], ["classical crypto: 0 files, 0 uses, all on the allowlist"])


if __name__ == "__main__":
    unittest.main()
