#!/usr/bin/env python3
"""Hermetic unit and end-to-end tests for prismd L1 AC in cmux-tui-focused-test.sh."""
from __future__ import annotations

import http.server
import json
import os
from pathlib import Path
import shutil
import socketserver
import stat
import subprocess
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
    for name in ("cmux-tui-focused-test.sh", "cargo_test_verdict.py", "ci_process_tree.py", "git_tree.py", "test_reds.py", "crate_results.py", "hung_test_watchdog.py"):
        src = CI_DIR / name
        if src.is_file():
            shutil.copy2(src, repo / "scripts" / "ci" / name)
    _write_exec(
        repo / "scripts" / "ci" / "cmux-tui-test-packages.py",
        '#!/usr/bin/env python3\nprint("-p cmux-demo")\n',
    )
    (repo / "cmux-tui" / "src").mkdir(parents=True, exist_ok=True)
    (repo / "cmux-tui" / "Cargo.toml").write_text('[package]\nname = "cmux-demo"\nversion = "0.1.0"\n', encoding="utf-8")
    (repo / "cmux-tui" / "src" / "lib.rs").write_text("pub fn v() -> i32 { 1 }\n", encoding="utf-8")

    bin_dir = repo / "bin"
    _write_exec(
        bin_dir / "cargo",
        """#!/usr/bin/env bash
if [ "$1" = "--version" ]; then
  echo "${FAKE_CARGO_VER:-cargo 1.88.0 (abc123 2026-01-01)}"
  exit 0
fi
echo "cargo:$*" >> "$CALLS"
case "$*" in
  *"--list --ignored"*)
    printf "%b" "${FAKE_IGNORED:-}"
    exit 0
    ;;
  *"--list"*)
    printf "%b" "${FAKE_LISTING-mod::t1: test\\nmod::t2: test\\n}"
    exit 0
    ;;
esac
if [ "${FAKE_CARGO_FAIL:-0}" = 1 ]; then
  exit 1
fi
exit 0
""",
    )
    _git(repo, "init", "-q")
    _git(repo, "add", "-A")
    _git(repo, "commit", "-q", "-m", "initial")
    return repo


class FocusedTestPrismCacheTests(unittest.TestCase):
    def _run_focused(
        self, repo: Path, calls: Path, gh_out: Path, args: list[str], extra_env: dict[str, str]
    ) -> subprocess.CompletedProcess[str]:
        gh_out.write_text("", encoding="utf-8")
        env = {
            **os.environ,
            "PATH": f"{repo / 'bin'}:{os.environ.get('PATH', '')}",
            "CALLS": str(calls),
            "GITHUB_OUTPUT": str(gh_out),
            "RUNNER_TEMP": str(calls.parent),
            "GIT_CONFIG_GLOBAL": os.devnull,
            "GIT_CONFIG_NOSYSTEM": "1",
        }
        for k in (
            "CMUX_PRISMD_DISABLE",
            "CMUX_PRISM_DAEMON",
            "CMUX_TUI_FOCUSED_NO_PRISM_CACHE",
            "CMUX_TUI_FOCUSED_ALLOW_NONE_ON_HOST",
            "PRISM_DAEMON_SOCKET",
        ):
            env.pop(k, None)
        env.update(extra_env)
        return subprocess.run(
            ["bash", str(repo / "scripts" / "ci" / "cmux-tui-focused-test.sh"), *args],
            cwd=str(repo / "cmux-tui"),
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )

    def test_focused_and_relay_cold_warm_github_output_cross_commit_and_fail_closed(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            repo = _setup_repo(base / "repo")
            srv = _FakePrismd(base / "prismd.sock")
            self.addCleanup(srv.close)

            # 1. Cold normal focused run executes cargo test and records selected=2 with 7d TTL.
            c1, g1 = base / "c1.log", base / "g1.out"
            r1 = self._run_focused(repo, c1, g1, ["my_filter", "--test-threads=2"], {"PRISM_DAEMON_SOCKET": str(srv.sock_path)})
            self.assertEqual(r1.returncode, 0, r1.stdout + r1.stderr)
            self.assertEqual(g1.read_text().strip(), "selected=2")
            self.assertTrue(c1.exists())
            self.assertEqual(len(srv.put_calls), 1)
            self.assertEqual(srv.put_calls[0][1].get("x-prism-ttl-seconds"), "604800")

            # 2. Warm run hits prismd L1 AC, writes exact selected=2 to GITHUB_OUTPUT, and invokes cargo ZERO times!
            c2, g2 = base / "c2.log", base / "g2.out"
            r2 = self._run_focused(repo, c2, g2, ["my_filter", "--test-threads=2"], {"PRISM_DAEMON_SOCKET": str(srv.sock_path)})
            self.assertEqual(r2.returncode, 0, r2.stdout + r2.stderr)
            self.assertFalse(c2.exists(), f"warm hit must not call cargo, got {c2.read_text() if c2.exists() else ''}")
            self.assertEqual(g2.read_text().strip(), "selected=2")
            self.assertIn("reused from prismd L1 AC (selected=2)", r2.stdout)

            # 3. Cross-commit survival: commit unrelated doc outside cmux-tui -> STILL hits prismd!
            (repo / "docs").mkdir(exist_ok=True)
            (repo / "docs" / "note.md").write_text("hi\n", encoding="utf-8")
            _git(repo, "add", "-A")
            _git(repo, "commit", "-q", "-m", "unrelated doc")
            c3, g3 = base / "c3.log", base / "g3.out"
            r3 = self._run_focused(repo, c3, g3, ["my_filter", "--test-threads=2"], {"PRISM_DAEMON_SOCKET": str(srv.sock_path)})
            self.assertEqual(r3.returncode, 0, r3.stdout + r3.stderr)
            self.assertFalse(c3.exists())
            self.assertEqual(g3.read_text().strip(), "selected=2")

            # 4. chatmux_relay shortcut caches cold -> warm cleanly too.
            cr1, gr1 = base / "cr1.log", base / "gr1.out"
            rr1 = self._run_focused(repo, cr1, gr1, ["chatmux_relay"], {"PRISM_DAEMON_SOCKET": str(srv.sock_path)})
            self.assertEqual(rr1.returncode, 0, rr1.stdout + rr1.stderr)
            self.assertIn("test -p chatmux-relay", cr1.read_text())
            cr2, gr2 = base / "cr2.log", base / "gr2.out"
            rr2 = self._run_focused(repo, cr2, gr2, ["chatmux_relay"], {"PRISM_DAEMON_SOCKET": str(srv.sock_path)})
            self.assertEqual(rr2.returncode, 0, rr2.stdout + rr2.stderr)
            self.assertFalse(cr2.exists())

            # 5. ALLOW_NONE_ON_HOST=1 with 0 tests caches selected=0 cleanly; without ALLOW_NONE fails and does NOT cache.
            cn1, gn1 = base / "cn1.log", base / "gn1.out"
            rn1 = self._run_focused(
                repo,
                cn1,
                gn1,
                ["linux_only"],
                {"PRISM_DAEMON_SOCKET": str(srv.sock_path), "FAKE_LISTING": "", "CMUX_TUI_FOCUSED_ALLOW_NONE_ON_HOST": "1"},
            )
            self.assertEqual(rn1.returncode, 0, rn1.stdout + rn1.stderr)
            self.assertEqual(gn1.read_text().strip(), "selected=0")
            cn2, gn2 = base / "cn2.log", base / "gn2.out"
            rn2 = self._run_focused(
                repo,
                cn2,
                gn2,
                ["linux_only"],
                {"PRISM_DAEMON_SOCKET": str(srv.sock_path), "FAKE_LISTING": "", "CMUX_TUI_FOCUSED_ALLOW_NONE_ON_HOST": "1"},
            )
            self.assertEqual(rn2.returncode, 0, rn2.stdout + rn2.stderr)
            self.assertFalse(cn2.exists())
            self.assertEqual(gn2.read_text().strip(), "selected=0")

            # Without ALLOW_NONE_ON_HOST=1, same filter uses distinct key and MUST fail!
            cn3, gn3 = base / "cn3.log", base / "gn3.out"
            rn3 = self._run_focused(repo, cn3, gn3, ["linux_only"], {"PRISM_DAEMON_SOCKET": str(srv.sock_path), "FAKE_LISTING": ""})
            self.assertEqual(rn3.returncode, 1)

            # 6. Edit inside cmux-tui invalidates cleanly; failing test is NEVER cached!
            (repo / "cmux-tui" / "src" / "lib.rs").write_text("pub fn v() -> i32 { 2 }\n", encoding="utf-8")
            _git(repo, "add", "-A")
            _git(repo, "commit", "-q", "-m", "edit cmux-tui")
            cf1, gf1 = base / "cf1.log", base / "gf1.out"
            rf1 = self._run_focused(
                repo,
                cf1,
                gf1,
                ["my_filter", "--test-threads=2"],
                {"PRISM_DAEMON_SOCKET": str(srv.sock_path), "FAKE_CARGO_FAIL": "1"},
            )
            self.assertEqual(rf1.returncode, 1)
            cf2, gf2 = base / "cf2.log", base / "gf2.out"
            rf2 = self._run_focused(repo, cf2, gf2, ["my_filter", "--test-threads=2"], {"PRISM_DAEMON_SOCKET": str(srv.sock_path)})
            self.assertEqual(rf2.returncode, 0, rf2.stdout + rf2.stderr)
            self.assertTrue(cf2.exists(), "failed run must not be cached")

            # 7. Dirty tree, Rule #0, opt-outs, non-semver cargo, cargo version bump, and HTTP 500 fail-open.
            (repo / "cmux-tui" / "dirty.rs").write_text("// dirty\n", encoding="utf-8")
            cd1, gd1 = base / "cd1.log", base / "gd1.out"
            self.assertEqual(self._run_focused(repo, cd1, gd1, ["my_filter", "--test-threads=2"], {"PRISM_DAEMON_SOCKET": str(srv.sock_path)}).returncode, 0)
            self.assertTrue(cd1.exists())
            (repo / "cmux-tui" / "dirty.rs").unlink()

            for tag, opt_env in (
                ("rule0", {"PRISM_DAEMON_SOCKET": ""}),
                ("disable", {"PRISM_DAEMON_SOCKET": str(srv.sock_path), "CMUX_PRISMD_DISABLE": "1"}),
                ("optout", {"PRISM_DAEMON_SOCKET": str(srv.sock_path), "CMUX_TUI_FOCUSED_NO_PRISM_CACHE": "1"}),
                ("stub_cargo", {"PRISM_DAEMON_SOCKET": str(srv.sock_path), "FAKE_CARGO_VER": "stub"}),
                ("cargo_bump", {"PRISM_DAEMON_SOCKET": str(srv.sock_path), "FAKE_CARGO_VER": "cargo 1.89.0 (xyz)"}),
            ):
                co, go = base / f"c_{tag}.log", base / f"g_{tag}.out"
                ro = self._run_focused(repo, co, go, ["my_filter", "--test-threads=2"], opt_env)
                self.assertEqual(ro.returncode, 0, ro.stdout + ro.stderr)
                self.assertTrue(co.exists(), f"{tag} must bypass cache")

            bad_srv = _FakePrismd(base / "bad.sock", fail_status=500)
            self.addCleanup(bad_srv.close)
            cb, gb = base / "cb.log", base / "gb.out"
            self.assertEqual(self._run_focused(repo, cb, gb, ["my_filter", "--test-threads=2"], {"PRISM_DAEMON_SOCKET": str(bad_srv.sock_path)}).returncode, 0)
            self.assertTrue(cb.exists())


if __name__ == "__main__":
    unittest.main()
