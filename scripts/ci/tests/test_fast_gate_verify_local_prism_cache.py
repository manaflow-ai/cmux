#!/usr/bin/env python3
"""Hermetic tests for fast_gate_verify_local.py per-check cross-commit prismd Action Caching."""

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
import fast_gate_verify_local as mod  # noqa: E402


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


class _FakePrismdVerifyLocalServer:
    """Threaded AF_UNIX HTTP server speaking /v1/ac/has and /v1/ac/ci-verify-local/<digest>."""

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


class VerifyLocalPrismCacheTests(unittest.TestCase):
    def _make_repo(self, root: Path, counter: Path) -> str:
        (root / "scripts").mkdir(parents=True)
        (root / "a").mkdir()
        (root / "b").mkdir()
        (root / ".gitignore").write_text("__pycache__/\n*.pyc\n", encoding="utf-8")
        (root / "scripts" / "check_a.py").write_text(
            "import pathlib, sys\n"
            f"open({str(counter)!r}, 'a').write('a' + chr(10))\n"
            "txt = pathlib.Path('a/data.txt').read_text().strip()\n"
            "print(f'check_a:{txt}')\n"
            "sys.exit(1 if 'FAIL' in txt else 0)\n",
            encoding="utf-8",
        )
        (root / "scripts" / "check_b.py").write_text(
            "import pathlib, sys\n"
            f"open({str(counter)!r}, 'a').write('b' + chr(10))\n"
            "txt = pathlib.Path('b/data.txt').read_text().strip()\n"
            "print(f'check_b:{txt}')\n"
            "sys.exit(1 if 'FAIL' in txt else 0)\n",
            encoding="utf-8",
        )
        (root / "scripts" / "check_diff.py").write_text(
            "# git diff check must fail closed and never cache\n"
            f"open({str(counter)!r}, 'a').write('diff' + chr(10))\n"
            "print('check_diff:ok')\n",
            encoding="utf-8",
        )
        (root / "scripts" / "verify-local.py").write_text(
            "CHECKS = [\n"
            "    ('alpha', 'a', False, ['python3', 'scripts/check_a.py']),\n"
            "    ('beta', 'b', False, ['python3', 'scripts/check_b.py']),\n"
            "    ('diffcheck', 'd', False, ['python3', 'scripts/check_diff.py']),\n"
            "]\n"
            "CHECK_INPUTS = {\n"
            "    'alpha': ('a/*',),\n"
            "    'beta': ('b/*',),\n"
            "    'diffcheck': ('a/*',),\n"
            "}\n",
            encoding="utf-8",
        )
        (root / "a" / "data.txt").write_text("ok-a1\n", encoding="utf-8")
        (root / "b" / "data.txt").write_text("ok-b1\n", encoding="utf-8")
        _git(root, "init", "-q")
        _git(root, "add", "-A")
        _git(root, "commit", "-q", "-m", "base")
        return _git(root, "rev-parse", "HEAD").strip()

    def test_cold_warm_cross_commit_and_diff_fail_closed(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp", prefix="vl-prism-") as td:
            root = Path(td) / "repo"
            counter = Path(td) / "runs.log"
            base_sha = self._make_repo(root, counter)
            # Commit 1 modifies both a/data.txt and b/data.txt so all 3 checks are selected.
            (root / "a" / "data.txt").write_text("ok-a2\n", encoding="utf-8")
            (root / "b" / "data.txt").write_text("ok-b2\n", encoding="utf-8")
            _git(root, "add", "-A")
            _git(root, "commit", "-q", "-m", "pr-v1")

            srv = _FakePrismdVerifyLocalServer(os.path.join(td, "p.sock"))
            self.addCleanup(srv.close)
            env = {
                "PRISM_DAEMON_SOCKET": srv.sock_path,
                "CMUX_PRISMD_DISABLE": "",
                "CMUX_PRISM_DAEMON": "",
                "CMUX_VERIFY_LOCAL_NO_PRISM_CACHE": "",
                "CMUX_NEW_RED_ONLY_RECHECK_PATHS": "",
            }

            # 1. Cold run: all 3 run; only alpha & beta stored (diffcheck fails closed).
            out1 = io.StringIO()
            with mock.patch.dict(os.environ, env, clear=False), contextlib.redirect_stdout(out1):
                rc1 = mod.main(["--base", base_sha, "--merge", "HEAD", "--repo", str(root)])
            self.assertEqual(rc1, 0, out1.getvalue())
            self.assertEqual(sorted(counter.read_text().splitlines()), ["a", "b", "diff"])
            self.assertEqual(len(srv.has_calls), 1)
            self.assertEqual(len(srv.has_calls[0]), 2)
            self.assertTrue(all(k.startswith("ci-verify-local/") for k in srv.has_calls[0]))
            self.assertEqual(len(srv.put_calls), 2)
            self.assertTrue(all(ttl == "604800" for _, ttl in srv.put_calls))
            self.assertNotIn("cached (prismd)", out1.getvalue())

            # 2. Warm run: alpha & beta hit cache (0 re-runs), diffcheck still runs live.
            counter.write_text("")
            out2 = io.StringIO()
            with mock.patch.dict(os.environ, env, clear=False), contextlib.redirect_stdout(out2):
                rc2 = mod.main(["--base", base_sha, "--merge", "HEAD", "--repo", str(root)])
            self.assertEqual(rc2, 0, out2.getvalue())
            self.assertEqual(counter.read_text().splitlines(), ["diff"])
            self.assertIn("static checks: 2/3 check(s) cached (prismd)", out2.getvalue())

            # 3. Cross-commit edit to b/data.txt only: alpha STAYS cached, beta re-runs!
            (root / "b" / "data.txt").write_text("ok-b3\n", encoding="utf-8")
            _git(root, "add", "-A")
            _git(root, "commit", "-q", "-m", "pr-v2-beta")
            counter.write_text("")
            out3 = io.StringIO()
            with mock.patch.dict(os.environ, env, clear=False), contextlib.redirect_stdout(out3):
                rc3 = mod.main(["--base", base_sha, "--merge", "HEAD", "--repo", str(root)])
            self.assertEqual(rc3, 0, out3.getvalue())
            self.assertEqual(sorted(counter.read_text().splitlines()), ["b", "diff"])
            self.assertIn("static checks: 1/3 check(s) cached (prismd)", out3.getvalue())

    def test_base_failure_cached_and_skips_base_worktree(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp", prefix="vl-base-") as td:
            root = Path(td) / "repo"
            counter = Path(td) / "runs.log"
            base_sha = self._make_repo(root, counter)
            # Make base itself fail alpha (base debt), then edit a/data.txt on PR still failing.
            (root / "a" / "data.txt").write_text("FAIL-base\n", encoding="utf-8")
            _git(root, "add", "-A")
            _git(root, "commit", "-q", "-m", "base-red")
            red_base = _git(root, "rev-parse", "HEAD").strip()
            (root / "a" / "data.txt").write_text("FAIL-pr\n", encoding="utf-8")
            _git(root, "add", "-A")
            _git(root, "commit", "-q", "-m", "pr-red")

            srv = _FakePrismdVerifyLocalServer(os.path.join(td, "p.sock"))
            self.addCleanup(srv.close)
            env = {
                "PRISM_DAEMON_SOCKET": srv.sock_path,
                "CMUX_PRISMD_DISABLE": "",
                "CMUX_PRISM_DAEMON": "",
                "CMUX_VERIFY_LOCAL_NO_PRISM_CACHE": "",
                "CMUX_NEW_RED_ONLY_RECHECK_PATHS": "",
            }

            def fake_base_wt(repo_arg, base_arg, pats, into):
                into.mkdir(parents=True, exist_ok=True)
                subprocess.run(["git", "-C", str(repo_arg), "worktree", "add", "--detach", "--quiet", str(into), base_arg], check=True)
                return True

            # Cold run populates both HEAD and BASE fail entries.
            out1 = io.StringIO()
            with mock.patch.object(mod, "base_worktree", side_effect=fake_base_wt), \
                    mock.patch.dict(os.environ, env, clear=False), \
                    contextlib.redirect_stdout(out1):
                rc1 = mod.main(["--base", red_base, "--merge", "HEAD", "--repo", str(root)])
            self.assertEqual(rc1, 0, out1.getvalue())
            self.assertIn("fails on BASE", out1.getvalue())

            # Warm run hits BOTH HEAD and BASE cache -> base_worktree must NOT be called!
            counter.write_text("")
            out2 = io.StringIO()
            with mock.patch.object(mod, "base_worktree", side_effect=AssertionError("must not make base worktree")), \
                    mock.patch.dict(os.environ, env, clear=False), \
                    contextlib.redirect_stdout(out2):
                rc2 = mod.main(["--base", red_base, "--merge", "HEAD", "--repo", str(root)])
            self.assertEqual(rc2, 0, out2.getvalue())
            self.assertEqual(counter.read_text().splitlines(), ["diff"])
            self.assertIn("1/1 base check(s) cached (prismd)", out2.getvalue())
            self.assertIn("fails on BASE", out2.getvalue())

    def test_opt_outs_rule0_and_dirty_tree_fail_closed(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp", prefix="vl-opt-") as td:
            root = Path(td) / "repo"
            counter = Path(td) / "runs.log"
            base_sha = self._make_repo(root, counter)
            (root / "b" / "data.txt").write_text("ok-b2\n", encoding="utf-8")
            _git(root, "add", "-A")
            _git(root, "commit", "-q", "-m", "pr-b")

            srv = _FakePrismdVerifyLocalServer(os.path.join(td, "p.sock"))
            self.addCleanup(srv.close)
            base_env = {
                "PRISM_DAEMON_SOCKET": srv.sock_path,
                "CMUX_PRISMD_DISABLE": "",
                "CMUX_PRISM_DAEMON": "",
                "CMUX_VERIFY_LOCAL_NO_PRISM_CACHE": "",
                "CMUX_NEW_RED_ONLY_RECHECK_PATHS": "",
            }
            with mock.patch.dict(os.environ, base_env, clear=False), contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(mod.main(["--base", base_sha, "--merge", "HEAD", "--repo", str(root)]), 0)
            self.assertEqual(len(srv.store), 1)

            self.assertEqual(mod._prism_resolve_socket({"PRISM_DAEMON_SOCKET": "", "CMUX_PRISMD_SOCKET": srv.sock_path}), "")

            opt_outs = [
                ({}, ["--no-prism-cache"]),
                ({"CMUX_PRISMD_DISABLE": "1"}, []),
                ({"PRISM_DAEMON_SOCKET": ""}, []),
                ({"CMUX_VERIFY_LOCAL_NO_PRISM_CACHE": "1"}, []),
                ({"CMUX_NEW_RED_ONLY_RECHECK_PATHS": "b/data.txt"}, []),
            ]
            for extra_env, extra_args in opt_outs:
                counter.write_text("")
                has_before = len(srv.has_calls)
                out = io.StringIO()
                with mock.patch.dict(os.environ, {**base_env, **extra_env}, clear=False), contextlib.redirect_stdout(out):
                    rc = mod.main(["--base", base_sha, "--merge", "HEAD", "--repo", str(root), *extra_args])
                self.assertEqual(rc, 0, out.getvalue())
                self.assertEqual(counter.read_text().splitlines(), ["b"])
                self.assertEqual(len(srv.has_calls), has_before)
                self.assertNotIn("cached (prismd)", out.getvalue())

            # Dirty working tree fails closed
            (root / "b" / "data.txt").write_text("ok-b2-dirty\n", encoding="utf-8")
            counter.write_text("")
            out_d = io.StringIO()
            with mock.patch.dict(os.environ, base_env, clear=False), contextlib.redirect_stdout(out_d):
                rc_d = mod.main(["--base", base_sha, "--merge", "HEAD", "--repo", str(root)])
            self.assertEqual(rc_d, 0, out_d.getvalue())
            self.assertEqual(counter.read_text().splitlines(), ["b"])
            self.assertNotIn("cached (prismd)", out_d.getvalue())


if __name__ == "__main__":
    unittest.main()
