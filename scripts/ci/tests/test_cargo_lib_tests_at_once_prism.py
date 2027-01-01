"""Tests for per-package cross-commit prismd L1 AC in scripts/ci/cargo-lib-tests-at-once.sh."""
from __future__ import annotations

import http.server
import json
import os
import shutil
import socketserver
import stat
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path

CI_DIR = Path(__file__).resolve().parent.parent
if str(CI_DIR) not in sys.path:
    sys.path.insert(0, str(CI_DIR))
import test_reds  # noqa: E402

COPY_FILES = (
    "cargo-lib-tests-at-once.sh",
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
    "CMUX_LIB_TESTS_NO_PRISM_CACHE",
    "CMUX_LIB_TESTS_SERIAL",
    "CMUX_TUI_PREVIOUS_BIN",
    "CMUX_TUI_BIN",
    "CMUX_GHOSTTY_SRC",
    "RUSTFLAGS",
    "CARGO_ENCODED_RUSTFLAGS",
    "RUSTDOCFLAGS",
    "CARGO_UNSTABLE_BUILD_STD",
    "CARGO_BUILD_TARGET",
    "RED_CRASH",
)


class _UnixThreadingHTTPServer(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
    daemon_threads = True


class _FakePrismd:
    def __init__(self, sock_path: Path) -> None:
        self.sock_path = sock_path
        self.store: dict[str, bytes] = {}
        self.has_calls = 0
        self.last_has_batch_size = 0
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
                        parent.last_has_batch_size = len(keys)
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

    ws = root / "cmux-tui"
    ws.mkdir()
    (ws / "Cargo.toml").write_text('[workspace]\nmembers = ["crates/*"]\nresolver = "2"\n', encoding="utf-8")
    (ws / "Cargo.lock").write_text("# lock v1\n", encoding="utf-8")
    (ws / "rust-toolchain.toml").write_text('[toolchain]\nchannel = "1.85.0"\n', encoding="utf-8")

    dep = ws / "crates" / "crate-dep"
    (dep / "src").mkdir(parents=True)
    (dep / "Cargo.toml").write_text('[package]\nname = "crate-dep"\nversion = "0.1.0"\nedition = "2021"\n', encoding="utf-8")
    (dep / "src" / "lib.rs").write_text("pub fn helper() -> u32 { 1 }\n", encoding="utf-8")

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

    cb = ws / "crates" / "crate-b"
    (cb / "src").mkdir(parents=True)
    (cb / "Cargo.toml").write_text('[package]\nname = "crate-b"\nversion = "0.1.0"\nedition = "2021"\n', encoding="utf-8")
    (cb / "src" / "lib.rs").write_text("pub fn other() -> u32 { 2 }\n", encoding="utf-8")

    _git(root, "add", "-A")
    _git(root, "commit", "-q", "-m", "init")


class CargoLibTestsAtOncePrismTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory(prefix="clt_prism_")
        self.tmp = Path(self._tmp.name)
        self.repo = self.tmp / "repo"
        self.repo.mkdir()
        _init_synthetic_repo(self.repo)
        self.bin_dir = self.tmp / "bin"
        self.bin_dir.mkdir()
        self.exes_dir = self.tmp / "exes"
        self.exes_dir.mkdir()
        self.exec_log = self.tmp / "execs.log"
        self.sock_path = self.tmp / "prismd.sock"
        self.daemon = _FakePrismd(self.sock_path)
        self.daemon.start()

        for pkg, passed in (("crate-a", 4), ("crate-b", 2)):
            _write_exec(
                self.exes_dir / pkg,
                f"""#!/usr/bin/env bash
printf '%s %s\\n' "{pkg}" "$*" >> "{self.exec_log}"
if [[ "${{FAIL_PKG:-}}" == "{pkg}" ]]; then
  echo "running 1 test"
  echo "test broken ... FAILED"
  echo ""
  echo "test result: FAILED. 0 passed; 1 failed; 0 ignored; 0 measured; 0 filtered out; finished in 0.01s"
  exit 101
fi
echo "running {passed} tests"
echo "test ok_one ... ok"
echo ""
echo "test result: ok. {passed} passed; 0 failed; 0 ignored; 0 measured; 0 filtered out; finished in 0.01s"
""",
            )

        manifest_a = str(self.repo / "cmux-tui/crates/crate-a/Cargo.toml")
        src_a = str(self.repo / "cmux-tui/crates/crate-a/src/lib.rs")
        exe_a = str(self.exes_dir / "crate-a")
        manifest_b = str(self.repo / "cmux-tui/crates/crate-b/Cargo.toml")
        src_b = str(self.repo / "cmux-tui/crates/crate-b/src/lib.rs")
        exe_b = str(self.exes_dir / "crate-b")

        art_a = json.dumps(
            {
                "reason": "compiler-artifact",
                "manifest_path": manifest_a,
                "executable": exe_a,
                "profile": {"test": True},
                "target": {"name": "crate_a", "src_path": src_a},
            }
        )
        art_b = json.dumps(
            {
                "reason": "compiler-artifact",
                "manifest_path": manifest_b,
                "executable": exe_b,
                "profile": {"test": True},
                "target": {"name": "crate_b", "src_path": src_b},
            }
        )

        _write_exec(
            self.bin_dir / "cargo",
            f"""#!/usr/bin/env bash
if [[ "${{1:-}}" == "--version" ]]; then
  echo "${{FAKE_CARGO_VER:-cargo 1.85.0 (fake)}}"
  exit 0
fi
printf '%s\\n' '{art_a}'
printf '%s\\n' '{art_b}'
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
        self._run_seq = 0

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

    def _ran_pkgs(self) -> list[str]:
        if not self.exec_log.exists():
            return []
        return [ln.split()[0] for ln in self.exec_log.read_text(encoding="utf-8").splitlines() if ln.strip()]

    def _reset_exec_log(self) -> None:
        if self.exec_log.exists():
            self.exec_log.unlink()

    def _run(
        self,
        *args: str,
        leading_flag: str = "",
        cwd: Path | None = None,
        env_overrides: dict[str, str] | None = None,
    ) -> subprocess.CompletedProcess[str]:
        self._run_seq += 1
        logdir = self.tmp / f"run-{self._run_seq}"
        cmd = ["bash", str(self.repo / "scripts/ci/cargo-lib-tests-at-once.sh")]
        if leading_flag:
            cmd.append(leading_flag)
        cmd.extend([str(logdir), *args])
        return subprocess.run(
            cmd,
            cwd=str(cwd or (self.repo / "cmux-tui")),
            env=self._base_env(**(env_overrides or {})),
            capture_output=True,
            text=True,
            check=False,
        )

    def test_batch_preflight_warm_hit_and_test_reds_clean(self) -> None:
        args = ("--profile", "fast-test", "--locked", "-p", "crate-a", "-p", "crate-b")
        r1 = self._run(*args)
        self.assertEqual(r1.returncode, 0, r1.stdout + r1.stderr)
        self.assertEqual(sorted(self._ran_pkgs()), ["crate-a", "crate-b"])
        self.assertEqual(self.daemon.has_calls, 1)
        self.assertEqual(self.daemon.last_has_batch_size, 2)
        self.assertEqual(self.daemon.put_calls, 2)

        # Warm run: 1-RTT batch /v1/ac/has, 0 binaries executed, valid Running + test result lines
        self._reset_exec_log()
        r2 = self._run(*args)
        self.assertEqual(r2.returncode, 0, r2.stdout + r2.stderr)
        self.assertEqual(self._ran_pkgs(), [])
        self.assertEqual(self.daemon.has_calls, 2)
        self.assertEqual(self.daemon.last_has_batch_size, 2)
        self.assertEqual(r2.stdout.count("prismd L1 AC hit"), 2)
        self.assertEqual(r2.stdout.count("Running unittests src/lib.rs"), 2)
        self.assertEqual(r2.stdout.count("test result: ok."), 2)

        # Verify test_reds does not consider cached output cut short or failed
        parsed = test_reds.parse_log(r2.stdout)
        self.assertEqual(parsed.failed, set())
        self.assertEqual(parsed.crashes, [])
        self.assertEqual(parsed.truncated, [])

    def test_per_package_partial_hit_across_commits_and_transitive_invalidation(self) -> None:
        args = ("--profile", "fast-test", "-p", "crate-a", "-p", "crate-b")
        self.assertEqual(self._run(*args).returncode, 0)
        self._reset_exec_log()

        # 1. Edit crate-b -> crate-a HITS, ONLY crate-b runs!
        (self.repo / "cmux-tui/crates/crate-b/src/lib.rs").write_text("pub fn other() -> u32 { 3 }\n", encoding="utf-8")
        _git(self.repo, "add", "-A")
        _git(self.repo, "commit", "-q", "-m", "edit crate-b")
        r_b = self._run(*args)
        self.assertEqual(r_b.returncode, 0, r_b.stdout + r_b.stderr)
        self.assertEqual(self._ran_pkgs(), ["crate-b"])
        self.assertIn("cargo-lib-tests-at-once (crate-a): prismd L1 AC hit", r_b.stdout)
        self.assertNotIn("cargo-lib-tests-at-once (crate-b): prismd L1 AC hit", r_b.stdout)

        # 2. Edit crate-dep (dep of crate-a) -> crate-b HITS, ONLY crate-a runs!
        self._reset_exec_log()
        (self.repo / "cmux-tui/crates/crate-dep/src/lib.rs").write_text("pub fn helper() -> u32 { 9 }\n", encoding="utf-8")
        _git(self.repo, "add", "-A")
        _git(self.repo, "commit", "-q", "-m", "edit crate-dep")
        r_dep = self._run(*args)
        self.assertEqual(r_dep.returncode, 0)
        self.assertEqual(self._ran_pkgs(), ["crate-a"])
        self.assertIn("cargo-lib-tests-at-once (crate-b): prismd L1 AC hit", r_dep.stdout)

        # 3. Edit schemas/vec.json (include_str! of crate-a) -> crate-b HITS, ONLY crate-a runs!
        self._reset_exec_log()
        (self.repo / "schemas/vec.json").write_text('{"v": 2}\n', encoding="utf-8")
        _git(self.repo, "add", "-A")
        _git(self.repo, "commit", "-q", "-m", "edit fixture")
        r_fix = self._run(*args)
        self.assertEqual(r_fix.returncode, 0)
        self.assertEqual(self._ran_pkgs(), ["crate-a"])
        self.assertIn("cargo-lib-tests-at-once (crate-b): prismd L1 AC hit", r_fix.stdout)

    def test_partial_failure_records_passing_package_only(self) -> None:
        args = ("--profile", "fast-test", "-p", "crate-a", "-p", "crate-b")
        r_fail = self._run(*args, env_overrides={"FAIL_PKG": "crate-b"})
        self.assertEqual(r_fail.returncode, 101)
        self.assertIn("error: test failed, to rerun pass `-p crate-b --lib`", r_fail.stdout)
        # Only crate-a (passed) was PUT; crate-b (failed) was NOT cached
        self.assertEqual(self.daemon.put_calls, 1)

        # Retry with crate-b fixed -> crate-a HITS, ONLY crate-b runs!
        self._reset_exec_log()
        r_ok = self._run(*args)
        self.assertEqual(r_ok.returncode, 0)
        self.assertEqual(self._ran_pkgs(), ["crate-b"])
        self.assertIn("cargo-lib-tests-at-once (crate-a): prismd L1 AC hit", r_ok.stdout)

    def test_rustflags_and_binary_args_key_separation(self) -> None:
        args = ("--profile", "fast-test", "-p", "crate-a", "-p", "crate-b")
        lld = {"RUSTFLAGS": "-C link-arg=-fuse-ld=lld"}
        self.assertEqual(self._run(*args, env_overrides=lld).returncode, 0)
        self._reset_exec_log()
        r_hit = self._run(*args, env_overrides=lld)
        self.assertEqual(r_hit.returncode, 0)
        self.assertEqual(self._ran_pkgs(), [])

        # Different binary_args (--skip) -> MISS
        r_skip = self._run(*args, "--", "--exact", "--skip", "slow_one", env_overrides=lld)
        self.assertEqual(r_skip.returncode, 0)
        self.assertEqual(sorted(self._ran_pkgs()), ["crate-a", "crate-b"])

        # Empty RUSTFLAGS -> distinct from lld RUSTFLAGS -> MISS
        self._reset_exec_log()
        r_nolld = self._run(*args)
        self.assertEqual(r_nolld.returncode, 0)
        self.assertEqual(sorted(self._ran_pkgs()), ["crate-a", "crate-b"])

    def test_fail_closed_rule0_and_opt_outs(self) -> None:
        args = ("--profile", "fast-test", "-p", "crate-a", "-p", "crate-b")
        self.assertEqual(self._run(*args).returncode, 0)
        puts_after_prime = self.daemon.put_calls

        # Rule #0: PRISM_DAEMON_SOCKET="" -> 0 daemon traffic, runs both
        self._reset_exec_log()
        has_before = self.daemon.has_calls
        r_r0 = self._run(*args, env_overrides={"PRISM_DAEMON_SOCKET": ""})
        self.assertEqual(r_r0.returncode, 0)
        self.assertEqual(self.daemon.has_calls, has_before)
        self.assertEqual(sorted(self._ran_pkgs()), ["crate-a", "crate-b"])

        # CMUX_LIB_TESTS_SERIAL=1 -> bypasses cache
        self._reset_exec_log()
        r_ser = self._run(*args, env_overrides={"CMUX_LIB_TESTS_SERIAL": "1"})
        self.assertEqual(r_ser.returncode, 0)
        self.assertEqual(sorted(self._ran_pkgs()), ["crate-a", "crate-b"])

        # --no-prism-cache -> bypasses cache
        self._reset_exec_log()
        r_flag = self._run(*args, leading_flag="--no-prism-cache")
        self.assertEqual(r_flag.returncode, 0)
        self.assertEqual(sorted(self._ran_pkgs()), ["crate-a", "crate-b"])

        # --ignored -> bypasses cache
        self._reset_exec_log()
        r_ign = self._run(*args, "--", "--ignored")
        self.assertEqual(r_ign.returncode, 0)
        self.assertEqual(sorted(self._ran_pkgs()), ["crate-a", "crate-b"])
        self.assertEqual(self.daemon.put_calls, puts_after_prime)

        # Dirty working tree -> bypasses cache
        (self.repo / "cmux-tui/crates/crate-a/src/lib.rs").write_text("// dirty\n", encoding="utf-8")
        self._reset_exec_log()
        r_dirty = self._run(*args)
        self.assertEqual(r_dirty.returncode, 0)
        self.assertEqual(sorted(self._ran_pkgs()), ["crate-a", "crate-b"])
        self.assertEqual(self.daemon.put_calls, puts_after_prime)
        _git(self.repo, "checkout", "--", ".")

        # Dead socket -> fail-open
        self._reset_exec_log()
        r_dead = self._run(*args, env_overrides={"PRISM_DAEMON_SOCKET": str(self.tmp / "nope.sock")})
        self.assertEqual(r_dead.returncode, 0)
        self.assertEqual(sorted(self._ran_pkgs()), ["crate-a", "crate-b"])


if __name__ == "__main__":
    unittest.main()
