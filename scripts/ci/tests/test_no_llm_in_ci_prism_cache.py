#!/usr/bin/env python3
"""Hermetic + real-prismd tests for scripts/ci/no_llm_in_ci_prism_cache.py."""
from __future__ import annotations

import http.server
import os
from pathlib import Path
import socketserver
import subprocess
import sys
import tempfile
import threading
import unittest

CI_DIR = Path(__file__).resolve().parents[1]
if str(CI_DIR) not in sys.path:
    sys.path.insert(0, str(CI_DIR))

import no_llm_in_ci_prism_cache as cache  # noqa: E402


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


class NoLlmInCiPrismCacheTest(unittest.TestCase):
    def test_rule0_and_kill_switches(self) -> None:
        self.assertEqual(cache.resolve_prismd_socket({"PRISM_DAEMON_SOCKET": ""}), "")
        self.assertTrue(cache.is_cache_disabled({"CMUX_PRISMD_DISABLE": "1"}))
        self.assertTrue(cache.is_cache_disabled({"CMUX_PRISM_DAEMON": "no"}))
        self.assertTrue(cache.is_cache_disabled({"CMUX_NO_LLM_IN_CI_NO_PRISM_CACHE": "1"}))
        self.assertFalse(cache.is_cache_disabled({}))

    def test_e2e_cross_commit_hit_dirty_bypass_and_pass_only(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            p = Path(td)
            repo = p / "repo"
            (repo / ".github" / "workflows").mkdir(parents=True)
            (repo / "scripts" / "ci").mkdir(parents=True)
            (repo / "src").mkdir(parents=True)
            (repo / ".github" / "workflows" / "ci.yml").write_text("name: CI\non: push\njobs:\n  t:\n    runs-on: ubuntu-24.04\n    steps:\n      - run: echo ok\n", encoding="utf-8")
            (repo / "scripts" / "ci" / "helper.sh").write_text("#!/bin/sh\necho ok\n", encoding="utf-8")
            (repo / "src" / "app.rs").write_text("fn main() {}\n", encoding="utf-8")

            git_env = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
            subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "init", "-q", str(repo)], check=True, env=git_env)
            subprocess.run(["git", "-C", str(repo), "config", "user.name", "t"], check=True, env=git_env)
            subprocess.run(["git", "-C", str(repo), "config", "user.email", "t@e.invalid"], check=True, env=git_env)
            subprocess.run(["git", "-C", str(repo), "add", "."], check=True, env=git_env)
            subprocess.run(["git", "-C", str(repo), "commit", "-q", "-m", "init"], check=True, env=git_env)

            sock = str(p / "prismd.sock")
            srv = _FakePrismdServer(sock)
            t = threading.Thread(target=srv.serve_forever, daemon=True, kwargs={"poll_interval": 0.01})
            t.start()
            try:
                env = {**git_env, "PRISM_DAEMON_SOCKET": sock}
                script = str(CI_DIR / "check_no_llm_in_ci.py")

                # 1. Cold pass populates L1 AC
                r1 = subprocess.run([sys.executable, "-IB", script, "--root", str(repo)], env=env, capture_output=True, text=True, check=False)
                self.assertEqual(r1.returncode, 0, r1.stdout + r1.stderr)
                self.assertEqual(len(srv.ac_store), 1)

                # 2. Cross-commit hit when product code outside CI subtrees changes!
                (repo / "src" / "app.rs").write_text("fn main() { println!(\"hi\"); }\n", encoding="utf-8")
                subprocess.run(["git", "-C", str(repo), "add", "src/app.rs"], check=True, env=git_env)
                subprocess.run(["git", "-C", str(repo), "commit", "-q", "-m", "touch app"], check=True, env=git_env)
                puts_before = sum(1 for m, _ in srv.requests if m == "PUT")
                r2 = subprocess.run([sys.executable, "-IB", script, "--root", str(repo)], env=env, capture_output=True, text=True, check=False)
                self.assertEqual(r2.returncode, 0)
                self.assertEqual(r2.stdout, r1.stdout)
                self.assertEqual(sum(1 for m, _ in srv.requests if m == "PUT"), puts_before)

                # 3. Untracked offending script inside scripts/ci MUST bypass cache and fail!
                (repo / "scripts" / "ci" / "bad.sh").write_text("#!/bin/sh\ncurl https://api.openai.com/v1/chat\n", encoding="utf-8")
                r3 = subprocess.run([sys.executable, "-IB", script, "--root", str(repo)], env=env, capture_output=True, text=True, check=False)
                self.assertEqual(r3.returncode, 1)
                self.assertIn("api.openai.com", r3.stdout)

                # 4. Committed offending script NEVER writes a pass receipt
                subprocess.run(["git", "-C", str(repo), "add", "."], check=True, env=git_env)
                subprocess.run(["git", "-C", str(repo), "commit", "-q", "-m", "bad"], check=True, env=git_env)
                r4 = subprocess.run([sys.executable, "-IB", script, "--root", str(repo)], env=env, capture_output=True, text=True, check=False)
                self.assertEqual(r4.returncode, 1)
                self.assertEqual(len(srv.ac_store), 1)
            finally:
                srv.shutdown()
                srv.server_close()
                t.join(timeout=2)


if __name__ == "__main__":
    unittest.main()
