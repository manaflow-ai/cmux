#!/usr/bin/env python3
"""Hermetic + real-prismd tests for acpmux_protocol_ir_prism_cache.py and acpmux_protocol_ir_gate.py."""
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

import acpmux_protocol_ir_prism_cache as irpc  # noqa: E402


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
        "cmux-tui/crates/acpmux/src/protocol",
        "cmux-tui/crates/acpmux/spec",
        "cmux-tui/crates/acpmux-dep/src",
        "cmux-tui/crates/unrelated/src",
    ):
        (repo / rel).mkdir(parents=True)

    shutil.copy2(CI_DIR / "acpmux_protocol_ir_gate.py", repo / "scripts/ci/acpmux_protocol_ir_gate.py")
    shutil.copy2(CI_DIR / "acpmux_protocol_ir_prism_cache.py", repo / "scripts/ci/acpmux_protocol_ir_prism_cache.py")
    (repo / "cmux-tui/Cargo.toml").write_text(
        '[workspace]\nmembers = ["crates/*"]\n[workspace.dependencies]\nacpmux-dep = { path = "crates/acpmux-dep" }\n',
        encoding="utf-8",
    )
    (repo / "cmux-tui/Cargo.lock").write_text("# lock v1\n", encoding="utf-8")
    (repo / "cmux-tui/rust-toolchain.toml").write_text('[toolchain]\nchannel = "1.86.0"\n', encoding="utf-8")
    (repo / "cmux-tui/crates/acpmux/Cargo.toml").write_text(
        '[package]\nname = "acpmux"\n[dependencies]\nacpmux-dep = { workspace = true }\n',
        encoding="utf-8",
    )
    (repo / "cmux-tui/crates/acpmux/src/protocol/mod.rs").write_text("use schemars::JsonSchema;\n#[derive(JsonSchema)]\npub struct Req;\n", encoding="utf-8")
    (repo / "cmux-tui/crates/acpmux/spec/acpmux-protocol.json").write_text('{"methods":[]}\n', encoding="utf-8")
    (repo / "cmux-tui/crates/acpmux-dep/Cargo.toml").write_text('[package]\nname = "acpmux-dep"\n', encoding="utf-8")
    (repo / "cmux-tui/crates/acpmux-dep/src/lib.rs").write_text("pub const V: u32 = 1;\n", encoding="utf-8")
    (repo / "cmux-tui/crates/unrelated/Cargo.toml").write_text('[package]\nname = "unrelated"\n', encoding="utf-8")
    (repo / "cmux-tui/crates/unrelated/src/lib.rs").write_text("pub const U: u32 = 1;\n", encoding="utf-8")

    _git(repo, "init", "-q")
    _git(repo, "add", "-A")
    _git(repo, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "base")
    (repo / "cmux-tui/crates/acpmux/src/protocol/mod.rs").write_text(
        "use schemars::JsonSchema;\n#[derive(JsonSchema)]\npub struct Req { pub id: u32 }\n",
        encoding="utf-8",
    )
    _git(repo, "add", "-A")
    _git(repo, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "edit protocol")
    return repo


class AcpmuxProtocolIrPrismCacheTests(unittest.TestCase):
    def test_closure_key_isolates_unrelated_crates_and_tracks_deps_and_spec(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp", prefix="ir-key-") as td:
            repo = _make_fake_repo(Path(td))
            k1, s1 = irpc.compute_input_key(repo, env={}, rustc_version="rustc 1.86.0")
            self.assertIsNotNone(k1)
            self.assertIsNotNone(s1)

            # Unrelated crate edit preserves key.
            (repo / "cmux-tui/crates/unrelated/src/lib.rs").write_text("pub const U: u32 = 42;\n", encoding="utf-8")
            k2, s2 = irpc.compute_input_key(repo, env={}, rustc_version="rustc 1.86.0")
            self.assertEqual((k2, s2), (k1, s1))

            # Transitive dep edit invalidates key.
            (repo / "cmux-tui/crates/acpmux-dep/src/lib.rs").write_text("pub const V: u32 = 2;\n", encoding="utf-8")
            k3, _ = irpc.compute_input_key(repo, env={}, rustc_version="rustc 1.86.0")
            self.assertNotEqual(k3, k1)

            # Spec edit invalidates both key and spec_sha256.
            (repo / "cmux-tui/crates/acpmux/spec/acpmux-protocol.json").write_text('{"methods":["a"]}\n', encoding="utf-8")
            k4, s4 = irpc.compute_input_key(repo, env={}, rustc_version="rustc 1.86.0")
            self.assertNotEqual(k4, k3)
            self.assertNotEqual(s4, s1)

    def test_gate_e2e_miss_hit_no_cache_on_fail_and_opt_outs(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp", prefix="ir-e2e-") as td:
            base = Path(td)
            repo = _make_fake_repo(base)
            srv = _FakePrismd(base / "prismd.sock")
            self.addCleanup(srv.close)

            calls = base / "cargo.calls"
            calls.write_text("", encoding="utf-8")
            bin_dir = base / "bin"
            bin_dir.mkdir()
            (bin_dir / "rustc").write_text("#!/bin/sh\necho 'rustc 1.86.0 (test)'\n", encoding="utf-8")
            (bin_dir / "rustc").chmod(0o755)
            (bin_dir / "cargo").write_text(
                '#!/usr/bin/env bash\necho "$*" >> "$CARGO_CALLS"\nexit "${CARGO_RC:-0}"\n',
                encoding="utf-8",
            )
            (bin_dir / "cargo").chmod(0o755)

            def run_gate(**extra: str) -> subprocess.CompletedProcess[str]:
                env = {
                    **os.environ,
                    "PATH": f"{bin_dir}:{os.environ.get('PATH', '/usr/bin:/bin')}",
                    "CARGO_CALLS": str(calls),
                    "PRISM_DAEMON_SOCKET": str(srv.sock_path),
                    "GIT_CONFIG_GLOBAL": os.devnull,
                    "GIT_CONFIG_NOSYSTEM": "1",
                    **extra,
                }
                return subprocess.run(
                    [sys.executable, "-I", str(repo / "scripts/ci/acpmux_protocol_ir_gate.py")],
                    cwd=str(repo),
                    env=env,
                    capture_output=True,
                    text=True,
                    check=False,
                )

            # 1. Failing cargo MUST NOT populate prismd AC!
            rf = run_gate(CARGO_RC="1")
            self.assertEqual(rf.returncode, 1)
            self.assertEqual(len(calls.read_text().splitlines()), 1)
            self.assertEqual(len(srv.put_calls), 0)

            # 2. Passing cargo records verified pass in prismd L1 AC.
            r1 = run_gate(CARGO_RC="0")
            self.assertEqual(r1.returncode, 0, r1.stdout + r1.stderr)
            self.assertEqual(len(calls.read_text().splitlines()), 2)
            self.assertEqual(len(srv.put_calls), 1)

            # 3. Second run hits prismd L1 AC and skips cargo completely!
            r2 = run_gate(CARGO_RC="99")
            self.assertEqual(r2.returncode, 0, r2.stdout + r2.stderr)
            self.assertEqual(len(calls.read_text().splitlines()), 2, "prismd hit must skip cargo!")
            self.assertIn("reused verified pass from prismd L1 AC", r2.stdout)

            # 4. Tampered spec_sha256 receipt rejected -> runs cargo.
            for k in list(srv.store.keys()):
                bad = json.loads(srv.store[k].decode("utf-8"))
                bad["spec_sha256"] = "0" * 64
                srv.store[k] = json.dumps(bad).encode("utf-8")
            r3 = run_gate(CARGO_RC="0")
            self.assertEqual(r3.returncode, 0)
            self.assertEqual(len(calls.read_text().splitlines()), 3)

            # 5. Rule #0 / disable / HTTP 500 fail open cleanly.
            bad_srv = _FakePrismd(base / "bad.sock", fail_status=500)
            self.addCleanup(bad_srv.close)
            for opt in (
                {"PRISM_DAEMON_SOCKET": ""},
                {"CMUX_ACPMUX_IR_NO_PRISM_CACHE": "1"},
                {"CMUX_PRISMD_DISABLE": "1"},
                {"PRISM_DAEMON_SOCKET": str(bad_srv.sock_path)},
            ):
                before = len(calls.read_text().splitlines())
                ro = run_gate(CARGO_RC="0", **opt)
                self.assertEqual(ro.returncode, 0, opt)
                self.assertEqual(len(calls.read_text().splitlines()), before + 1)

    def test_real_prismd_end_to_end_when_installed(self) -> None:
        real_prismd = Path("/opt/cmux/prism/prismd")
        if not (real_prismd.is_file() and os.access(real_prismd, os.X_OK)):
            self.skipTest("real /opt/cmux/prism/prismd not installed on this host")

        with tempfile.TemporaryDirectory(dir="/tmp", prefix="ir-real-") as td:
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
                if sock.exists() and irpc.probe_socket(str(sock)):
                    break
                time.sleep(0.05)

            env = {**os.environ, "PRISM_DAEMON_SOCKET": str(sock)}
            p1 = irpc.check_cached_pass(repo, env=env)
            self.assertFalse(p1["hit"])
            self.assertTrue(p1["input_key"] and p1["spec_sha256"])

            ok = irpc.record_pass(
                repo,
                expected_input_key=p1["input_key"],
                expected_spec_sha=p1["spec_sha256"],
                sock_path=str(sock),
                env=env,
            )
            self.assertTrue(ok)

            p2 = irpc.check_cached_pass(repo, env=env)
            self.assertTrue(p2["hit"], p2)
            self.assertEqual(p2["input_key"], p1["input_key"])


if __name__ == "__main__":
    unittest.main()
