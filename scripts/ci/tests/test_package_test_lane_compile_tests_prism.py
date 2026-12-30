#!/usr/bin/env python3
"""Hermetic unit and end-to-end tests for prismd L1 AC in package-test-lane.sh compile-tests."""
from __future__ import annotations

import http.server
import json
import os
from pathlib import Path
import shutil
import socketserver
import stat
import subprocess
import sys
import tempfile
import threading
import unittest

CI_DIR = Path(__file__).resolve().parents[1]


class _ThreadingUnixHTTPServer(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
    daemon_threads = True
    allow_reuse_address = True


class _FakePrismd:
    def __init__(self, sock_path: Path, *, fail_status: int | None = None) -> None:
        self.sock_path = sock_path
        self.fail_status = fail_status
        self.store: dict[str, bytes] = {}
        self.has_calls: list[list[str]] = []
        self.put_calls: list[tuple[str, dict[str, str]]] = []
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

            def do_POST(self) -> None:
                length = int(self.headers.get("Content-Length") or 0)
                raw = self.rfile.read(length) if length > 0 else b"{}"
                if parent.fail_status is not None:
                    self._send(parent.fail_status, b'{"error":"injected"}')
                    return
                if self.path != "/v1/ac/has":
                    self._send(404, b'{"error":"not found"}')
                    return
                keys = list((json.loads(raw.decode("utf-8")) or {}).get("keys") or [])
                with parent._lock:
                    parent.has_calls.append(keys)
                    present = [k for k in keys if k in parent.store]
                self._send(200, json.dumps({"present": present}).encode("utf-8"))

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
                hdrs = {k.lower(): v for k, v in self.headers.items()}
                with parent._lock:
                    parent.put_calls.append((key, hdrs))
                    parent.store[key] = raw
                self._send(200, b'{"ok":true}')

        if sock_path.exists():
            sock_path.unlink()
        self._srv = _ThreadingUnixHTTPServer(str(sock_path), Handler)
        self._thread = threading.Thread(target=self._srv.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True)
        self._thread.start()

    def close(self) -> None:
        self._srv.shutdown()
        self._srv.server_close()
        self._thread.join(timeout=5)
        if self.sock_path.exists():
            self.sock_path.unlink()


def _git(repo: Path, *args: str) -> None:
    env = {
        **os.environ,
        "GIT_CONFIG_GLOBAL": os.devnull,
        "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_AUTHOR_NAME": "Test",
        "GIT_AUTHOR_EMAIL": "test@example.com",
        "GIT_COMMITTER_NAME": "Test",
        "GIT_COMMITTER_EMAIL": "test@example.com",
    }
    subprocess.run(["git", "-c", "core.hooksPath=/dev/null", *args], cwd=str(repo), env=env, check=True, capture_output=True)


def _write_exec(path: Path, content: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content, encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IXUSR)


def _setup_repo(repo: Path) -> Path:
    (repo / "scripts" / "ci").mkdir(parents=True, exist_ok=True)
    for name in (
        "package-test-lane.sh",
        "reuse_package_results.py",
        "ci_process_tree.py",
        "swift-test-debug-info.sh",
        "run_with_timeout.py",
    ):
        src = CI_DIR / name
        dst = repo / "scripts" / "ci" / name
        shutil.copy2(src, dst)

    # Lightweight package_input_key stub that hashes the package's HEAD git tree cleanly.
    (repo / "scripts" / "ci" / "package_input_key.py").write_text(
        """#!/usr/bin/env python3
import hashlib, subprocess
from pathlib import Path

def package_keys(repo: Path, names, extra, revision="HEAD"):
    out = {}
    for name in names:
        for plat in ("Shared", "macOS", "Linux"):
            rel = f"Packages/{plat}/{name}"
            p = subprocess.run(["git", "-C", str(repo), "rev-parse", "--verify", "-q", f"{revision}:{rel}"],
                               capture_output=True, text=True, check=False)
            if p.returncode == 0 and p.stdout.strip():
                out[name] = hashlib.sha256(f"{rel}:{p.stdout.strip()}".encode()).hexdigest()
                break
    return out
""",
        encoding="utf-8",
    )

    _write_exec(
        repo / "scripts" / "select-ci-xcode.sh",
        "#!/usr/bin/env bash\nexport DEVELOPER_DIR=\"${DEVELOPER_DIR:-/fake/xcode}\"\n",
    )
    _write_exec(
        repo / "scripts" / "ci" / "compile_test_plan.py",
        '#!/usr/bin/env python3\nimport os\nprint(os.environ["FAKE_PLAN"])\n',
    )
    _write_exec(
        repo / "scripts" / "ci" / "swift_package_submodules.py",
        "#!/usr/bin/env python3\n",
    )
    (repo / "scripts" / "ci" / "swiftpm-binary-module-guard.sh").write_text(
        """swiftpm_binary_module_guard() {
  echo "guard:$1" >> "$CALLS"
}
swiftpm_stale_module_failure() { return 1; }
swiftpm_unverified_build() { return 1; }
swiftpm_manifest_missing_dep_failure() { return 1; }
swiftpm_purge_build_outputs() { :; }
""",
        encoding="utf-8",
    )

    for pkg in ("Packages/Shared/PkgA", "Packages/Shared/PkgB"):
        (repo / pkg / "Sources").mkdir(parents=True, exist_ok=True)
        (repo / pkg / "Package.swift").write_text(f'// swift-tools-version: 6.0\n// {pkg}\n', encoding="utf-8")
        (repo / pkg / "Sources" / "Lib.swift").write_text("public let x = 1\n", encoding="utf-8")

    bin_dir = repo / "bin"
    _write_exec(
        bin_dir / "swift",
        """#!/usr/bin/env bash
if [ "$1" = "--version" ]; then
  echo "Swift version 6.4.2 (fake)"
  exit 0
fi
echo "swift:$*" >> "$CALLS"
pkg=""
for ((i = 1; i <= $#; i++)); do
  if [ "${!i}" = --package-path ]; then
    j=$((i + 1))
    pkg="${!j}"
  fi
done
[ -z "$pkg" ] || mkdir -p "$pkg/.build"
if [ -n "${FAIL_TARGET:-}" ]; then
  for arg in "$@"; do
    if [ "$arg" = "$FAIL_TARGET" ]; then
      echo "error: synthetic compile error in $FAIL_TARGET"
      exit 1
    fi
  done
fi
echo "Build complete!"
""",
    )
    (repo / "xcode" / "Contents" / "Developer").mkdir(parents=True, exist_ok=True)
    sdk_dir = repo / "sdk"
    sdk_dir.mkdir(parents=True, exist_ok=True)
    _write_exec(bin_dir / "xcodebuild", '#!/usr/bin/env bash\necho "Xcode 27.2"\n')
    _write_exec(
        bin_dir / "xcrun",
        f"""#!/usr/bin/env bash
case " $* " in
  *" --show-sdk-path "*) echo "{sdk_dir}" ;;
  *) echo "27B52" ;;
esac
""",
    )
    _write_exec(bin_dir / "sw_vers", '#!/usr/bin/env bash\necho "27.0.1"\n')
    if sys.executable and not (bin_dir / "python3").exists():
        (bin_dir / "python3").symlink_to(sys.executable)

    (repo / ".gitignore").write_text(".build/\n", encoding="utf-8")
    _git(repo, "init", "-q")
    _git(repo, "add", "-A")
    _git(repo, "commit", "-q", "-m", "initial")
    return repo


class CompileTestsPrismCacheTests(unittest.TestCase):
    def _run_compile(self, repo: Path, calls_file: Path, plan: str, extra_env: dict[str, str]) -> subprocess.CompletedProcess[str]:
        env = {
            **os.environ,
            "PATH": f"{repo / 'bin'}:{os.environ.get('PATH', '')}",
            "CALLS": str(calls_file),
            "FAKE_PLAN": plan,
            "DEVELOPER_DIR": str(repo / "xcode" / "Contents" / "Developer"),
            "CMUX_PACKAGE_LANE_TEST_OS": "Linux",
            "CMUX_COMPILE_TESTS_JOBS": "1",
            "GIT_CONFIG_GLOBAL": os.devnull,
            "GIT_CONFIG_NOSYSTEM": "1",
        }
        for k in ("CMUX_PRISMD_DISABLE", "CMUX_PRISM_DAEMON", "CMUX_PACKAGE_REUSE_NO_PRISM_CACHE", "PRISM_DAEMON_SOCKET", "CMUX_SWIFT_TEST_DEBUG_INFO"):
            env.pop(k, None)
        env.update(extra_env)
        return subprocess.run(
            ["bash", "scripts/ci/package-test-lane.sh", "compile-tests", "--all"],
            cwd=str(repo),
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )

    def test_compile_tests_cold_warm_partial_build_tests_cross_commit_and_fail_closed(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            repo = _setup_repo(base / "repo")
            srv = _FakePrismd(base / "prismd.sock")
            self.addCleanup(srv.close)

            # 1. Cold per-target run compiles T1 and T2 and records both in prismd.
            c1 = base / "c1.log"
            r1 = self._run_compile(repo, c1, "Packages/Shared/PkgA T1 T2", {"PRISM_DAEMON_SOCKET": str(srv.sock_path)})
            self.assertEqual(r1.returncode, 0, r1.stdout + r1.stderr)
            c1_txt = c1.read_text()
            self.assertIn("--target T1", c1_txt)
            self.assertIn("--target T2", c1_txt)
            self.assertEqual(len(srv.put_calls), 2)
            for _k, hdrs in srv.put_calls:
                self.assertEqual(hdrs.get("x-prism-ttl-seconds"), "604800")

            # 2. Warm run hits 2/2 via 1-RTT POST /v1/ac/has and invokes swift build & guard ZERO times!
            c2 = base / "c2.log"
            r2 = self._run_compile(repo, c2, "Packages/Shared/PkgA T1 T2", {"PRISM_DAEMON_SOCKET": str(srv.sock_path)})
            self.assertEqual(r2.returncode, 0, r2.stdout + r2.stderr)
            self.assertFalse(c2.exists(), f"warm hit must not invoke swift/guard, got {c2.read_text() if c2.exists() else ''}")
            self.assertIn("reused from prismd L1 AC", r2.stdout)
            self.assertIn("compiled (prismd)", r2.stdout)

            # 3. Partial hit: T1 & T2 hit, ONLY T3 compiles!
            c3 = base / "c3.log"
            r3 = self._run_compile(repo, c3, "Packages/Shared/PkgA T1 T2 T3", {"PRISM_DAEMON_SOCKET": str(srv.sock_path)})
            self.assertEqual(r3.returncode, 0, r3.stdout + r3.stderr)
            c3_txt = c3.read_text()
            self.assertNotIn("--target T1", c3_txt)
            self.assertNotIn("--target T2", c3_txt)
            self.assertIn("--target T3", c3_txt)

            # 4. Whole-package --build-tests records compile-tests:build-tests, so subsequent subset targets hit immediately!
            c4 = base / "c4.log"
            r4 = self._run_compile(repo, c4, "Packages/Shared/PkgB", {"PRISM_DAEMON_SOCKET": str(srv.sock_path)})
            self.assertEqual(r4.returncode, 0, r4.stdout + r4.stderr)
            self.assertIn("--build-tests", c4.read_text())

            c5 = base / "c5.log"
            r5 = self._run_compile(repo, c5, "Packages/Shared/PkgB Sub1 Sub2", {"PRISM_DAEMON_SOCKET": str(srv.sock_path)})
            self.assertEqual(r5.returncode, 0, r5.stdout + r5.stderr)
            self.assertFalse(c5.exists(), "subset targets after --build-tests must hit prismd without swift build")
            self.assertIn("compile-tests:build-tests", r5.stdout)

            # 5. Cross-commit survival & scoped invalidation: edit PkgA + unrelated doc ->
            # PkgA misses and recompiles, PkgB STILL hits!
            (repo / "docs").mkdir(exist_ok=True)
            (repo / "docs" / "note.md").write_text("hi\n", encoding="utf-8")
            (repo / "Packages" / "Shared" / "PkgA" / "Sources" / "Lib.swift").write_text("public let x = 2\n", encoding="utf-8")
            _git(repo, "add", "-A")
            _git(repo, "commit", "-q", "-m", "edit PkgA and docs")

            c6 = base / "c6.log"
            r6 = self._run_compile(
                repo,
                c6,
                "Packages/Shared/PkgA T1\nPackages/Shared/PkgB Sub1",
                {"PRISM_DAEMON_SOCKET": str(srv.sock_path)},
            )
            self.assertEqual(r6.returncode, 0, r6.stdout + r6.stderr)
            c6_txt = c6.read_text()
            self.assertIn("Packages/Shared/PkgA", c6_txt)
            self.assertNotIn("Packages/Shared/PkgB", c6_txt)

            # 6. Failed target is NEVER recorded, while sibling passing target IS recorded!
            c7 = base / "c7.log"
            r7 = self._run_compile(
                repo,
                c7,
                "Packages/Shared/PkgA TGood TBad",
                {"PRISM_DAEMON_SOCKET": str(srv.sock_path), "FAIL_TARGET": "TBad"},
            )
            self.assertEqual(r7.returncode, 1)
            c8 = base / "c8.log"
            r8 = self._run_compile(
                repo,
                c8,
                "Packages/Shared/PkgA TGood TBad",
                {"PRISM_DAEMON_SOCKET": str(srv.sock_path)},
            )
            self.assertEqual(r8.returncode, 0, r8.stdout + r8.stderr)
            c8_txt = c8.read_text()
            self.assertNotIn("--target TGood", c8_txt)
            self.assertIn("--target TBad", c8_txt)

            # 7. Dirty tree, debug-info change, Rule #0, env opt-outs, and HTTP 500 fail-open.
            (repo / "Packages" / "Shared" / "PkgB" / "dirty.swift").write_text("// dirty\n", encoding="utf-8")
            c_dirty = base / "c_dirty.log"
            r_dirty = self._run_compile(repo, c_dirty, "Packages/Shared/PkgB Sub1", {"PRISM_DAEMON_SOCKET": str(srv.sock_path)})
            self.assertEqual(r_dirty.returncode, 0, r_dirty.stdout + r_dirty.stderr)
            self.assertIn("--target Sub1", c_dirty.read_text())
            (repo / "Packages" / "Shared" / "PkgB" / "dirty.swift").unlink()

            for tag, opt_env in (
                ("dwarf", {"PRISM_DAEMON_SOCKET": str(srv.sock_path), "CMUX_SWIFT_TEST_DEBUG_INFO": "dwarf"}),
                ("rule0", {"PRISM_DAEMON_SOCKET": ""}),
                ("disable", {"PRISM_DAEMON_SOCKET": str(srv.sock_path), "CMUX_PRISMD_DISABLE": "1"}),
                ("optout", {"PRISM_DAEMON_SOCKET": str(srv.sock_path), "CMUX_PACKAGE_REUSE_NO_PRISM_CACHE": "1"}),
            ):
                co = base / f"c_{tag}.log"
                ro = self._run_compile(repo, co, "Packages/Shared/PkgB Sub1", opt_env)
                self.assertEqual(ro.returncode, 0, ro.stdout + ro.stderr)
                self.assertIn("--target Sub1", co.read_text(), f"{tag} must bypass cache")

            bad_srv = _FakePrismd(base / "bad.sock", fail_status=500)
            self.addCleanup(bad_srv.close)
            c_bad = base / "c_bad.log"
            r_bad = self._run_compile(repo, c_bad, "Packages/Shared/PkgB Sub1", {"PRISM_DAEMON_SOCKET": str(bad_srv.sock_path)})
            self.assertEqual(r_bad.returncode, 0, r_bad.stdout + r_bad.stderr)
            self.assertIn("--target Sub1", c_bad.read_text())


if __name__ == "__main__":
    unittest.main()
