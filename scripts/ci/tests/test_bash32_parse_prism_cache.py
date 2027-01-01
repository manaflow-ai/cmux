#!/usr/bin/env python3
"""Hermetic + real-prismd tests for scripts/ci/bash32_parse_prism_cache.py and check-bash32-parse.sh."""
from __future__ import annotations

import http.server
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

import bash32_parse_prism_cache as cache  # noqa: E402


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


class Bash32ParsePrismCacheTest(unittest.TestCase):
    def test_rule0_and_kill_switches(self) -> None:
        self.assertEqual(cache.resolve_prismd_socket({"PRISM_DAEMON_SOCKET": ""}), "")
        self.assertTrue(cache.is_cache_disabled({"CMUX_PRISMD_DISABLE": "1"}))
        self.assertTrue(cache.is_cache_disabled({"CMUX_PRISM_DAEMON": "0"}))
        self.assertTrue(cache.is_cache_disabled({"CMUX_BASH32_PARSE_NO_PRISM_CACHE": "1"}))
        self.assertFalse(cache.is_cache_disabled({}))

    def test_end_to_end_o1_hit_exact_stdout_replay_dirty_bypass_and_pass_only(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            p = Path(td)
            repo = p / "repo"
            (repo / "scripts").mkdir(parents=True)
            (repo / "scripts" / "ok.sh").write_text("#!/usr/bin/env bash\necho ok\n", encoding="utf-8")
            (repo / "scripts" / "skip.sh").write_text(
                "#!/usr/bin/env bash\n# bash32-parse: skip (linux only)\ndeclare -A m\n",
                encoding="utf-8",
            )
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
                run_env = {
                    **git_env,
                    "CMUX_PARSE_ROOT": str(repo),
                    "PRISM_DAEMON_SOCKET": sock,
                }
                check_sh = str(CI_DIR / "check-bash32-parse.sh")

                # 1. Cold pass populates L1 AC
                r1 = subprocess.run(["bash", check_sh, "--every"], env=run_env, capture_output=True, text=True, check=False)
                self.assertEqual(r1.returncode, 0, r1.stdout + r1.stderr)
                self.assertIn("Parsed 1 script(s)", r1.stdout)
                self.assertIn("Skipped scripts/skip.sh:", r1.stdout)
                self.assertEqual(len(srv.ac_store), 1)

                # 2. Warm hit replays exact stdout (and does NOT call PUT again)
                puts_before = sum(1 for m, _ in srv.requests if m == "PUT")
                r2 = subprocess.run(["bash", check_sh, "--every"], env=run_env, capture_output=True, text=True, check=False)
                puts_after = sum(1 for m, _ in srv.requests if m == "PUT")
                self.assertEqual(r2.returncode, 0, r2.stdout + r2.stderr)
                self.assertEqual(r2.stdout, r1.stdout)
                self.assertEqual(puts_before, puts_after)

                # 3. Untracked file does NOT bust cache (matches git ls-files semantics)
                (repo / "untracked_noise.tmp").write_text("noise\n", encoding="utf-8")
                r3 = subprocess.run(["bash", check_sh, "--every"], env=run_env, capture_output=True, text=True, check=False)
                self.assertEqual(r3.returncode, 0)
                self.assertEqual(r3.stdout, r1.stdout)
                self.assertEqual(sum(1 for m, _ in srv.requests if m == "PUT"), puts_after)

                # 4. Dirty tracked bash4 violation MUST bypass cache and fail (and never cache fail!)
                (repo / "scripts" / "ok.sh").write_text("#!/usr/bin/env bash\ndeclare -A bad\n", encoding="utf-8")
                subprocess.run(["git", "-C", str(repo), "add", "scripts/ok.sh"], check=True, env=git_env)
                r4 = subprocess.run(["bash", check_sh, "--every"], env=run_env, capture_output=True, text=True, check=False)
                self.assertEqual(r4.returncode, 1)
                self.assertIn("declare -A", r4.stderr)

                # 5. Missing tracked file (sparse checkout simulation) MUST bypass cache and fail!
                (repo / "scripts" / "ok.sh").unlink()
                r5 = subprocess.run(["bash", check_sh, "--every"], env=run_env, capture_output=True, text=True, check=False)
                self.assertEqual(r5.returncode, 1)
                self.assertIn("not on disk", r5.stderr)
            finally:
                srv.shutdown()
                srv.server_close()
                t.join(timeout=2)


if __name__ == "__main__":
    unittest.main()
