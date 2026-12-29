#!/usr/bin/env python3
"""Hermetic tests for fast_gate_cargo_locks.py cross-commit prismd Action Caching."""

from __future__ import annotations

import contextlib
import http.server
import io
import json
import os
import socketserver
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "scripts/ci"))
import fast_gate_cargo_locks as mod  # noqa: E402


def _git(repo: Path, *args: str) -> str:
    return subprocess.run(
        [
            "git",
            "-C",
            str(repo),
            "-c",
            "user.name=t",
            "-c",
            "user.email=t@t",
            "-c",
            "commit.gpgsign=false",
            *args,
        ],
        check=True,
        capture_output=True,
        text=True,
    ).stdout


class _FakePrismdCargoLocksServer:
    """Threaded AF_UNIX HTTP server speaking /v1/ac/has and /v1/ac/ci-cargo-locks/<digest>."""

    def __init__(self, sock_path: str) -> None:
        self.sock_path = sock_path
        self.store: dict[str, bytes] = {}
        self.has_calls: list[list[str]] = []
        self.put_calls: list[tuple[str, str | None]] = []
        parent = self

        class _Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, fmt, *args):  # noqa: ARG002
                return

            def do_POST(self):
                length = int(self.headers.get("Content-Length", "0"))
                body = json.loads(self.rfile.read(length).decode("utf-8"))
                keys = body.get("keys", [])
                parent.has_calls.append(list(keys))
                present = [k for k in keys if k in parent.store]
                out = json.dumps({"present": present}).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(out)))
                self.end_headers()
                self.wfile.write(out)

            def do_GET(self):
                prefix = "/v1/ac/"
                key = self.path[len(prefix):] if self.path.startswith(prefix) else self.path
                val = parent.store.get(key)
                if val is None:
                    self.send_response(404)
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(val)))
                self.end_headers()
                self.wfile.write(val)

            def do_PUT(self):
                prefix = "/v1/ac/"
                key = self.path[len(prefix):] if self.path.startswith(prefix) else self.path
                length = int(self.headers.get("Content-Length", "0"))
                parent.store[key] = self.rfile.read(length)
                parent.put_calls.append((key, self.headers.get("X-Prism-TTL-Seconds")))
                self.send_response(200)
                self.send_header("Content-Length", "0")
                self.end_headers()

        class _UnixHTTPServer(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
            allow_reuse_address = True
            daemon_threads = True

        self._srv = _UnixHTTPServer(sock_path, _Handler)
        self._thread = threading.Thread(target=self._srv.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True)
        self._thread.start()

    def close(self) -> None:
        self._srv.shutdown()
        self._srv.server_close()
        self._thread.join(timeout=2)


class CargoLocksPrismCacheTests(unittest.TestCase):
    def _make_fake_checker(self, script_path: Path, counter_path: Path) -> None:
        script_path.write_text(
            "import pathlib, sys\n"
            f"open({str(counter_path)!r}, 'a').write(str(pathlib.Path.cwd()) + chr(10))\n"
            "cargo_lock = pathlib.Path('crate/Cargo.lock').read_text() if pathlib.Path('crate/Cargo.lock').exists() else ''\n"
            "if 'UNCHECKED' in cargo_lock:\n"
            "    print('unchecked: crate/Cargo.lock: offline registry')\n"
            "    sys.exit(2)\n"
            "stale = []\n"
            "for line in cargo_lock.splitlines():\n"
            "    if line.startswith('STALE:'):\n"
            "        stale.append(line.split(':', 1)[1].strip())\n"
            "for lock in stale:\n"
            "    print(f'stale: {lock}: cannot update the lock file')\n"
            "if not stale:\n"
            "    print('cargo-locks: all 1 workspace(s) ok')\n"
            "sys.exit(1 if stale else 0)\n",
            encoding="utf-8",
        )

    def _make_repo(self, root: Path, lock_content: str = "ok\n") -> str:
        (root / "crate" / "src").mkdir(parents=True)
        (root / ".gitignore").write_text("__pycache__/\n*.pyc\n", encoding="utf-8")
        (root / "crate" / "Cargo.toml").write_text('[package]\nname = "demo"\nversion = "0.1.0"\n', encoding="utf-8")
        (root / "crate" / "Cargo.lock").write_text(lock_content, encoding="utf-8")
        (root / "crate" / "src" / "lib.rs").write_text("pub fn f() -> u32 { 1 }\n", encoding="utf-8")
        _git(root, "init", "-q")
        _git(root, "add", "-A")
        _git(root, "commit", "-q", "-m", "base")
        return _git(root, "rev-parse", "HEAD").strip()

    def test_cold_warm_cross_commit_and_manifest_invalidation(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp", prefix="cl-prism-") as td:
            root = Path(td) / "repo"
            script = Path(td) / "fake-locks.py"
            counter = Path(td) / "runs.log"
            self._make_fake_checker(script, counter)
            base_sha = self._make_repo(root)
            srv = _FakePrismdCargoLocksServer(os.path.join(td, "p.sock"))
            self.addCleanup(srv.close)
            env = {
                "PRISM_DAEMON_SOCKET": srv.sock_path,
                "CMUX_PRISMD_DISABLE": "",
                "CMUX_PRISM_DAEMON": "",
                "CMUX_CARGO_LOCKS_NO_PRISM_CACHE": "",
                "CMUX_NEW_RED_ONLY_RECHECK_PATHS": "",
                "GITHUB_ACTIONS": "",
            }

            # 1. Cold run executes checker and populates prismd with 7-day TTL.
            out1 = io.StringIO()
            with mock.patch.dict(os.environ, env, clear=False), contextlib.redirect_stdout(out1):
                rc1 = mod.main(["--repo", str(root), "--base", base_sha, "--script", str(script)])
            self.assertEqual(rc1, 0, out1.getvalue())
            self.assertEqual(len(counter.read_text().splitlines()), 1)
            self.assertEqual(len(srv.has_calls), 1)
            self.assertTrue(all(k.startswith("ci-cargo-locks/") for k in srv.has_calls[0]))
            self.assertEqual(len(srv.put_calls), 1)
            self.assertEqual(srv.put_calls[0][1], "604800")
            self.assertNotIn("cached (prismd)", out1.getvalue())

            # 2. Cross-commit edit to Rust source ONLY (Cargo.toml / Cargo.lock unchanged) -> HIT, 0 runs!
            (root / "crate" / "src" / "lib.rs").write_text("pub fn f() -> u32 { 2 }\n", encoding="utf-8")
            _git(root, "add", "-A")
            _git(root, "commit", "-q", "-m", "edit rs only")
            counter.write_text("")
            out2 = io.StringIO()
            with mock.patch.dict(os.environ, env, clear=False), contextlib.redirect_stdout(out2):
                rc2 = mod.main(["--repo", str(root), "--base", base_sha, "--script", str(script)])
            self.assertEqual(rc2, 0, out2.getvalue())
            self.assertEqual(counter.read_text().splitlines(), [])
            self.assertIn("fast_gate_cargo_locks: merge check cached (prismd)", out2.getvalue())

            # 3. Edit Cargo.lock to become stale -> invalidates HEAD key, hits BASE key from cache (0 worktree add)!
            (root / "crate" / "Cargo.lock").write_text("STALE: crate/Cargo.lock\n", encoding="utf-8")
            _git(root, "add", "-A")
            _git(root, "commit", "-q", "-m", "break lock")
            counter.write_text("")
            out3 = io.StringIO()
            with mock.patch.object(mod, "base_stale", side_effect=AssertionError("base must hit prismd")), \
                    mock.patch.dict(os.environ, env, clear=False), \
                    contextlib.redirect_stdout(out3):
                rc3 = mod.main(["--repo", str(root), "--base", base_sha, "--script", str(script)])
            self.assertEqual(rc3, 1, out3.getvalue())
            self.assertEqual(len(counter.read_text().splitlines()), 1)
            self.assertIn("fast_gate_cargo_locks: base check cached (prismd)", out3.getvalue())
            self.assertIn("crate/Cargo.lock no longer matches", out3.getvalue())

            # 4. Warm rerun of the stale merge hits BOTH HEAD and BASE cache -> 0 executions, 0 worktree adds!
            counter.write_text("")
            out4 = io.StringIO()
            with mock.patch.object(mod, "base_stale", side_effect=AssertionError("base must hit prismd")), \
                    mock.patch.dict(os.environ, env, clear=False), \
                    contextlib.redirect_stdout(out4):
                rc4 = mod.main(["--repo", str(root), "--base", base_sha, "--script", str(script)])
            self.assertEqual(rc4, 1, out4.getvalue())
            self.assertEqual(counter.read_text().splitlines(), [])
            self.assertIn("fast_gate_cargo_locks: merge check cached (prismd)", out4.getvalue())
            self.assertIn("fast_gate_cargo_locks: base check cached (prismd)", out4.getvalue())

    def test_opt_outs_rule0_dirty_tree_and_exit2_fail_closed(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp", prefix="cl-opt-") as td:
            root = Path(td) / "repo"
            script = Path(td) / "fake-locks.py"
            counter = Path(td) / "runs.log"
            self._make_fake_checker(script, counter)
            base_sha = self._make_repo(root)
            srv = _FakePrismdCargoLocksServer(os.path.join(td, "p.sock"))
            self.addCleanup(srv.close)
            base_env = {
                "PRISM_DAEMON_SOCKET": srv.sock_path,
                "CMUX_PRISMD_DISABLE": "",
                "CMUX_PRISM_DAEMON": "",
                "CMUX_CARGO_LOCKS_NO_PRISM_CACHE": "",
                "CMUX_NEW_RED_ONLY_RECHECK_PATHS": "",
                "GITHUB_ACTIONS": "",
            }
            # Seed cache
            with mock.patch.dict(os.environ, base_env, clear=False), contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(mod.main(["--repo", str(root), "--base", base_sha, "--script", str(script)]), 0)
            self.assertEqual(len(srv.store), 1)

            # Rule #0: explicit PRISM_DAEMON_SOCKET="" must never fall back
            self.assertEqual(mod._prism_resolve_socket({"PRISM_DAEMON_SOCKET": "", "CMUX_PRISMD_SOCKET": srv.sock_path}), "")

            opt_outs = [
                ({}, ["--no-prism-cache"]),
                ({"CMUX_PRISMD_DISABLE": "1"}, []),
                ({"PRISM_DAEMON_SOCKET": ""}, []),
                ({"CMUX_CARGO_LOCKS_NO_PRISM_CACHE": "1"}, []),
                ({"CMUX_NEW_RED_ONLY_RECHECK_PATHS": "crate/Cargo.lock"}, []),
            ]
            for extra_env, extra_args in opt_outs:
                counter.write_text("")
                has_before = len(srv.has_calls)
                out = io.StringIO()
                with mock.patch.dict(os.environ, {**base_env, **extra_env}, clear=False), contextlib.redirect_stdout(out):
                    rc = mod.main(["--repo", str(root), "--base", base_sha, "--script", str(script), *extra_args])
                self.assertEqual(rc, 0, out.getvalue())
                self.assertEqual(len(counter.read_text().splitlines()), 1)
                self.assertEqual(len(srv.has_calls), has_before)
                self.assertNotIn("cached (prismd)", out.getvalue())

            # Dirty working tree fails closed for HEAD
            (root / "crate" / "Cargo.toml").write_text('[package]\nname = "dirty"\nversion = "0.1.0"\n', encoding="utf-8")
            counter.write_text("")
            out_d = io.StringIO()
            with mock.patch.dict(os.environ, base_env, clear=False), contextlib.redirect_stdout(out_d):
                rc_d = mod.main(["--repo", str(root), "--base", base_sha, "--script", str(script)])
            self.assertEqual(rc_d, 0, out_d.getvalue())
            self.assertEqual(len(counter.read_text().splitlines()), 1)
            self.assertNotIn("cached (prismd)", out_d.getvalue())

            # Exit code 2 (unchecked/registry fault) is NEVER cached
            (root / "crate" / "Cargo.lock").write_text("UNCHECKED\n", encoding="utf-8")
            _git(root, "add", "-A")
            _git(root, "commit", "-q", "-m", "unchecked")
            puts_before = len(srv.put_calls)
            out_u = io.StringIO()
            with mock.patch.dict(os.environ, base_env, clear=False), contextlib.redirect_stdout(out_u):
                rc_u = mod.main(["--repo", str(root), "--base", base_sha, "--script", str(script)])
            self.assertEqual(rc_u, 0, out_u.getvalue())
            self.assertEqual(len(srv.put_calls), puts_before)

    def test_repo_without_cargo_manifests_fails_closed(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp", prefix="cl-nomani-") as td:
            root = Path(td) / "repo"
            root.mkdir()
            (root / "README.md").write_text("no cargo here\n", encoding="utf-8")
            _git(root, "init", "-q")
            _git(root, "add", "-A")
            _git(root, "commit", "-q", "-m", "init")
            head = _git(root, "rev-parse", "HEAD").strip()
            script = Path(td) / "s.py"
            script.write_text("print('ok')\n", encoding="utf-8")
            self.assertIsNone(mod._prism_build_lock_key(root, head, script))


if __name__ == "__main__":
    unittest.main()
