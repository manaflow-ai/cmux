#!/usr/bin/env python3
"""Hermetic tests for prismd L1 and shared-disk caching of ci_steps.built_inputs()."""
from __future__ import annotations

import os
import socket
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from unittest import mock

CI = Path(__file__).resolve().parents[1] / "scripts" / "ci"
sys.path.insert(0, str(CI))
import ci_steps  # noqa: E402


class _FakePrismdServer:
    def __init__(self, sock_path: Path) -> None:
        self.sock_path = sock_path
        self.store: dict[str, bytes] = {}
        self.requests: list[tuple[str, str]] = []
        self._stop = threading.Event()
        self._sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self._sock.bind(str(sock_path))
        self._sock.listen(16)
        self._sock.settimeout(0.1)
        self._thread = threading.Thread(target=self._serve, daemon=True)
        self._thread.start()

    def _serve(self) -> None:
        while not self._stop.is_set():
            try:
                conn, _ = self._sock.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            with conn:
                conn.settimeout(1.0)
                buf = b""
                while b"\r\n\r\n" not in buf:
                    chunk = conn.recv(4096)
                    if not chunk:
                        break
                    buf += chunk
                if b"\r\n\r\n" not in buf:
                    continue
                head, body = buf.split(b"\r\n\r\n", 1)
                lines = head.decode("ascii", "replace").split("\r\n")
                parts = lines[0].split()
                method, path = parts[0], parts[1]
                clen = 0
                for h in lines[1:]:
                    if h.lower().startswith("content-length:"):
                        clen = int(h.split(":", 1)[1].strip())
                while len(body) < clen:
                    chunk = conn.recv(4096)
                    if not chunk:
                        break
                    body += chunk
                self.requests.append((method, path))
                if method == "PUT":
                    self.store[path] = body[:clen]
                    conn.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok")
                elif method == "GET":
                    val = self.store.get(path)
                    if val is None:
                        conn.sendall(b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                    else:
                        conn.sendall(
                            f"HTTP/1.1 200 OK\r\nContent-Length: {len(val)}\r\nConnection: close\r\n\r\n".encode("ascii")
                            + val
                        )

    def close(self) -> None:
        self._stop.set()
        try:
            self._sock.close()
        except OSError:
            pass
        self._thread.join(timeout=2.0)


class BuiltInputsPrismdCacheTest(unittest.TestCase):
    def setUp(self) -> None:
        env_p = mock.patch.dict(os.environ, {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"})
        env_p.start()
        self.addCleanup(env_p.stop)

    def _make_repo(self, base: Path) -> Path:
        repo = base / "repo"
        (repo / "scripts" / "ci").mkdir(parents=True)
        (repo / "tests").mkdir(parents=True)
        (repo / "tests" / "test_demo.py").write_text("# v1\n", encoding="utf-8")
        (repo / "scripts" / "ci" / "python_tests_reading_changes.py").write_text(
            "from pathlib import Path\n"
            "def derived_inputs(root):\n"
            "    marker = Path(root) / 'builder-calls.log'\n"
            "    with marker.open('a', encoding='utf-8') as fh:\n"
            "        fh.write('call\\n')\n"
            "    ver = (Path(root) / 'tests/test_demo.py').read_text(encoding='utf-8').strip()\n"
            "    return ['tests/test_demo.py', f'derived/{ver}']\n",
            encoding="utf-8",
        )
        subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "-C", str(repo), "init", "-q"], check=True)
        subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "-C", str(repo), "add", "-A"], check=True)
        subprocess.run(
            ["git", "-c", "core.hooksPath=/dev/null", "-C", str(repo), "-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-qm", "init"],
            check=True,
        )
        return repo

    def test_prismd_l1_hit_skips_builder_and_invalidates_on_test_edit(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            repo = self._make_repo(base)
            sock_path = base / "prismd.sock"
            server = _FakePrismdServer(sock_path)
            self.addCleanup(server.close)

            cache1 = base / "local-cache-1"
            cache2 = base / "local-cache-2"
            with mock.patch.dict(os.environ, {"PRISM_DAEMON_SOCKET": str(sock_path), "CMUX_CI_SHARED_CACHE_DIR": ""}):
                # Cold worker 1 computes derived_inputs once and populates prismd L1.
                ci_steps._built_inputs.clear()
                with mock.patch.object(ci_steps, "BUILT_INPUTS_CACHE", cache1):
                    first = ci_steps.built_inputs("ci/test-reads.txt", repo)
                self.assertEqual(first, ("tests/test_demo.py", "derived/# v1"))
                self.assertEqual(len((repo / "builder-calls.log").read_text().splitlines()), 1)
                self.assertTrue(any(m == "PUT" and p.startswith("/v1/ac/built-inputs/") for m, p in server.requests))

                # Cold worker 2 (empty local cache!) hits prismd L1 with ZERO builder calls and backfills cache2.
                ci_steps._built_inputs.clear()
                with mock.patch.object(ci_steps, "BUILT_INPUTS_CACHE", cache2):
                    second = ci_steps.built_inputs("ci/test-reads.txt", repo)
                self.assertEqual(second, first)
                self.assertEqual(len((repo / "builder-calls.log").read_text().splitlines()), 1)
                self.assertTrue(any(cache2.glob("*.txt")))

                # Editing a test file changes the tree key -> misses prismd L1 cleanly (zero false hits).
                (repo / "tests" / "test_demo.py").write_text("# v2\n", encoding="utf-8")
                ci_steps._built_inputs.clear()
                with mock.patch.object(ci_steps, "BUILT_INPUTS_CACHE", cache2):
                    third = ci_steps.built_inputs("ci/test-reads.txt", repo)
                self.assertEqual(third, ("tests/test_demo.py", "derived/# v2"))
                self.assertEqual(len((repo / "builder-calls.log").read_text().splitlines()), 2)

    def test_shared_disk_cache_and_broken_prismd_socket_fail_open(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            repo = self._make_repo(base)
            shared = base / "shared"
            dead_sock = base / "dead.sock"
            dead_sock.write_text("", encoding="utf-8")  # exists but not a listening unix socket

            with mock.patch.dict(os.environ, {"PRISM_DAEMON_SOCKET": str(dead_sock), "CMUX_CI_SHARED_CACHE_DIR": str(shared)}):
                ci_steps._built_inputs.clear()
                with mock.patch.object(ci_steps, "BUILT_INPUTS_CACHE", base / "c1"):
                    first = ci_steps.built_inputs("ci/test-reads.txt", repo)
                self.assertEqual(first, ("tests/test_demo.py", "derived/# v1"))
                self.assertEqual(len((repo / "builder-calls.log").read_text().splitlines()), 1)

                # Worker 2 with empty local cache hits CMUX_CI_SHARED_CACHE_DIR with 0 builder calls.
                ci_steps._built_inputs.clear()
                with mock.patch.object(ci_steps, "BUILT_INPUTS_CACHE", base / "c2"):
                    second = ci_steps.built_inputs("ci/test-reads.txt", repo)
                self.assertEqual(second, first)
                self.assertEqual(len((repo / "builder-calls.log").read_text().splitlines()), 1)

    def test_shared_disk_cache_falls_back_to_ci_shared_cache_dir_respecting_yield_if_set(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            shared = Path(td) / "shared"
            env = {k: v for k, v in os.environ.items() if k not in ("CMUX_CI_SHARED_CACHE_DIR", "CI_SHARED_CACHE_DIR")}
            with mock.patch.dict(os.environ, {**env, "CI_SHARED_CACHE_DIR": str(shared)}, clear=True):
                self.assertEqual(ci_steps._built_inputs_shared_file("deadbeef"), shared / "built-inputs" / "deadbeef.txt")
            with mock.patch.dict(os.environ, {**env, "CMUX_CI_SHARED_CACHE_DIR": "", "CI_SHARED_CACHE_DIR": str(shared)}, clear=True):
                self.assertIsNone(ci_steps._built_inputs_shared_file("deadbeef"))


    def test_step_env_persists_runner_tool_cache_under_cmux_ci_cache_dir(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            cache = Path(td) / "cmux-cache"
            tools = str(Path(td) / "ephemeral-tools")
            base = {"PATH": "/usr/bin:/bin", "CMUX_CI_CACHE_DIR": str(cache)}
            env = ci_steps.step_env(base, tools)
            self.assertEqual(env.get("RUNNER_TOOL_CACHE"), str(cache / "tool-cache"))
            self.assertTrue((cache / "tool-cache").is_dir())

            existing = str(Path(td) / "existing-tool-cache")
            env2 = ci_steps.step_env({**base, "RUNNER_TOOL_CACHE": existing}, tools)
            self.assertEqual(env2.get("RUNNER_TOOL_CACHE"), existing)

            env3 = ci_steps.step_env({"PATH": "/usr/bin:/bin"}, tools)
            self.assertNotIn("RUNNER_TOOL_CACHE", env3)

    def test_built_inputs_prismd_socket_rule0_and_opt_outs(self) -> None:
        with tempfile.TemporaryDirectory(prefix="bi-r0-") as td:
            sock_path = Path(td) / "prismd.sock"
            server = _FakePrismdServer(sock_path)
            self.addCleanup(server.close)

            # Explicit PRISM_DAEMON_SOCKET="" yields (Rule #0) and never falls through to CMUX_PRISMD_SOCKET.
            self.assertIsNone(
                ci_steps._built_inputs_prismd_socket({
                    "PRISM_DAEMON_SOCKET": "",
                    "CMUX_PRISMD_SOCKET": str(sock_path),
                })
            )
            # CMUX_PRISMD_SOCKET resolves when PRISM_DAEMON_SOCKET is unset.
            self.assertEqual(
                ci_steps._built_inputs_prismd_socket({"CMUX_PRISMD_SOCKET": str(sock_path)}),
                str(sock_path),
            )
            # Opt-outs disable prismd even when socket is explicitly set.
            self.assertIsNone(
                ci_steps._built_inputs_prismd_socket({
                    "PRISM_DAEMON_SOCKET": str(sock_path),
                    "CMUX_PRISMD_DISABLE": "1",
                })
            )
            self.assertIsNone(
                ci_steps._built_inputs_prismd_socket({
                    "PRISM_DAEMON_SOCKET": str(sock_path),
                    "CMUX_PRISM_DAEMON": "off",
                })
            )


if __name__ == "__main__":
    unittest.main()

