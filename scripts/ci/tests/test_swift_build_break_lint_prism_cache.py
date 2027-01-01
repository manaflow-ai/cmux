#!/usr/bin/env python3
"""Hermetic + live prismd tests for scripts/ci/swift_build_break_lint_prism_cache.py."""
from __future__ import annotations

import http.server
import os
from pathlib import Path
import socketserver
import subprocess
import sys
import tempfile
import textwrap
import threading
import time
import unittest

CI_DIR = Path(__file__).resolve().parents[1]
if str(CI_DIR) not in sys.path:
    sys.path.insert(0, str(CI_DIR))

import swift_build_break_lint as lint  # noqa: E402
import swift_build_break_lint_prism_cache as cache  # noqa: E402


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


def _init_clean_swift_repo(repo: Path) -> Path:
    pkg = repo / "Packages" / "Pkg"
    (pkg / "Sources" / "Actions").mkdir(parents=True)
    (pkg / "Package.swift").write_text(
        '// swift-tools-version: 6.0\nimport PackageDescription\n'
        'let settings: [SwiftSetting] = [.enableUpcomingFeature("InternalImportsByDefault")]\n'
        'let package = Package(name: "Fixture", targets: [])\n',
        encoding="utf-8",
    )
    (pkg / "Sources" / "Actions" / "ActionWork.swift").write_text(
        "public struct ActionWork: Sendable {}\n", encoding="utf-8"
    )
    subprocess.run(["git", "init", "-q"], cwd=str(repo), check=True)
    subprocess.run(["git", "config", "user.email", "test@example.com"], cwd=str(repo), check=True)
    subprocess.run(["git", "config", "user.name", "Test"], cwd=str(repo), check=True)
    subprocess.run(["git", "add", "."], cwd=str(repo), check=True)
    subprocess.run(["git", "commit", "-q", "-m", "init"], cwd=str(repo), check=True)
    return repo / "Packages"


class SwiftBuildBreakLintPrismCacheTest(unittest.TestCase):
    def test_rule0_and_git_oid_hit_and_dirty_invalidation(self) -> None:
        self.assertEqual(cache.resolve_prismd_socket({"PRISM_DAEMON_SOCKET": ""}), "")
        self.assertTrue(cache.is_cache_disabled({"CMUX_PRISMD_DISABLE": "1"}))
        self.assertTrue(cache.is_cache_disabled({"CMUX_PRISM_DAEMON": "0"}))
        self.assertTrue(cache.is_cache_disabled({"CMUX_SWIFT_BUILD_BREAK_LINT_NO_PRISM_CACHE": "1"}))

        with tempfile.TemporaryDirectory() as td:
            p = Path(td)
            sock_path = str(p / "prismd.sock")
            srv = _FakePrismdServer(sock_path)
            t = threading.Thread(target=srv.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True)
            t.start()
            self.addCleanup(srv.shutdown)
            self.addCleanup(srv.server_close)

            repo = p / "repo"
            packages = _init_clean_swift_repo(repo)
            env = {"PRISM_DAEMON_SOCKET": sock_path}
            script_path = Path(lint.__file__).resolve()

            # Clean git repo uses O(1) git_tree_oid mode.
            p1 = cache.probe_verdict(
                script_path=script_path,
                root=str(packages),
                index_root=str(packages),
                changed=None,
                env=env,
            )
            self.assertFalse(p1["hit"])
            self.assertEqual(p1["mode"], "git_tree_oid")
            self.assertTrue(cache.publish_pass(digest=p1["digest"], mode=p1["mode"], env=env))

            p2 = cache.probe_verdict(
                script_path=script_path,
                root=str(packages),
                index_root=str(packages),
                changed=None,
                env=env,
            )
            self.assertTrue(p2["hit"], p2)
            self.assertEqual(p2["mode"], "git_tree_oid")

            # Dirtying the tree switches to fs_hash and invalidates the cache key.
            bad_file = packages / "Pkg" / "Sources" / "Actions" / "Bad.swift"
            bad_file.write_text(
                textwrap.dedent(
                    """\
                    import Actions
                    public struct Bad { public var work: ActionWork }
                    """
                ),
                encoding="utf-8",
            )
            p3 = cache.probe_verdict(
                script_path=script_path,
                root=str(packages),
                index_root=str(packages),
                changed=None,
                env=env,
            )
            self.assertFalse(p3["hit"])
            self.assertEqual(p3["mode"], "fs_hash")
            self.assertNotEqual(p3["digest"], p1["digest"])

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
            packages = _init_clean_swift_repo(repo)
            env = {**os.environ, "PRISM_DAEMON_SOCKET": sock_path}
            script_path = Path(lint.__file__).resolve()

            # Cold CLI invocation populates prismd L1 AC.
            r1 = subprocess.run(
                [sys.executable, str(script_path), "--root", str(packages), "--index-root", str(packages), "--json"],
                env=env,
                capture_output=True,
                text=True,
                check=True,
            )
            self.assertEqual(r1.stdout.strip(), "[]")

            # Warm probe hits real prismd L1 AC in git_tree_oid mode.
            hit = cache.probe_verdict(
                script_path=script_path,
                root=str(packages),
                index_root=str(packages),
                changed=None,
                env={"PRISM_DAEMON_SOCKET": sock_path},
            )
            self.assertTrue(hit["hit"], hit)
            self.assertEqual(hit["mode"], "git_tree_oid")

            # Warm CLI invocation still emits exact JSON output and exits 0.
            r2 = subprocess.run(
                [sys.executable, str(script_path), "--root", str(packages), "--index-root", str(packages), "--json"],
                env=env,
                capture_output=True,
                text=True,
                check=True,
            )
            self.assertEqual(r2.stdout.strip(), "[]")


if __name__ == "__main__":
    unittest.main()
