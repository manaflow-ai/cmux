"""Tests for cross-commit prismd L1 Action Caching in scripts/ci/cargo-test-selected.sh."""
from __future__ import annotations

import http.server
import json
import os
import shutil
import socketserver
import stat
import subprocess
import tempfile
import threading
import unittest
from pathlib import Path

CI_DIR = Path(__file__).resolve().parent.parent
SCRIPT_SRC = CI_DIR / "cargo-test-selected.sh"
COPY_FILES = (
    "cargo-test-selected.sh",
    "cargo-test-wine.sh",
    "cargo_test_verdict.py",
    "ci_process_tree.py",
    "git_tree.py",
    "test_reds.py",
)

STRIP_ENV = (
    "CI",
    "GITHUB_ACTIONS",
    "PRISM_DAEMON_SOCKET",
    "CMUX_PRISMD_SOCKET",
    "CMUX_PRISMD_DISABLE",
    "CMUX_PRISM_DAEMON",
    "CMUX_RUST_PARITY_NO_PRISM_CACHE",
    "CMUX_FEAT_PARITY_NO_PRISM_CACHE",
    "CMUX_SELECTED_TEST_NO_PRISM_CACHE",
    "CMUX_TUI_PREVIOUS_BIN",
    "CMUX_TUI_BIN",
    "CMUX_GHOSTTY_SRC",
    "RUSTFLAGS",
    "CARGO_ENCODED_RUSTFLAGS",
    "RUSTDOCFLAGS",
    "CARGO_UNSTABLE_BUILD_STD",
    "CARGO_BUILD_TARGET",
    "WINEDLLOVERRIDES",
)


class _UnixThreadingHTTPServer(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
    daemon_threads = True


class _FakePrismd:
    def __init__(self, sock_path: Path) -> None:
        self.sock_path = sock_path
        self.store: dict[str, bytes] = {}
        self.has_calls = 0
        self.get_calls = 0
        self.put_calls = 0
        self._lock = threading.Lock()
        parent = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, format: str, *args: object) -> None:  # noqa: A002
                return

            def do_POST(self) -> None:  # noqa: N802
                n = int(self.headers.get("Content-Length", "0"))
                raw = self.rfile.read(n)
                if self.path == "/v1/ac/has":
                    req = json.loads(raw.decode("utf-8"))
                    keys = req.get("keys", [])
                    with parent._lock:
                        parent.has_calls += 1
                        present = [k for k in keys if k in parent.store]
                    body = json.dumps({"present": present}).encode("utf-8")
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                    return
                self.send_response(404)
                self.end_headers()

            def do_GET(self) -> None:  # noqa: N802
                if self.path.startswith("/v1/ac/"):
                    key = self.path[len("/v1/ac/") :]
                    with parent._lock:
                        parent.get_calls += 1
                        blob = parent.store.get(key)
                    if blob is None:
                        self.send_response(404)
                        self.end_headers()
                        return
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(blob)))
                    self.end_headers()
                    self.wfile.write(blob)
                    return
                self.send_response(404)
                self.end_headers()

            def do_PUT(self) -> None:  # noqa: N802
                n = int(self.headers.get("Content-Length", "0"))
                raw = self.rfile.read(n)
                if self.path.startswith("/v1/ac/"):
                    key = self.path[len("/v1/ac/") :].split("?", 1)[0]
                    with parent._lock:
                        parent.put_calls += 1
                        parent.store[key] = raw
                    self.send_response(200)
                    self.send_header("Content-Length", "2")
                    self.end_headers()
                    self.wfile.write(b"{}")
                    return
                self.send_response(404)
                self.end_headers()

        self._server = _UnixThreadingHTTPServer(str(sock_path), Handler)
        self._thread = threading.Thread(target=self._server.serve_forever, daemon=True, kwargs={"poll_interval": 0.01})

    def start(self) -> None:
        self._thread.start()

    def stop(self) -> None:
        self._server.shutdown()
        self._server.server_close()


def _write_exec(path: Path, body: str) -> None:
    path.write_text(body, encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


def _git(repo: Path, *args: str) -> str:
    env = {
        "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
        "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_CONFIG_GLOBAL": "/dev/null",
        "GIT_AUTHOR_NAME": "Test",
        "GIT_AUTHOR_EMAIL": "test@example.com",
        "GIT_COMMITTER_NAME": "Test",
        "GIT_COMMITTER_EMAIL": "test@example.com",
    }
    proc = subprocess.run(
        ["git", "-C", str(repo), *args],
        env=env,
        capture_output=True,
        text=True,
        check=True,
    )
    return proc.stdout.strip()


def _init_synthetic_repo(root: Path) -> None:
    _git(root, "init", "-q")
    (root / ".gitignore").write_text(".build/\ntarget/\n", encoding="utf-8")
    ci = root / "scripts" / "ci"
    ci.mkdir(parents=True)
    for name in COPY_FILES:
        dst = ci / name
        shutil.copy2(CI_DIR / name, dst)
        if name.endswith(".sh"):
            dst.chmod(dst.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)

    (root / ".cargo").mkdir()
    (root / ".cargo" / "config.toml").write_text("# cargo config\n", encoding="utf-8")
    (root / "schemas").mkdir()
    (root / "schemas" / "vec.json").write_text('{"v": 1}\n', encoding="utf-8")
    (root / "docs").mkdir()
    (root / "docs" / "readme.md").write_text("# docs v1\n", encoding="utf-8")

    ws = root / "cmux-tui"
    ws.mkdir()
    (ws / "Cargo.toml").write_text(
        '[workspace]\nmembers = ["crates/*"]\nresolver = "2"\n',
        encoding="utf-8",
    )
    (ws / "Cargo.lock").write_text("# lock v1\n", encoding="utf-8")
    (ws / "rust-toolchain.toml").write_text('[toolchain]\nchannel = "1.85.0"\n', encoding="utf-8")

    # crate-dep: path dependency of crate-a
    dep = ws / "crates" / "crate-dep"
    (dep / "src").mkdir(parents=True)
    (dep / "Cargo.toml").write_text(
        '[package]\nname = "crate-dep"\nversion = "0.1.0"\nedition = "2021"\n',
        encoding="utf-8",
    )
    (dep / "src" / "lib.rs").write_text("pub fn helper() -> u32 { 1 }\n", encoding="utf-8")

    # crate-a: depends on crate-dep and references ../../../schemas/vec.json
    ca = ws / "crates" / "crate-a"
    (ca / "src").mkdir(parents=True)
    (ca / "Cargo.toml").write_text(
        '[package]\nname = "crate-a"\nversion = "0.1.0"\nedition = "2021"\n'
        '[dependencies]\ncrate-dep = { path = "../crate-dep" }\n',
        encoding="utf-8",
    )
    (ca / "src" / "lib.rs").write_text(
        'const VEC: &str = include_str!("../../../schemas/vec.json");\n'
        "pub fn val() -> usize { VEC.len() + crate_dep::helper() as usize }\n",
        encoding="utf-8",
    )

    # crate-b: completely independent crate
    cb = ws / "crates" / "crate-b"
    (cb / "src").mkdir(parents=True)
    (cb / "Cargo.toml").write_text(
        '[package]\nname = "crate-b"\nversion = "0.1.0"\nedition = "2021"\n',
        encoding="utf-8",
    )
    (cb / "src" / "lib.rs").write_text("pub fn other() -> u32 { 2 }\n", encoding="utf-8")

    _git(root, "add", "-A")
    _git(root, "commit", "-q", "-m", "init")


class CargoTestSelectedPrismTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory(prefix="cts_prism_")
        self.tmp = Path(self._tmp.name)
        self.repo = self.tmp / "repo"
        self.repo.mkdir()
        _init_synthetic_repo(self.repo)
        self.bin_dir = self.tmp / "bin"
        self.bin_dir.mkdir()
        self.cargo_log = self.tmp / "cargo_calls.log"
        self.sock_path = self.tmp / "prismd.sock"
        self.daemon = _FakePrismd(self.sock_path)
        self.daemon.start()

        _write_exec(
            self.bin_dir / "cargo",
            f"""#!/usr/bin/env bash
if [[ "${{1:-}}" == "--version" ]]; then
  echo "${{FAKE_CARGO_VER:-cargo 1.85.0 (fake)}}"
  exit 0
fi
printf '%s\\n' "$*" >> "{self.cargo_log}"
printf '%b' "${{FAKE_CARGO_OUT-running 3 tests\\ntest a ... ok\\ntest b ... ok\\ntest c ... ok\\n\\ntest result: ok. 3 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out; finished in 0.01s\\n}}"
exit "${{FAKE_CARGO_RC:-0}}"
""",
        )
        _write_exec(
            self.bin_dir / "rustc",
            """#!/usr/bin/env bash
if [[ "${1:-}" == "--version" ]]; then
  echo "${FAKE_RUSTC_VER:-rustc 1.85.0 (fake)}"
  exit 0
fi
exit 0
""",
        )
        _write_exec(
            self.bin_dir / "wine64",
            """#!/usr/bin/env bash
if [[ "${1:-}" == "--version" ]]; then
  echo "${FAKE_WINE_VER:-wine-9.0}"
  exit 0
fi
exit 0
""",
        )

    def tearDown(self) -> None:
        self.daemon.stop()
        self._tmp.cleanup()

    def _base_env(self, **overrides: str) -> dict[str, str]:
        env = {k: v for k, v in os.environ.items() if k not in STRIP_ENV}
        for k in list(env):
            if k.startswith(("CARGO_CFG_", "CMUX_LIVE_", "CMUX_REAL_")) or (
                k.startswith("CARGO_TARGET_") and k.endswith("_RUNNER")
            ):
                env.pop(k, None)
        env["PATH"] = f"{self.bin_dir}:{env.get('PATH', '/usr/bin:/bin')}"
        env["PRISM_DAEMON_SOCKET"] = str(self.sock_path)
        env.update(overrides)
        return env

    def _cargo_test_calls(self) -> int:
        if not self.cargo_log.exists():
            return 0
        return len([ln for ln in self.cargo_log.read_text(encoding="utf-8").splitlines() if ln.strip()])

    def _run(self, *args: str, cwd: Path | None = None, env_overrides: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
        env = self._base_env(**(env_overrides or {}))
        return subprocess.run(
            ["bash", str(self.repo / "scripts" / "ci" / "cargo-test-selected.sh"), *args],
            cwd=str(cwd or (self.repo / "cmux-tui")),
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )

    def test_cold_miss_then_warm_hit_and_cross_commit_immunity(self) -> None:
        sel = ("-p", "crate-a", "--lib", "val::", "--", "--test-threads=1")
        r1 = self._run(*sel)
        self.assertEqual(r1.returncode, 0, r1.stdout + r1.stderr)
        self.assertIn("cargo-test-selected: 3 test(s) ran for: cargo test", r1.stdout)
        self.assertEqual(self._cargo_test_calls(), 1)
        self.assertEqual(self.daemon.put_calls, 1)

        # Same commit warm hit skips cargo completely
        r2 = self._run(*sel)
        self.assertEqual(r2.returncode, 0, r2.stdout + r2.stderr)
        self.assertIn("prismd L1 AC hit", r2.stdout)
        self.assertIn("cargo-test-selected: 3 test(s) ran for: cargo test", r2.stdout)
        self.assertEqual(self._cargo_test_calls(), 1)

        # Commit edit to unrelated crate-b and docs -> STILL hits!
        (self.repo / "cmux-tui/crates/crate-b/src/lib.rs").write_text("pub fn other() -> u32 { 99 }\n", encoding="utf-8")
        (self.repo / "docs/readme.md").write_text("# docs v2\n", encoding="utf-8")
        _git(self.repo, "add", "-A")
        _git(self.repo, "commit", "-q", "-m", "unrelated crate and docs edit")

        r3 = self._run(*sel)
        self.assertEqual(r3.returncode, 0, r3.stdout + r3.stderr)
        self.assertIn("prismd L1 AC hit", r3.stdout)
        self.assertEqual(self._cargo_test_calls(), 1)

    def test_transitive_closure_invalidation(self) -> None:
        sel = ("-p", "crate-a", "--lib", "val::")
        self.assertEqual(self._run(*sel).returncode, 0)
        self.assertEqual(self._cargo_test_calls(), 1)

        # 1. Edit path dependency crate-dep -> MISS
        (self.repo / "cmux-tui/crates/crate-dep/src/lib.rs").write_text("pub fn helper() -> u32 { 2 }\n", encoding="utf-8")
        _git(self.repo, "add", "-A")
        _git(self.repo, "commit", "-q", "-m", "edit dep")
        r_dep = self._run(*sel)
        self.assertEqual(r_dep.returncode, 0)
        self.assertNotIn("prismd L1 AC hit", r_dep.stdout)
        self.assertEqual(self._cargo_test_calls(), 2)

        # 2. Edit outside-workspace included fixture schemas/vec.json -> MISS
        (self.repo / "schemas/vec.json").write_text('{"v": 2}\n', encoding="utf-8")
        _git(self.repo, "add", "-A")
        _git(self.repo, "commit", "-q", "-m", "edit fixture")
        r_fix = self._run(*sel)
        self.assertEqual(r_fix.returncode, 0)
        self.assertNotIn("prismd L1 AC hit", r_fix.stdout)
        self.assertEqual(self._cargo_test_calls(), 3)

        # 3. Edit crate-a itself -> MISS
        (self.repo / "cmux-tui/crates/crate-a/src/lib.rs").write_text(
            'const VEC: &str = include_str!("../../../schemas/vec.json");\n'
            "pub fn val() -> usize { VEC.len() + crate_dep::helper() as usize + 1 }\n",
            encoding="utf-8",
        )
        _git(self.repo, "add", "-A")
        _git(self.repo, "commit", "-q", "-m", "edit crate-a")
        r_self = self._run(*sel)
        self.assertEqual(r_self.returncode, 0)
        self.assertNotIn("prismd L1 AC hit", r_self.stdout)
        self.assertEqual(self._cargo_test_calls(), 4)

        # 4. Different filter arg -> MISS
        r_flt = self._run("-p", "crate-a", "--lib", "other_filter::")
        self.assertEqual(r_flt.returncode, 0)
        self.assertNotIn("prismd L1 AC hit", r_flt.stdout)
        self.assertEqual(self._cargo_test_calls(), 5)

    def test_fail_closed_invariants(self) -> None:
        sel = ("-p", "crate-a", "--lib", "val::")
        # Prime cache cleanly
        self.assertEqual(self._run(*sel).returncode, 0)
        self.assertEqual(self._cargo_test_calls(), 1)
        self.assertEqual(self.daemon.put_calls, 1)

        # 1. --ignored bypasses cache
        r_ign = self._run("-p", "crate-a", "--lib", "val::", "--", "--ignored")
        self.assertEqual(r_ign.returncode, 0)
        self.assertEqual(self._cargo_test_calls(), 2)
        self.assertEqual(self.daemon.put_calls, 1)

        # 2. External binary / RUSTFLAGS env vars bypass cache
        for env_key, env_val in (
            ("CMUX_TUI_PREVIOUS_BIN", "/tmp/prev-bin"),
            ("CMUX_TUI_BIN", "/tmp/tui-bin"),
            ("RUSTFLAGS", "-Copt-level=0"),
            ("CARGO_TARGET_X86_64_PC_WINDOWS_GNU_RUNNER", "/tmp/custom-runner"),
        ):
            before = self._cargo_test_calls()
            r = self._run(*sel, env_overrides={env_key: env_val})
            self.assertEqual(r.returncode, 0)
            self.assertNotIn("prismd L1 AC hit", r.stdout)
            self.assertEqual(self._cargo_test_calls(), before + 1, env_key)
            self.assertEqual(self.daemon.put_calls, 1, env_key)

        # 3. Stub cargo without semver bypasses cache
        before = self._cargo_test_calls()
        r_stub = self._run(*sel, env_overrides={"FAKE_CARGO_VER": "stub-cargo"})
        self.assertEqual(r_stub.returncode, 0)
        self.assertEqual(self._cargo_test_calls(), before + 1)
        self.assertEqual(self.daemon.put_calls, 1)

        # 4. Running outside cmux-tui cwd bypasses cache
        before = self._cargo_test_calls()
        r_cwd = self._run(*sel, cwd=self.repo)
        self.assertEqual(r_cwd.returncode, 0)
        self.assertEqual(self._cargo_test_calls(), before + 1)
        self.assertEqual(self.daemon.put_calls, 1)

        # 5. Dirty working tree bypasses cache
        (self.repo / "cmux-tui/crates/crate-a/src/lib.rs").write_text("// dirty\n", encoding="utf-8")
        before = self._cargo_test_calls()
        r_dirty = self._run(*sel)
        self.assertEqual(r_dirty.returncode, 0)
        self.assertNotIn("prismd L1 AC hit", r_dirty.stdout)
        self.assertEqual(self._cargo_test_calls(), before + 1)
        self.assertEqual(self.daemon.put_calls, 1)
        _git(self.repo, "checkout", "--", ".")

        # 6. Failing test preserves exit 101 and never PUTs
        r_fail = self._run(
            "-p",
            "crate-b",
            "--lib",
            env_overrides={
                "FAKE_CARGO_RC": "101",
                "FAKE_CARGO_OUT": "test result: FAILED. 0 passed; 1 failed; 0 ignored; 0 measured; 0 filtered out\n",
            },
        )
        self.assertEqual(r_fail.returncode, 101)
        self.assertEqual(self.daemon.put_calls, 1)

        # 7. Zero tests ran fails with exit 1 and never PUTs
        r_zero = self._run(
            "-p",
            "crate-b",
            "--lib",
            env_overrides={
                "FAKE_CARGO_OUT": "running 0 tests\ntest result: ok. 0 passed; 0 failed; 0 ignored; 0 measured; 5 filtered out\n",
            },
        )
        self.assertEqual(r_zero.returncode, 1)
        self.assertIn("ran no test", r_zero.stderr)
        self.assertEqual(self.daemon.put_calls, 1)

    def test_opt_outs_rule0_and_fail_open_dead_socket(self) -> None:
        sel = ("-p", "crate-a", "--lib", "val::")
        self.assertEqual(self._run(*sel).returncode, 0)
        self.assertEqual(self._cargo_test_calls(), 1)

        # Rule #0: explicit empty PRISM_DAEMON_SOCKET disables all daemon traffic
        has_before = self.daemon.has_calls
        r_r0 = self._run(*sel, env_overrides={"PRISM_DAEMON_SOCKET": ""})
        self.assertEqual(r_r0.returncode, 0)
        self.assertNotIn("prismd L1 AC hit", r_r0.stdout)
        self.assertEqual(self.daemon.has_calls, has_before)
        self.assertEqual(self._cargo_test_calls(), 2)

        # --no-prism-cache & env opt-outs
        r_flag = self._run("--no-prism-cache", *sel)
        self.assertEqual(r_flag.returncode, 0)
        self.assertNotIn("prismd L1 AC hit", r_flag.stdout)
        self.assertEqual(self._cargo_test_calls(), 3)

        r_env = self._run(*sel, env_overrides={"CMUX_SELECTED_TEST_NO_PRISM_CACHE": "1"})
        self.assertEqual(r_env.returncode, 0)
        self.assertNotIn("prismd L1 AC hit", r_env.stdout)
        self.assertEqual(self._cargo_test_calls(), 4)

        # Dead socket fails open cleanly
        r_dead = self._run(*sel, env_overrides={"PRISM_DAEMON_SOCKET": str(self.tmp / "missing.sock")})
        self.assertEqual(r_dead.returncode, 0)
        self.assertEqual(self._cargo_test_calls(), 5)

    def test_wine_runner_allowed_and_version_keyed(self) -> None:
        sel = ("-p", "crate-a", "--lib", "--target", "x86_64-pc-windows-gnu", "val::")
        wine_env = {
            "CARGO_TARGET_X86_64_PC_WINDOWS_GNU_RUNNER": str(self.bin_dir / "wine64"),
            "WINEDLLOVERRIDES": "mscoree,mshtml=",
            "FAKE_WINE_VER": "wine-9.0",
        }
        r1 = self._run(*sel, env_overrides=wine_env)
        self.assertEqual(r1.returncode, 0, r1.stdout + r1.stderr)
        self.assertEqual(self._cargo_test_calls(), 1)

        r2 = self._run(*sel, env_overrides=wine_env)
        self.assertEqual(r2.returncode, 0)
        self.assertIn("prismd L1 AC hit", r2.stdout)
        self.assertEqual(self._cargo_test_calls(), 1)

        # Upgrading wine invalidates the key
        wine_env_v2 = dict(wine_env, FAKE_WINE_VER="wine-10.0")
        r3 = self._run(*sel, env_overrides=wine_env_v2)
        self.assertEqual(r3.returncode, 0)
        self.assertNotIn("prismd L1 AC hit", r3.stdout)
        self.assertEqual(self._cargo_test_calls(), 2)


if __name__ == "__main__":
    unittest.main()
