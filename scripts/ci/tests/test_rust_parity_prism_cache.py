#!/usr/bin/env python3
"""Unit tests for fail-open cross-commit prismd L1 AC in cargo_test_verdict.py (Wave 28)."""
from __future__ import annotations

import json
import multiprocessing.util
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import unittest
from unittest import mock
from pathlib import Path

CI = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(CI))
import cargo_test_verdict as ctv  # noqa: E402


class _FakePrismd:
    def __init__(self, sock_path: Path) -> None:
        self.store: dict[str, bytes] = {}
        self.requests: list[tuple[str, str, dict[str, str]]] = []
        self._lock = threading.Lock()
        self._stop = threading.Event()
        self._sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self._sock.bind(str(sock_path))
        self._sock.listen(16)
        self._sock.settimeout(0.05)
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
            threading.Thread(target=self._handle, args=(conn,), daemon=True).start()

    def _handle(self, conn: socket.socket) -> None:
        try:
            conn.settimeout(1.0)
            buf = b""
            while b"\r\n\r\n" not in buf:
                chunk = conn.recv(4096)
                if not chunk:
                    return
                buf += chunk
            head, rest = buf.split(b"\r\n\r\n", 1)
            lines = head.decode("latin1").split("\r\n")
            method, path, _ = lines[0].split(" ", 2)
            hdrs: dict[str, str] = {}
            for ln in lines[1:]:
                if ":" in ln:
                    k, v = ln.split(":", 1)
                    hdrs[k.strip().lower()] = v.strip()
            clen = int(hdrs.get("content-length", "0"))
            while len(rest) < clen:
                chunk = conn.recv(4096)
                if not chunk:
                    break
                rest += chunk
            body = rest[:clen]
            with self._lock:
                self.requests.append((method, path, hdrs))
                if method == "POST" and path == "/v1/ac/has":
                    req_keys = json.loads(body.decode("utf-8")).get("keys", [])
                    present = [k for k in req_keys if f"/v1/ac/{k}" in self.store]
                    out = json.dumps({"present": present}).encode("utf-8")
                    resp = f"HTTP/1.1 200 OK\r\nContent-Length: {len(out)}\r\nConnection: close\r\n\r\n".encode() + out
                elif method == "GET":
                    val = self.store.get(path)
                    if val is not None:
                        resp = f"HTTP/1.1 200 OK\r\nContent-Length: {len(val)}\r\nConnection: close\r\n\r\n".encode() + val
                    else:
                        resp = b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                elif method == "PUT":
                    self.store[path] = body
                    resp = b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"
                else:
                    resp = b"HTTP/1.1 405 Method Not Allowed\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            conn.sendall(resp)
        except OSError:
            pass
        finally:
            try:
                conn.close()
            except OSError:
                pass

    def close(self) -> None:
        self._stop.set()
        try:
            self._sock.close()
        except OSError:
            pass
        self._thread.join(timeout=2.0)


_GIT_ENV_ON = False
_GIT_ENV_PATCH = None


_RPPC_TPL: tuple[Path, str, str] | None = None


def _ensure_rppc_tpl() -> tuple[Path, str, str]:
    global _RPPC_TPL
    if _RPPC_TPL is not None and _RPPC_TPL[0].exists():
        return _RPPC_TPL
    tpl = Path(tempfile.mkdtemp(prefix="rppc-tpl-"))
    owner_pid = os.getpid()
    multiprocessing.util.Finalize(
        None, lambda p=tpl, pid=owner_pid: os.getpid() == pid and shutil.rmtree(p, ignore_errors=True), exitpriority=0
    )
    (tpl / "cmux-tui" / "src").mkdir(parents=True)
    (tpl / "cmux-tui" / "src" / "lib.rs").write_text("pub fn a() -> i32 { 1 }\n", encoding="utf-8")
    (tpl / "scripts" / "ci").mkdir(parents=True)
    (tpl / "scripts" / "ci" / "feat-parity-check.sh").write_text("#!/bin/bash\n", encoding="utf-8")
    (tpl / "docs").mkdir(parents=True)
    (tpl / "docs" / "note.md").write_text("v1\n", encoding="utf-8")
    _git(tpl, "init", "-q")
    base1 = _commit(tpl, "base1")
    (tpl / "cmux-tui" / "src" / "lib.rs").write_text("pub fn a() -> i32 { 2 }\n", encoding="utf-8")
    head1 = _commit(tpl, "head1")
    _git(tpl, "repack", "-adq")
    _RPPC_TPL = (tpl, base1, head1)
    return _RPPC_TPL


def setUpModule():
    global _GIT_ENV_ON, _GIT_ENV_PATCH
    if _GIT_ENV_ON:
        return
    _GIT_ENV_ON = True
    _GIT_ENV_PATCH = mock.patch.dict(os.environ, {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"})
    _GIT_ENV_PATCH.start()
    _ensure_rppc_tpl()


def tearDownModule():
    global _GIT_ENV_ON, _GIT_ENV_PATCH
    if not _GIT_ENV_ON:
        return
    _GIT_ENV_ON = False
    if _GIT_ENV_PATCH is not None:
        _GIT_ENV_PATCH.stop()
        _GIT_ENV_PATCH = None


def _git(repo: Path, *args: str) -> str:
    env = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
    return subprocess.run(
        ["git", "-C", str(repo), "-c", "core.hooksPath=/dev/null", "-c", "maintenance.auto=false", "-c", "gc.auto=0", *args],
        env=env,
        capture_output=True,
        text=True,
        check=True,
    ).stdout.strip()


def _commit(repo: Path, msg: str) -> str:
    _git(repo, "add", "-A")
    _git(repo, "-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-qm", msg)
    return _git(repo, "rev-parse", "HEAD")


class RustParityPrismCacheTests(unittest.TestCase):
    def _init_repo(self, path: Path) -> tuple[Path, str, str]:
        tpl, base1, head1 = _ensure_rppc_tpl()
        shutil.copytree(tpl, path, dirs_exist_ok=True)
        return path, base1, head1

    def test_cross_commit_hit_verdict_replay_and_invalidation(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp", prefix="ctv-prism-") as td:
            root = Path(td)
            repo, base1, _head1 = self._init_repo(root / "repo")
            sock = root / "p.sock"
            srv = _FakePrismd(sock)
            self.addCleanup(srv.close)

            env = {"PRISM_DAEMON_SOCKET": str(sock)}
            state = root / "state.json"
            verdict_in = root / "verdict-in.txt"
            verdict_out = root / "verdict-out.txt"
            verdict_line = "cmux-tui-clippy-changed: changed-lines-verdict: pass (0 own lint(s), 4 elsewhere)"
            verdict_in.write_text(verdict_line + "\n", encoding="utf-8")

            # Cold miss -> record clippy-changed pass with verdict_line.
            self.assertFalse(ctv.prism_parity_check(repo, "clippy-changed", base1, state, verdict_out=verdict_out, env=env))
            self.assertTrue(ctv.prism_parity_record(repo, state, verdict_file=verdict_in, env=env))
            self.assertEqual(len(srv.store), 1)
            self.assertTrue(all(k.startswith("/v1/ac/ci-rust-parity/") for k in srv.store))
            self.assertTrue(
                all(h.get("x-prism-ttl-seconds") == str(ctv._PRISM_RUST_PARITY_TTL_S) for m, _, h in srv.requests if m == "PUT")
            )

            # Adding an UNRELATED docs/ commit on HEAD still hits prismd L1 and replays verdict_line!
            (repo / "docs" / "note.md").write_text("v2\n", encoding="utf-8")
            _commit(repo, "unrelated docs")
            srv.requests.clear()
            self.assertTrue(ctv.prism_parity_check(repo, "clippy-changed", base1, state, verdict_out=verdict_out, env=env))
            self.assertEqual(verdict_out.read_text(encoding="utf-8").strip(), verdict_line)
            self.assertEqual([m for m, _, _ in srv.requests], ["POST", "GET"])

            # Mode isolation: compile-rust misses clippy-changed's entry.
            self.assertFalse(ctv.prism_parity_check(repo, "compile-rust", base1, state, env=env))
            self.assertTrue(ctv.prism_parity_record(repo, state, env=env))
            self.assertTrue(ctv.prism_parity_check(repo, "compile-rust", base1, state, env=env))

            # Modifying cmux-tui/ invalidates BOTH modes!
            (repo / "cmux-tui" / "src" / "lib.rs").write_text("pub fn a() -> i32 { 3 }\n", encoding="utf-8")
            _commit(repo, "touch rust")
            self.assertFalse(ctv.prism_parity_check(repo, "clippy-changed", base1, state, env=env))
            self.assertFalse(ctv.prism_parity_check(repo, "compile-rust", base1, state, env=env))

    def test_ci_stable_overlay_and_fail_closed_guards(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp", prefix="ctv-ovl-") as td:
            root = Path(td)
            repo, base1, _head1 = self._init_repo(root / "repo")
            sock = root / "p.sock"
            srv = _FakePrismd(sock)
            self.addCleanup(srv.close)

            env = {"PRISM_DAEMON_SOCKET": str(sock)}
            state = root / "state.json"

            # RFD 0284 ci-stable overlay under scripts/ci/: records & hits under overlay_digest.
            (repo / "scripts" / "ci" / "feat-parity-check.sh").write_text("#!/bin/bash\n# overlay v2\n", encoding="utf-8")
            self.assertFalse(ctv.prism_parity_check(repo, "compile-rust", base1, state, env=env))
            self.assertTrue(ctv.prism_parity_record(repo, state, env=env))
            self.assertTrue(ctv.prism_parity_check(repo, "compile-rust", base1, state, env=env))

            # Rule #0 & opt-outs disable cache even on warm entry.
            for bad_env in (
                {"PRISM_DAEMON_SOCKET": "", "CMUX_PRISMD_SOCKET": str(sock)},
                {**env, "CMUX_PRISMD_DISABLE": "1"},
                {**env, "CMUX_RUST_PARITY_NO_PRISM_CACHE": "1"},
                {**env, "CMUX_FEAT_PARITY_NO_PRISM_CACHE": "1"},
            ):
                self.assertFalse(ctv.prism_parity_check(repo, "compile-rust", base1, state, env=bad_env))

            # Mutating overlaid scripts/ci/ file invalidates key and blocks record with stale state.
            (repo / "scripts" / "ci" / "feat-parity-check.sh").write_text("#!/bin/bash\n# overlay v3\n", encoding="utf-8")
            self.assertFalse(ctv.prism_parity_record(repo, state, env=env))
            self.assertFalse(ctv.prism_parity_check(repo, "compile-rust", base1, state, env=env))

            # Symlink under scripts/ci/ fails closed.
            os.symlink(str(repo / "docs" / "note.md"), str(repo / "scripts" / "ci" / "link.md"))
            self.assertIsNone(ctv._prism_repo_overlay_digest(repo))
            (repo / "scripts" / "ci" / "link.md").unlink()

            # Non-overlay dirty Rust file fails closed.
            (repo / "cmux-tui" / "src" / "lib.rs").write_text("// dirty\n", encoding="utf-8")
            self.assertIsNone(ctv._prism_repo_overlay_digest(repo))
            self.assertFalse(ctv.prism_parity_check(repo, "compile-rust", base1, state, env=env))

            # Fork PR refuses write.
            event_path = root / "event.json"
            event_path.write_text(
                json.dumps({"pull_request": {"head": {"repo": {"full_name": "fork/cmux"}}}}),
                encoding="utf-8",
            )
            self.assertFalse(
                ctv._prism_write_allowed({
                    "GITHUB_ACTIONS": "true",
                    "GITHUB_EVENT_NAME": "pull_request",
                    "GITHUB_REPOSITORY": "manaflow-ai/cmux",
                    "GITHUB_EVENT_PATH": str(event_path),
                })
            )

    def test_head_check_tracks_all_cargo_manifests_and_member_tests_isolates_scope(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp", prefix="ctv-hc-mem-") as td:
            root = Path(td)
            repo, base1, _head1 = self._init_repo(root / "repo")
            (repo / "other-ws").mkdir(parents=True)
            (repo / "other-ws" / "Cargo.lock").write_text("# lock v1\n", encoding="utf-8")
            _commit(repo, "add other lock")
            sock = root / "p.sock"
            srv = _FakePrismd(sock)
            self.addCleanup(srv.close)

            env = {"PRISM_DAEMON_SOCKET": str(sock)}
            state = root / "state.json"

            # head-check: cold miss -> record -> cross-commit hit on unrelated docs/ commit.
            self.assertFalse(ctv.prism_parity_check(repo, "head-check", base1, state, env=env))
            self.assertTrue(ctv.prism_parity_record(repo, state, env=env))
            (repo / "docs" / "note.md").write_text("v3\n", encoding="utf-8")
            _commit(repo, "unrelated docs 2")
            self.assertTrue(ctv.prism_parity_check(repo, "head-check", base1, state, env=env))

            # Modifying ANY tracked Cargo.lock outside cmux-tui/ MUST invalidate head-check!
            (repo / "other-ws" / "Cargo.lock").write_text("# lock v2\n", encoding="utf-8")
            _commit(repo, "bump other lock")
            self.assertFalse(ctv.prism_parity_check(repo, "head-check", base1, state, env=env))

            # member-tests: no base SHA required; isolates extra target scope & shard/debug env.
            self.assertFalse(
                ctv.prism_parity_check(repo, "member-tests", "", state, extra="crates/acpmux||cmux_next_", env=env)
            )
            self.assertTrue(ctv.prism_parity_record(repo, state, env=env))
            self.assertTrue(
                ctv.prism_parity_check(repo, "member-tests", "", state, extra="crates/acpmux||cmux_next_", env=env)
            )
            # Different member/filter misses!
            self.assertFalse(
                ctv.prism_parity_check(repo, "member-tests", "", state, extra="crates/cmux-tui|it|idle_wakeups::cmux_next_", env=env)
            )
            # Different shard env misses!
            self.assertFalse(
                ctv.prism_parity_check(
                    repo,
                    "member-tests",
                    "",
                    state,
                    extra="crates/acpmux||cmux_next_",
                    env={**env, "ACPMUX_TEST_SHARD": "shard-2"},
                )
            )
            # Unrelated docs/ commit still hits member-tests, while touching cmux-tui/ invalidates it!
            (repo / "docs" / "note.md").write_text("v4\n", encoding="utf-8")
            _commit(repo, "unrelated docs 3")
            self.assertTrue(
                ctv.prism_parity_check(repo, "member-tests", "", state, extra="crates/acpmux||cmux_next_", env=env)
            )
            (repo / "cmux-tui" / "src" / "lib.rs").write_text("pub fn a() -> i32 { 4 }\n", encoding="utf-8")
            _commit(repo, "touch cmux-tui")
            self.assertFalse(
                ctv.prism_parity_check(repo, "member-tests", "", state, extra="crates/acpmux||cmux_next_", env=env)
            )

            # daemon-tests: no base SHA required; cross-commit hit on docs/, invalidates on cmux-tui/ & shard env.
            self.assertFalse(ctv.prism_parity_check(repo, "daemon-tests", "", state, env=env))
            self.assertTrue(ctv.prism_parity_record(repo, state, env=env))
            (repo / "docs" / "note.md").write_text("v5\n", encoding="utf-8")
            _commit(repo, "unrelated docs 4")
            self.assertTrue(ctv.prism_parity_check(repo, "daemon-tests", "", state, env=env))
            self.assertFalse(
                ctv.prism_parity_check(repo, "daemon-tests", "", state, env={**env, "ACPMUX_TEST_SHARD": "other"})
            )
            (repo / "cmux-tui" / "src" / "lib.rs").write_text("pub fn a() -> i32 { 5 }\n", encoding="utf-8")
            _commit(repo, "touch cmux-tui 2")
            self.assertFalse(ctv.prism_parity_check(repo, "daemon-tests", "", state, env=env))


    def test_web_sdk_and_rust_workspace_modes_cross_commit_and_invalidation(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp", prefix="ctv-w24-") as td:
            root = Path(td)
            repo, _base1, _head1 = self._init_repo(root / "repo")
            # Populate web/, sdk-rust crates (with path dep), sdk-msrv bindings/, and external rust-workspace.
            (repo / "web" / "src").mkdir(parents=True)
            (repo / "web" / "src" / "app.ts").write_text("export const x = 1;\n", encoding="utf-8")
            (repo / "webviews").mkdir(parents=True, exist_ok=True)
            (repo / "webviews" / "package.json").write_text('{"packageManager":"bun@1.4.4"}\n', encoding="utf-8")
            (repo / "scripts" / "webviews_bun_version.py").write_text("print('1.4.4')\n", encoding="utf-8")
            (repo / "cmux-tui" / "Cargo.toml").write_text(
                '[workspace]\nmembers = ["crates/cmux-sdk", "crates/cmux-sidebar", "crates/shared"]\n',
                encoding="utf-8",
            )
            (repo / "cmux-tui" / "Cargo.lock").write_text("# lock v1\n", encoding="utf-8")
            (repo / "cmux-tui" / "rust-toolchain.toml").write_text('[toolchain]\nchannel = "1.90.0"\n', encoding="utf-8")
            for crate, deps in (
                ("shared", ""),
                ("cmux-sdk", 'shared = { path = "../shared" }\n'),
                ("cmux-sidebar", ""),
            ):
                cdir = repo / "cmux-tui" / "crates" / crate / "src"
                cdir.mkdir(parents=True, exist_ok=True)
                (cdir.parent / "Cargo.toml").write_text(
                    f'[package]\nname = "{crate}"\nversion = "0.1.0"\n[dependencies]\n{deps}',
                    encoding="utf-8",
                )
                (cdir / "lib.rs").write_text("pub fn v() -> i32 { 1 }\n", encoding="utf-8")
            (repo / "cmux-tui" / "bindings" / "rust" / "src").mkdir(parents=True)
            (repo / "cmux-tui" / "bindings" / "rust" / "src" / "lib.rs").write_text("pub fn b() {}\n", encoding="utf-8")
            (repo / "workers" / "demo" / "src").mkdir(parents=True)
            (repo / "workers" / "demo" / "Cargo.toml").write_text(
                '[package]\nname = "demo"\nversion = "0.1.0"\n[dependencies]\n'
                'shared = { path = "../../cmux-tui/crates/shared" }\n',
                encoding="utf-8",
            )
            (repo / "workers" / "demo" / "src" / "lib.rs").write_text("pub fn d() {}\n", encoding="utf-8")
            _commit(repo, "seed web sdk and rust-workspace")

            sock = root / "p.sock"
            srv = _FakePrismd(sock)
            self.addCleanup(srv.close)
            env = {"PRISM_DAEMON_SOCKET": str(sock)}
            state = root / "state.json"

            # 1. web mode: cold -> record -> cross-commit hit on unrelated docs/ -> invalidates on web/ edit!
            self.assertFalse(ctv.prism_parity_check(repo, "web", "", state, env=env))
            self.assertTrue(ctv.prism_parity_record(repo, state, env=env))
            (repo / "docs" / "note.md").write_text("unrelated-web\n", encoding="utf-8")
            _commit(repo, "unrelated docs web")
            self.assertTrue(ctv.prism_parity_check(repo, "web", "", state, env=env))
            (repo / "web" / "src" / "app.ts").write_text("export const x = 2;\n", encoding="utf-8")
            _commit(repo, "edit web")
            self.assertFalse(ctv.prism_parity_check(repo, "web", "", state, env=env))

            # 2. sdk-msrv mode: cross-commit hit on unrelated edit -> invalidates on cmux-tui/bindings/ edit!
            self.assertFalse(ctv.prism_parity_check(repo, "sdk-msrv", "", state, env=env))
            self.assertTrue(ctv.prism_parity_record(repo, state, env=env))
            (repo / "docs" / "note.md").write_text("unrelated-msrv\n", encoding="utf-8")
            _commit(repo, "unrelated docs msrv")
            self.assertTrue(ctv.prism_parity_check(repo, "sdk-msrv", "", state, env=env))
            (repo / "cmux-tui" / "bindings" / "rust" / "src" / "lib.rs").write_text("pub fn b() { let _ = 1; }\n", encoding="utf-8")
            _commit(repo, "edit bindings")
            self.assertFalse(ctv.prism_parity_check(repo, "sdk-msrv", "", state, env=env))

            # 3. sdk-rust & rust-workspace: transitive path dep `cmux-tui/crates/shared` invalidates BOTH!
            self.assertFalse(ctv.prism_parity_check(repo, "sdk-rust", "", state, env=env))
            self.assertTrue(ctv.prism_parity_record(repo, state, env=env))
            self.assertFalse(ctv.prism_parity_check(repo, "rust-workspace", "", state, extra="workers/demo", env=env))
            self.assertTrue(ctv.prism_parity_record(repo, state, env=env))
            (repo / "docs" / "note.md").write_text("unrelated-rw\n", encoding="utf-8")
            _commit(repo, "unrelated docs rw")
            self.assertTrue(ctv.prism_parity_check(repo, "sdk-rust", "", state, env=env))
            self.assertTrue(ctv.prism_parity_check(repo, "rust-workspace", "", state, extra="workers/demo", env=env))
            # Path traversal or nonexistent workspace fails closed!
            self.assertFalse(ctv.prism_parity_check(repo, "rust-workspace", "", state, extra="../escape", env=env))
            self.assertFalse(ctv.prism_parity_check(repo, "rust-workspace", "", state, extra="workers/missing", env=env))
            # Editing transitive path dep `cmux-tui/crates/shared` invalidates BOTH sdk-rust and workers/demo!
            (repo / "cmux-tui" / "crates" / "shared" / "src" / "lib.rs").write_text("pub fn v() -> i32 { 2 }\n", encoding="utf-8")
            _commit(repo, "edit shared path dep")
            self.assertFalse(ctv.prism_parity_check(repo, "sdk-rust", "", state, env=env))
            self.assertFalse(ctv.prism_parity_check(repo, "rust-workspace", "", state, extra="workers/demo", env=env))


    def test_cef_shim_cpp_and_notices_cross_commit_and_invalidation(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp", prefix="ctv-w25-") as td:
            root = Path(td)
            repo, _base1, _head1 = self._init_repo(root / "repo")
            (repo / "Packages" / "macOS" / "CmuxNext" / "CEFShim" / "src").mkdir(parents=True)
            (repo / "Packages" / "macOS" / "CmuxNext" / "CEFShim" / "src" / "a.h").write_text("// v1\n", encoding="utf-8")
            (repo / "schemas" / "local-file-scope").mkdir(parents=True)
            (repo / "schemas" / "local-file-scope" / "vectors.json").write_text("[]\n", encoding="utf-8")
            (repo / "scripts" / "cmux-next" / "notices").mkdir(parents=True, exist_ok=True)
            (repo / "scripts" / "cmux-next" / "generate-third-party-notices.sh").write_text("#!/bin/sh\n", encoding="utf-8")
            (repo / "scripts" / "cmux-next" / "notices" / "hand-written.md").write_text("hw v1\n", encoding="utf-8")
            (repo / "Native" / "DiffSidecar").mkdir(parents=True)
            (repo / "Native" / "DiffSidecar" / "Cargo.lock").write_text("# lock v1\n", encoding="utf-8")
            _commit(repo, "seed cef-shim-cpp and notices")

            sock = root / "p.sock"
            srv = _FakePrismd(sock)
            self.addCleanup(srv.close)
            env = {"PRISM_DAEMON_SOCKET": str(sock)}
            state = root / "state.json"

            # cef-shim-cpp: cold -> record -> cross-commit hit on unrelated docs/ -> invalidates on CEFShim/ or schemas/ edit!
            self.assertFalse(ctv.prism_parity_check(repo, "cef-shim-cpp", "", state, env=env))
            self.assertTrue(ctv.prism_parity_record(repo, state, env=env))
            (repo / "docs" / "note.md").write_text("unrelated-cef\n", encoding="utf-8")
            _commit(repo, "unrelated docs cef")
            self.assertTrue(ctv.prism_parity_check(repo, "cef-shim-cpp", "", state, env=env))
            (repo / "schemas" / "local-file-scope" / "vectors.json").write_text("[1]\n", encoding="utf-8")
            _commit(repo, "edit schema vectors")
            self.assertFalse(ctv.prism_parity_check(repo, "cef-shim-cpp", "", state, env=env))

            # notices: cold -> record -> cross-commit hit on unrelated docs/ -> invalidates on ANY Cargo.lock or hand-written.md edit!
            self.assertFalse(ctv.prism_parity_check(repo, "notices", "", state, env=env))
            self.assertTrue(ctv.prism_parity_record(repo, state, env=env))
            (repo / "docs" / "note.md").write_text("unrelated-notices\n", encoding="utf-8")
            _commit(repo, "unrelated docs notices")
            self.assertTrue(ctv.prism_parity_check(repo, "notices", "", state, env=env))
            (repo / "Native" / "DiffSidecar" / "Cargo.lock").write_text("# lock v2\n", encoding="utf-8")
            _commit(repo, "bump diffsidecar lock")
            self.assertFalse(ctv.prism_parity_check(repo, "notices", "", state, env=env))


    def test_rust_check_mode_cross_commit_isolation_and_invalidation(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp", prefix="ctv-w26-") as td:
            root = Path(td)
            repo, _base1, _head1 = self._init_repo(root / "repo")
            (repo / "Native" / "OptChat" / "optchat-chief" / "src").mkdir(parents=True)
            (repo / "Native" / "OptChat" / "optchat-chief" / "src" / "main.rs").write_text("fn main() {}\n", encoding="utf-8")
            (repo / "scripts" / "ci" / "cmux-tui-base-red.tsv").write_text("# empty\n", encoding="utf-8")
            _commit(repo, "seed rust-check inputs")

            sock = root / "p.sock"
            srv = _FakePrismd(sock)
            self.addCleanup(srv.close)
            env = {"PRISM_DAEMON_SOCKET": str(sock)}
            state = root / "state.json"

            ex_clippy = "mode=clippy|filter=|shard=|scope=|test_scope=|day="
            ex_test = "mode=test|filter=cmux_link::|shard=|scope=cmux-tui:lib|test_scope=-p cmux-tui --lib|day=2026-12-29"
            self.assertFalse(ctv.prism_parity_check(repo, "rust-check", "", state, extra=ex_clippy, env=env))
            self.assertTrue(ctv.prism_parity_record(repo, state, env=env))
            # Unrelated docs/ commit still hits clippy; different mode/filter/shard misses!
            (repo / "docs" / "note.md").write_text("unrelated-rc\n", encoding="utf-8")
            _commit(repo, "unrelated docs rc")
            self.assertTrue(ctv.prism_parity_check(repo, "rust-check", "", state, extra=ex_clippy, env=env))
            self.assertFalse(ctv.prism_parity_check(repo, "rust-check", "", state, extra=ex_test, env=env))

            # Editing cmux-tui/ or optchat-chief invalidates rust-check!
            (repo / "Native" / "OptChat" / "optchat-chief" / "src" / "main.rs").write_text("fn main() { let _ = 1; }\n", encoding="utf-8")
            _commit(repo, "edit optchat-chief")
            self.assertFalse(ctv.prism_parity_check(repo, "rust-check", "", state, extra=ex_clippy, env=env))


    def test_mode_scoped_overlay_survives_unrelated_ci_infra_churn_and_fails_closed(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp", prefix="ctv-scope-") as td:
            root = Path(td)
            repo, base1, _head1 = self._init_repo(root / "repo")
            (repo / "scripts" / "ci" / "cmux-tui-rust-check.sh").write_text("#!/bin/bash\n# v1\n", encoding="utf-8")
            (repo / "scripts" / "ci" / "unrelated_tool.py").write_text("v = 1\n", encoding="utf-8")
            (repo / "tests").mkdir(exist_ok=True)
            (repo / "tests" / "test_unrelated.py").write_text("t = 1\n", encoding="utf-8")
            _commit(repo, "seed scripts")
            sock = root / "p.sock"
            srv = _FakePrismd(sock)
            self.addCleanup(srv.close)
            env = {"PRISM_DAEMON_SOCKET": str(sock)}
            state = root / "state.json"

            # Simulate CI_INFRA_SHA #1: unrelated scripts/ci + tests/ files overlaid.
            (repo / "scripts" / "ci" / "unrelated_tool.py").write_text("v = 2\n", encoding="utf-8")
            (repo / "tests" / "test_unrelated.py").write_text("t = 2\n", encoding="utf-8")
            for mode, bsha in (("clippy-changed", base1), ("compile-rust", base1), ("rust-check", "")):
                self.assertFalse(ctv.prism_parity_check(repo, mode, bsha, state, env=env))
                self.assertTrue(ctv.prism_parity_record(repo, state, env=env))

            # Simulate CI_INFRA_SHA #2: unrelated overlay churn MUST still hit across ALL modes!
            (repo / "scripts" / "ci" / "unrelated_tool.py").write_text("v = 3\n", encoding="utf-8")
            (repo / "scripts" / "ci" / "brand_new_unrelated.py").write_text("z = 1\n", encoding="utf-8")
            (repo / "tests" / "test_unrelated.py").write_text("t = 3\n", encoding="utf-8")
            for mode, bsha in (("clippy-changed", base1), ("compile-rust", base1), ("rust-check", "")):
                self.assertTrue(ctv.prism_parity_check(repo, mode, bsha, state, env=env), f"{mode} missed on unrelated overlay churn")

            # Symlink ANYWHERE under scripts/ci (even outside mode scope) MUST fail closed!
            evil = repo / "scripts" / "ci" / "unrelated_symlink.sh"
            os.symlink(str(repo / "docs" / "note.md"), str(evil))
            self.assertIsNone(ctv._prism_repo_overlay_digest(repo, relevant_paths=ctv._prism_mode_overlay_paths("rust-check")))
            self.assertFalse(ctv.prism_parity_check(repo, "rust-check", "", state, env=env))
            evil.unlink()

            # Mutating cmux-tui-rust-check.sh MUST invalidate rust-check, while NOT invalidating clippy-changed!
            (repo / "scripts" / "ci" / "cmux-tui-rust-check.sh").write_text("#!/bin/bash\n# v2\n", encoding="utf-8")
            self.assertFalse(ctv.prism_parity_check(repo, "rust-check", "", state, env=env))
            self.assertTrue(ctv.prism_parity_check(repo, "clippy-changed", base1, state, env=env))

            # Mutating feat-parity-check.sh MUST invalidate clippy-changed & compile-rust!
            (repo / "scripts" / "ci" / "feat-parity-check.sh").write_text("#!/bin/bash\n# v2\n", encoding="utf-8")
            self.assertFalse(ctv.prism_parity_check(repo, "clippy-changed", base1, state, env=env))
            self.assertFalse(ctv.prism_parity_check(repo, "compile-rust", base1, state, env=env))


def _run_one_parallel_case(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    result = unittest.TestResult()
    cls(method_name).run(result)
    return (
        result.testsRun,
        [(str(t), tb) for t, tb in result.failures],
        [(str(t), tb) for t, tb in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _maybe_run_parallel():
    import concurrent.futures as _cf
    import multiprocessing as _mp
    import os as _os
    import sys as _sys
    import threading as _th
    import time as _time

    if (
        len(_sys.argv) != 1
        or _os.environ.get('CMUX_TEST_RUST_PARITY_PRISM_CACHE_SERIAL') == "1"
        or _th.active_count() != 1
        or _mp.current_process().daemon
        or not hasattr(_os, "fork")
    ):
        return
    loader = unittest.defaultTestLoader
    work = []
    for name, obj in list(globals().items()):
        if isinstance(obj, type) and issubclass(obj, unittest.TestCase) and obj is not unittest.TestCase:
            if obj.__module__ != __name__:
                continue
            for method in loader.getTestCaseNames(obj):
                work.append((name, method))
    workers = min(_os.cpu_count() or 1, 8, len(work))
    if workers <= 1 or len(work) < 2:
        return
    started = _time.monotonic()
    setup_mod = globals().get("setUpModule")
    teardown_mod = globals().get("tearDownModule")
    if callable(setup_mod):
        setup_mod()
    total_run = 0
    all_failures = []
    all_errors = []
    total_skipped = total_xfail = total_xpass = 0
    try:
        ctx = _mp.get_context("fork")
        with _cf.ProcessPoolExecutor(max_workers=workers, mp_context=ctx) as pool:
            for ran, fails, errs, sk, xf, xp in pool.map(_run_one_parallel_case, work):
                total_run += ran
                all_failures.extend(fails)
                all_errors.extend(errs)
                total_skipped += sk
                total_xfail += xf
                total_xpass += xp
    finally:
        if callable(teardown_mod):
            teardown_mod()
    elapsed = _time.monotonic() - started
    out = _sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\nERROR: " + desc + "\n" + "-" * 70 + "\n")
        out.write(err + ("" if err.endswith("\n") else "\n"))
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\nFAIL: " + desc + "\n" + "-" * 70 + "\n")
        out.write(err + ("" if err.endswith("\n") else "\n"))
    out.write("-" * 70 + "\n")
    out.write(f"Ran {total_run} test{'' if total_run == 1 else 's'} in {elapsed:.3f}s\n\n")
    infos = []
    ok = not all_failures and not all_errors and not total_xpass
    out.write("OK" if ok else "FAILED")
    if all_failures:
        infos.append(f"failures={len(all_failures)}")
    if all_errors:
        infos.append(f"errors={len(all_errors)}")
    if total_skipped:
        infos.append(f"skipped={total_skipped}")
    if total_xfail:
        infos.append(f"expected failures={total_xfail}")
    if total_xpass:
        infos.append(f"unexpected successes={total_xpass}")
    if infos:
        out.write(f" ({', '.join(infos)})")
    out.write("\n")
    out.flush()
    _sys.exit(0 if ok else 1)


if __name__ == "__main__":
    _maybe_run_parallel()
    unittest.main()
