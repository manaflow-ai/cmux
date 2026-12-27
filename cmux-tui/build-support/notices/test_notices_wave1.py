#!/usr/bin/env python3
"""Parity and mock-safety tests for cmux-tui/build-support/notices Wave 1."""

from __future__ import annotations

import hashlib
import http.server
import importlib.util
import os
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from unittest import mock

import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind, a macOS Local Network ask: tests/test_python_http_server_no_lookup.py

NOTICES = Path(__file__).resolve().parent
if str(NOTICES) not in sys.path:
    sys.path.insert(0, str(NOTICES))


def _load(name: str, rel: str):
    path = NOTICES / rel
    spec = importlib.util.spec_from_file_location(name, path)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


SHELL_INT = _load("_nw1_shell_int", "ghostty/shell_integration_notices.py")
VENDORED = _load("_nw1_vendored", "ghostty/ghostty_vendored.py")
COLLECT = _load("_nw1_collect", "ghostty/collect-ghostty-licenses.py")
VERIFY_B = _load("_nw1_verify_b", "ghostty/verify-ghostty-license-bundle.py")
TOOLCHAIN = _load("_nw1_toolchain", "toolchains/toolchain_notices.py")
CARGO_IN = _load("_nw1_cargo_in", "cargo_inputs.py")
RENDER = _load("_nw1_render", "notice_render.py")
FETCH_C = _load("_nw1_fetch_c", "fetch_crates.py")


def _init_git(repo: Path) -> None:
    env = {
        **os.environ,
        "GIT_AUTHOR_NAME": "Test",
        "GIT_AUTHOR_EMAIL": "test@example.com",
        "GIT_COMMITTER_NAME": "Test",
        "GIT_COMMITTER_EMAIL": "test@example.com",
    }
    subprocess.run(["git", "-C", str(repo), "init", "-q"], check=True, env=env)
    subprocess.run(["git", "-C", str(repo), "add", "-A"], check=True, env=env)
    subprocess.run(["git", "-C", str(repo), "commit", "-q", "-m", "init"], check=True, env=env)


class ShellIntegrationAndVendoredTests(unittest.TestCase):
    def test_shell_integration_read_tree_batch_and_mock_fallback(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            si = repo / "src/shell-integration"
            (si / "zsh").mkdir(parents=True)
            (si / "bash").mkdir(parents=True)
            (si / "zsh/ghostty-integration").write_text("# zsh\n", encoding="utf-8")
            (si / "bash/ghostty.bash").write_text("# bash\n", encoding="utf-8")
            _init_git(repo)
            got = SHELL_INT.read_tree(repo, "HEAD")
            self.assertEqual(got, {"bash/ghostty.bash": "# bash\n", "zsh/ghostty-integration": "# zsh\n"})

            # Mock-safety: patching subprocess.run falls back cleanly
            calls: list[list[str]] = []

            def fake_run(cmd, **kwargs):
                calls.append(list(cmd))
                if "ls-tree" in cmd:
                    return subprocess.CompletedProcess(cmd, 0, "src/shell-integration/a.sh\n", "")
                return subprocess.CompletedProcess(cmd, 0, b"ok", b"")

            with mock.patch.object(SHELL_INT.subprocess, "run", side_effect=fake_run):
                self.assertEqual(SHELL_INT.read_tree(repo, "HEAD"), {"a.sh": "ok"})
            self.assertEqual(len(calls), 2)

    def test_vendored_from_git_batch_check_tree_and_zon_comments(self) -> None:
        sample_zon = '.{ .url = "https://example.com//keep", // drop this\n  .hash = "abc" // and this\n}'
        expected = '.{ .url = "https://example.com//keep", \n  .hash = "abc" \n}'
        self.assertEqual(VENDORED.strip_zon_comments(sample_zon), expected)
        self.assertEqual(COLLECT.strip_zon_comments(sample_zon), expected)

        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            pkg = repo / "pkg/demo"
            pkg.mkdir(parents=True)
            data = b"vendored-source-bytes"
            (pkg / "lib.c").write_bytes(data)
            (pkg / "build.zig.zon").write_text('.{ .dependencies = .{ .foo = .{ .url = "https://x" } } }\n', encoding="utf-8")
            _init_git(repo)
            tree = VENDORED.Tree.from_git(repo, "HEAD")
            self.assertIsNotNone(tree.read_many)
            vendored = {
                "pkg/demo": {
                    "covered_by": "zig-dependency:foo",
                    "files": {"lib.c": hashlib.sha256(data).hexdigest()},
                    "note": "test",
                }
            }
            problems, pinned = VENDORED.check_tree(tree, vendored)
            self.assertEqual(problems, [])
            self.assertEqual(pinned, [])


class NoticesWalkAndDigestTests(unittest.TestCase):
    def test_collect_license_files_and_zon_prune_git(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / ".git").mkdir()
            (root / ".git/LICENSE").write_text("ignore", encoding="utf-8")
            (root / ".git/build.zig.zon").write_text("ignore", encoding="utf-8")
            (root / "sub").mkdir()
            (root / "sub/LICENSE.txt").write_text("MIT", encoding="utf-8")
            (root / "sub/build.zig.zon").write_text(".{}", encoding="utf-8")
            self.assertEqual(COLLECT.license_files(root), [root / "sub/LICENSE.txt"])
            self.assertEqual(list(COLLECT.zon_manifest_files(root)), [root / "sub/build.zig.zon"])
            self.assertEqual(COLLECT.digest(root / "sub/LICENSE.txt"), hashlib.sha256(b"MIT").hexdigest())

    def test_verify_bundle_regular_files_rejects_symlinks(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "a.txt").write_text("ok", encoding="utf-8")
            self.assertEqual(VERIFY_B.regular_files(root), {"a.txt"})
            self.assertEqual(VERIFY_B.sha256(root / "a.txt"), hashlib.sha256(b"ok").hexdigest())
            os.symlink(root / "a.txt", root / "link.txt")
            with self.assertRaises(VERIFY_B.VerificationError):
                VERIFY_B.regular_files(root)

    def test_toolchain_rustc_commits_mmap_and_empty_file(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            empty = Path(tmp) / "empty.bin"
            empty.write_bytes(b"")
            self.assertEqual(TOOLCHAIN.rustc_commits(empty), [])
            c1 = "a" * 40
            c2 = "b" * 40
            blob = Path(tmp) / "app.bin"
            blob.write_bytes(b"\x00" * 1024 + f"/rustc/{c2}/library/std".encode() + b"\x00" + f"/rustc/{c1}/library/core".encode())
            self.assertEqual(TOOLCHAIN.rustc_commits(blob), [c1, c2])

    def test_cargo_inputs_prunes_target_and_caches_git_dir(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "Cargo.toml").write_text('[workspace]\nmembers = ["crates/a"]\n', encoding="utf-8")
            (root / "crates/a").mkdir(parents=True)
            (root / "crates/a/Cargo.toml").write_text('[package]\nname = "a"\nversion = "0.1.0"\n', encoding="utf-8")
            (root / "target/fake").mkdir(parents=True)
            (root / "target/fake/Cargo.toml").write_text('[package]\nname = "should-skip"\nversion = "0.1.0"\n', encoding="utf-8")
            found = CARGO_IN._iter_cargo_tomls(root)
            self.assertEqual(found, [root / "Cargo.toml", root / "crates/a/Cargo.toml"])

    def test_notice_render_tree_digest_and_fetch_crates_keepalive(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "foo-1.0.0").mkdir()
            (root / "foo-1.0.0/LICENSE").write_bytes(b"MIT-TEXT")
            self.assertEqual(
                RENDER.tree_digest(root),
                {"foo-1.0.0/LICENSE": hashlib.sha256(b"MIT-TEXT").hexdigest()},
            )

        payload = b"crate-archive-bytes"
        accepts = [0]

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, fmt: str, *args: object) -> None:
                return

            def do_GET(self) -> None:
                self.send_response(200)
                self.send_header("Content-Length", str(len(payload)))
                self.send_header("Connection", "keep-alive")
                self.end_headers()
                self.wfile.write(payload)

        class Server(http.server.HTTPServer):
            def get_request(self):
                accepts[0] += 1
                return super().get_request()

        srv = Server(("127.0.0.1", 0), Handler)
        base = f"http://127.0.0.1:{srv.server_address[1]}"
        th = threading.Thread(target=srv.serve_forever, daemon=True)
        th.start()
        try:
            for _ in range(5):
                self.assertEqual(FETCH_C.source_cache_get(base, "sha256/abc"), payload)
            self.assertEqual(accepts[0], 1)
        finally:
            conn = getattr(FETCH_C.CONNECTIONS, "connection", None)
            if conn is not None:
                conn.close()
                FETCH_C.CONNECTIONS.connection = None
            srv.shutdown()
            srv.server_close()


if __name__ == "__main__":
    unittest.main()
