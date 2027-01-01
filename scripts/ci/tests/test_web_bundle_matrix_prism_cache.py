#!/usr/bin/env python3
"""Hermetic unit and end-to-end tests for web_bundle_matrix_prism_cache.py + web-bundle-matrix.sh."""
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
    for name in ("web-bundle-matrix.sh", "web_bundle_matrix_prism_cache.py"):
        shutil.copy2(CI_DIR / name, repo / "scripts" / "ci" / name)
    _write_exec(
        repo / "scripts" / "ci" / "web_bundle_typecheck.py",
        '#!/usr/bin/env python3\nimport os\nopen(os.environ["CALLS"], "a").write("job:typecheck\\n")\n',
    )

    (repo / "webviews" / "src").mkdir(parents=True, exist_ok=True)
    (repo / "webviews" / "package.json").write_text('{"name":"w"}\n', encoding="utf-8")
    (repo / "webviews" / "bun.lock").write_text("{}\n", encoding="utf-8")
    (repo / "webviews" / "src" / "app.ts").write_text("export const v = 1;\n", encoding="utf-8")
    (repo / "Native" / "OptChat" / "optchat-chief" / "inspector").mkdir(parents=True, exist_ok=True)
    (repo / "Native" / "OptChat" / "optchat-chief" / "inspector" / "index.html").write_text("<h1>v1</h1>\n", encoding="utf-8")

    _write_exec(
        repo / "webviews" / "node_modules" / ".bin" / "vp",
        '#!/usr/bin/env bash\necho "job:lint-redeclare" >> "$CALLS"\n',
    )
    _write_exec(
        repo / "scripts" / "cmux-next" / "sync-app-runtime.sh",
        '#!/usr/bin/env bash\necho "job:store-packages" >> "$CALLS"\n',
    )
    _write_exec(
        repo / "scripts" / "cmux-next" / "build-optchat-inspector-web.sh",
        '#!/usr/bin/env bash\necho "job:inspector" >> "$CALLS"\nif [ "${FAIL_INSPECTOR:-0}" = 1 ]; then echo "src/optchat.ts:1: error: boom"; exit 1; fi\n',
    )
    for script, job in (
        ("scripts/cmux-next/build-agent-pane-web.sh", "bundle:agent-pane"),
        ("scripts/cmux-next/build-pages-web.sh", "bundle:pages"),
        ("scripts/build-webviews-app.sh", "bundle:webviews-app"),
        ("scripts/cmux-next/build-agent-activity-web.sh", "bundle:agent-activity"),
    ):
        _write_exec(
            repo / script,
            f"""#!/usr/bin/env bash
echo "job:{job}" >> "$CALLS"
while [ $# -gt 0 ]; do
  if [ "$1" = "--out" ]; then
    mkdir -p "$2"
    echo "ok" > "$2/built.txt"
    shift
  fi
  shift
done
""",
        )

    bin_dir = repo / "bin"
    _write_exec(
        bin_dir / "bun",
        """#!/usr/bin/env bash
if [ "$1" = "--version" ]; then echo "${FAKE_BUN_VER:-1.4.4}"; exit 0; fi
echo "prelude:bun:$*" >> "$CALLS"
exit 0
""",
    )
    _write_exec(
        bin_dir / "node",
        """#!/usr/bin/env bash
if [ "$1" = "--version" ]; then echo "v24.11.1"; exit 0; fi
echo "job:router-security" >> "$CALLS"
exit 0
""",
    )

    (repo / ".gitignore").write_text("webviews/node_modules/\n", encoding="utf-8")
    _git(repo, "init", "-q")
    _git(repo, "add", "-A")
    _git(repo, "commit", "-q", "-m", "initial")
    return repo


class WebBundleMatrixPrismCacheTests(unittest.TestCase):
    def _run_matrix(self, repo: Path, calls: Path, args: list[str], extra_env: dict[str, str]) -> subprocess.CompletedProcess[str]:
        env = {
            **os.environ,
            "PATH": f"{repo / 'bin'}:{os.environ.get('PATH', '')}",
            "CALLS": str(calls),
            "CMUX_WEB_MATRIX_NICE": "0",
            "GIT_CONFIG_GLOBAL": os.devnull,
            "GIT_CONFIG_NOSYSTEM": "1",
        }
        for k in ("CMUX_PRISMD_DISABLE", "CMUX_PRISM_DAEMON", "CMUX_WEB_MATRIX_NO_PRISM_CACHE", "PRISM_DAEMON_SOCKET", "CMUX_WEB_MATRIX_KEEP_OUT"):
            env.pop(k, None)
        env.update(extra_env)
        return subprocess.run(
            ["bash", "scripts/ci/web-bundle-matrix.sh", "--jobs", "3", *args],
            cwd=str(repo),
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )

    def test_all9_cold_warm_cross_commit_partial_invalidation_out_safety_and_fail_closed(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            repo = _setup_repo(base / "repo")
            srv = _FakePrismd(base / "prismd.sock")
            self.addCleanup(srv.close)

            # 1. Cold standalone run (no --out): runs prelude + all 9 jobs and records 9/9 with 7d TTL.
            c1 = base / "c1.log"
            r1 = self._run_matrix(repo, c1, [], {"PRISM_DAEMON_SOCKET": str(srv.sock_path)})
            self.assertEqual(r1.returncode, 0, r1.stdout + r1.stderr)
            c1_lines = c1.read_text().splitlines()
            self.assertTrue(any(l.startswith("prelude:bun:") for l in c1_lines))
            self.assertEqual(len([l for l in c1_lines if l.startswith("job:")]), 9)
            self.assertEqual(len(srv.has_calls), 1)
            self.assertEqual(len(srv.put_calls), 9)
            for _k, hdrs in srv.put_calls:
                self.assertEqual(hdrs.get("x-prism-ttl-seconds"), "604800")

            # 2. Warm standalone run: 9/9 hit via 1-RTT POST /v1/ac/has -> ZERO prelude & ZERO job calls!
            c2 = base / "c2.log"
            r2 = self._run_matrix(repo, c2, [], {"PRISM_DAEMON_SOCKET": str(srv.sock_path)})
            self.assertEqual(r2.returncode, 0, r2.stdout + r2.stderr)
            self.assertFalse(c2.exists(), f"warm 9/9 hit must skip prelude and all jobs, got {c2.read_text() if c2.exists() else ''}")
            self.assertIn("9 cached via prismd", r2.stdout)

            # 3. Cross-commit survival: commit unrelated doc outside webviews -> STILL 9/9 hit!
            (repo / "docs").mkdir(exist_ok=True)
            (repo / "docs" / "note.md").write_text("hi\n", encoding="utf-8")
            _git(repo, "add", "-A")
            _git(repo, "commit", "-q", "-m", "unrelated docs")
            c3 = base / "c3.log"
            r3 = self._run_matrix(repo, c3, [], {"PRISM_DAEMON_SOCKET": str(srv.sock_path)})
            self.assertEqual(r3.returncode, 0, r3.stdout + r3.stderr)
            self.assertFalse(c3.exists(), "unrelated commit must still hit 9/9")

            # 4. Scoped invalidation: edit inspector/index.html -> ONLY inspector re-runs (8/9 cached)!
            (repo / "Native" / "OptChat" / "optchat-chief" / "inspector" / "index.html").write_text("<h1>v2</h1>\n", encoding="utf-8")
            _git(repo, "add", "-A")
            _git(repo, "commit", "-q", "-m", "edit inspector html")
            c4 = base / "c4.log"
            r4 = self._run_matrix(repo, c4, [], {"PRISM_DAEMON_SOCKET": str(srv.sock_path)})
            self.assertEqual(r4.returncode, 0, r4.stdout + r4.stderr)
            ran4 = [l for l in c4.read_text().splitlines() if l.startswith("job:")]
            self.assertEqual(ran4, ["job:inspector"])
            self.assertIn("8 cached via prismd", r4.stdout)

            # 5. Output safety: explicit --out DIR must ALWAYS run bundle:* + store-packages (while reusing 4 pure checks)!
            explicit_out = base / "explicit-out"
            c5 = base / "c5.log"
            r5 = self._run_matrix(repo, c5, ["--out", str(explicit_out)], {"PRISM_DAEMON_SOCKET": str(srv.sock_path)})
            self.assertEqual(r5.returncode, 0, r5.stdout + r5.stderr)
            ran5 = sorted(l for l in c5.read_text().splitlines() if l.startswith("job:"))
            self.assertEqual(
                ran5,
                [
                    "job:bundle:agent-activity",
                    "job:bundle:agent-pane",
                    "job:bundle:pages",
                    "job:bundle:webviews-app",
                    "job:store-packages",
                ],
            )
            self.assertTrue((explicit_out / "bundles" / "agent-pane" / "built.txt").is_file())

            # 6. Source edit invalidates all 9 jobs; failing inspector is NOT recorded while passing siblings ARE.
            (repo / "webviews" / "src" / "app.ts").write_text("export const v = 2;\n", encoding="utf-8")
            _git(repo, "add", "-A")
            _git(repo, "commit", "-q", "-m", "edit webviews src")
            c6 = base / "c6.log"
            r6 = self._run_matrix(
                repo,
                c6,
                ["--skip", "bundle:agent-pane", "--skip", "bundle:pages", "--skip", "bundle:webviews-app", "--skip", "bundle:agent-activity", "--skip", "store-packages", "--skip", "typecheck"],
                {"PRISM_DAEMON_SOCKET": str(srv.sock_path), "FAIL_INSPECTOR": "1"},
            )
            self.assertEqual(r6.returncode, 1)
            # Re-run without FAIL_INSPECTOR: inspector MUST still run (was never cached on failure)!
            c7 = base / "c7.log"
            r7 = self._run_matrix(
                repo,
                c7,
                ["--skip", "bundle:agent-pane", "--skip", "bundle:pages", "--skip", "bundle:webviews-app", "--skip", "bundle:agent-activity", "--skip", "store-packages", "--skip", "typecheck"],
                {"PRISM_DAEMON_SOCKET": str(srv.sock_path)},
            )
            self.assertEqual(r7.returncode, 0, r7.stdout + r7.stderr)
            self.assertIn("job:inspector", c7.read_text().splitlines())

            # 7. Dirty tree, Rule #0, --no-prism-cache, env opt-outs, non-semver bun, and HTTP 500 fail-open.
            (repo / "webviews" / "dirty.txt").write_text("x\n", encoding="utf-8")
            c_dirty = base / "c_dirty.log"
            self.assertEqual(self._run_matrix(repo, c_dirty, ["--skip", "bundle:agent-pane", "--skip", "bundle:pages", "--skip", "bundle:webviews-app", "--skip", "bundle:agent-activity", "--skip", "store-packages", "--skip", "typecheck", "--skip", "lint-redeclare", "--skip", "router-security"], {"PRISM_DAEMON_SOCKET": str(srv.sock_path)}).returncode, 0)
            self.assertIn("job:inspector", c_dirty.read_text().splitlines())
            (repo / "webviews" / "dirty.txt").unlink()

            only_inspector = ["--skip", "bundle:agent-pane", "--skip", "bundle:pages", "--skip", "bundle:webviews-app", "--skip", "bundle:agent-activity", "--skip", "store-packages", "--skip", "typecheck", "--skip", "lint-redeclare", "--skip", "router-security"]
            for tag, extra_args, opt_env in (
                ("flag", ["--no-prism-cache"], {"PRISM_DAEMON_SOCKET": str(srv.sock_path)}),
                ("rule0", [], {"PRISM_DAEMON_SOCKET": ""}),
                ("disable", [], {"PRISM_DAEMON_SOCKET": str(srv.sock_path), "CMUX_PRISMD_DISABLE": "1"}),
                ("optout", [], {"PRISM_DAEMON_SOCKET": str(srv.sock_path), "CMUX_WEB_MATRIX_NO_PRISM_CACHE": "1"}),
                ("nonsemver", [], {"PRISM_DAEMON_SOCKET": str(srv.sock_path), "FAKE_BUN_VER": "stub"}),
            ):
                co = base / f"c_{tag}.log"
                ro = self._run_matrix(repo, co, [*only_inspector, *extra_args], opt_env)
                self.assertEqual(ro.returncode, 0, ro.stdout + ro.stderr)
                self.assertIn("job:inspector", co.read_text().splitlines(), f"{tag} must bypass cache")

            bad_srv = _FakePrismd(base / "bad.sock", fail_status=500)
            self.addCleanup(bad_srv.close)
            c_bad = base / "c_bad.log"
            self.assertEqual(self._run_matrix(repo, c_bad, only_inspector, {"PRISM_DAEMON_SOCKET": str(bad_srv.sock_path)}).returncode, 0)
            self.assertIn("job:inspector", c_bad.read_text().splitlines())


if __name__ == "__main__":
    unittest.main()
