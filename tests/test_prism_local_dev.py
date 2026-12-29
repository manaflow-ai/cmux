#!/usr/bin/env python3
"""Unit tests for local macOS Prism dev setup, Rule #0 socket wiring, and checkout fallback."""

from __future__ import annotations

from http.server import BaseHTTPRequestHandler, HTTPServer
import importlib.util
import io
import json
import os
import shlex
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import threading
import unittest
from unittest import mock

REPO_ROOT = Path(__file__).resolve().parents[1]
PRISM_ENV_SH = REPO_ROOT / "scripts/lib/prism-local-env.sh"
SETUP_SH = REPO_ROOT / "scripts/dev/prism-local-setup.sh"
VERIFY_LOCAL_PY = REPO_ROOT / "scripts/verify-local.py"
RUN_CI_GUARDS_PY = REPO_ROOT / "scripts/ci/run_ci_guards.py"


class _FakePrismd:
    def __init__(self, sock_path: str, *, support_ac_has: bool = True) -> None:
        self.sock_path = sock_path
        self.support_ac_has = support_ac_has
        self.ac_store: dict[str, bytes] = {}
        self.requests: list[tuple[str, str]] = []
        self._stop = threading.Event()
        self._sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self._sock.bind(sock_path)
        os.chmod(sock_path, 0o600)
        self._sock.listen(16)
        self._sock.settimeout(0.1)
        self._thread = threading.Thread(target=self._serve, daemon=True)
        self._thread.start()

    def _read_request(self, conn: socket.socket) -> tuple[str, str, bytes] | None:
        buf = b""
        while b"\r\n\r\n" not in buf:
            chunk = conn.recv(4096)
            if not chunk:
                break
            buf += chunk
        if b"\r\n\r\n" not in buf:
            return None
        head_bytes, body = buf.split(b"\r\n\r\n", 1)
        lines = head_bytes.decode("utf-8", errors="replace").split("\r\n")
        if not lines:
            return None
        first = lines[0].split()
        if len(first) < 2:
            return None
        method, path = first[0], first[1]
        content_len = 0
        for line in lines[1:]:
            if ":" in line:
                k, v = line.split(":", 1)
                if k.strip().lower() == "content-length":
                    try:
                        content_len = int(v.strip())
                    except ValueError:
                        content_len = 0
        while len(body) < content_len:
            chunk = conn.recv(4096)
            if not chunk:
                break
            body += chunk
        return method, path, body[:content_len]

    def _serve(self) -> None:
        while not self._stop.is_set():
            try:
                conn, _ = self._sock.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            with conn:
                conn.settimeout(2.0)
                try:
                    parsed = self._read_request(conn)
                except OSError:
                    continue
                if parsed is None:
                    continue
                method, raw_path, req_body = parsed
                path = raw_path.split("?", 1)[0]
                self.requests.append((method, path))
                if (method, path) == ("GET", "/health"):
                    body = b'{"ok":true}'
                    status = "200 OK"
                elif (method, path) == ("GET", "/v1/stats"):
                    body = b'{"ac_hits":3,"tree_key_hits":11}'
                    status = "200 OK"
                elif (method, path) == ("POST", "/v1/gc"):
                    body = b'{"reclaimed_bytes":512}'
                    status = "200 OK"
                elif (method, path) == ("POST", "/v1/ac/has"):
                    if not self.support_ac_has:
                        body = b'{"error":"not found"}'
                        status = "404 Not Found"
                    else:
                        req_json = json.loads(req_body.decode("utf-8"))
                        keys = req_json.get("keys") or []
                        present = [k for k in keys if f"/v1/ac/{k}" in self.ac_store]
                        missing = [k for k in keys if f"/v1/ac/{k}" not in self.ac_store]
                        body = json.dumps({"present": present, "missing": missing}).encode("utf-8")
                        status = "200 OK"
                elif path.startswith("/v1/ac/"):
                    if method == "PUT":
                        self.ac_store[path] = req_body
                        body = b'{"ok":true}'
                        status = "201 Created"
                    elif method == "GET":
                        if path in self.ac_store:
                            body = self.ac_store[path]
                            status = "200 OK"
                        else:
                            body = b'{"error":"miss"}'
                            status = "404 Not Found"
                    else:
                        body = b'{"error":"method not allowed"}'
                        status = "405 Method Not Allowed"
                else:
                    body = b'{"error":"not found"}'
                    status = "404 Not Found"
                resp = (
                    f"HTTP/1.1 {status}\r\n"
                    "Content-Type: application/json\r\n"
                    f"Content-Length: {len(body)}\r\n"
                    "Connection: close\r\n\r\n"
                ).encode("utf-8") + body
                conn.sendall(resp)

    def close(self) -> None:
        self._stop.set()
        self._sock.close()
        self._thread.join(timeout=2.0)


class TestPrismLocalEnvShell(unittest.TestCase):
    def _run_env_helper(self, script: str, extra_env: dict[str, str], *, unset_sock: bool = True) -> subprocess.CompletedProcess[str]:
        env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "HOME": "/tmp"}
        env.update(extra_env)
        if unset_sock and "PRISM_DAEMON_SOCKET" not in extra_env:
            env.pop("PRISM_DAEMON_SOCKET", None)
        return subprocess.run(
            ["bash", "-c", f'set -euo pipefail; source "{PRISM_ENV_SH}"; {script}'],
            env=env,
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )

    def test_detect_and_export_honors_rule_zero_yield_if_set(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            sock = os.path.join(tmp, "prismd.sock")
            srv = _FakePrismd(sock)
            try:
                cmd = f'cmux_prism_export_daemon_socket "{sock}"; printf "%s|%s" "${{PRISM_DAEMON_SOCKET+SET}}" "${{PRISM_DAEMON_SOCKET:-}}"'
                # Unset + live socket -> exports socket
                r1 = self._run_env_helper(cmd, {})
                self.assertEqual(r1.returncode, 0, r1.stderr)
                self.assertEqual(r1.stdout, f"SET|{sock}")

                # Explicit empty "" -> yields (stays set & empty)
                r2 = self._run_env_helper(cmd, {"PRISM_DAEMON_SOCKET": ""}, unset_sock=False)
                self.assertEqual(r2.returncode, 0, r2.stderr)
                self.assertEqual(r2.stdout, "SET|")

                # Explicit override -> yields
                r3 = self._run_env_helper(cmd, {"PRISM_DAEMON_SOCKET": "/explicit/p.sock"}, unset_sock=False)
                self.assertEqual(r3.returncode, 0, r3.stderr)
                self.assertEqual(r3.stdout, "SET|/explicit/p.sock")

                # Kill switches suppress auto-export
                r4 = self._run_env_helper(cmd, {"CMUX_PRISMD_DISABLE": "1"})
                self.assertEqual(r4.stdout, "|")
                r5 = self._run_env_helper(cmd, {"CMUX_PRISM_DAEMON": "off"})
                self.assertEqual(r5.stdout, "|")
            finally:
                srv.close()

            # Missing/stale socket -> graceful no-op
            r6 = self._run_env_helper(cmd, {})
            self.assertEqual(r6.returncode, 0, r6.stderr)
            self.assertEqual(r6.stdout, "|")

    def test_git_checkout_fast_path_and_plain_git_fallback(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            root = Path(tmp)
            repo = root / "repo"
            repo.mkdir()
            subprocess.run(["git", "init", "-q", str(repo)], check=True, timeout=10)
            (repo / "hello.txt").write_text("hi\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(repo), "add", "."], check=True, timeout=10)
            subprocess.run(
                ["git", "-C", str(repo), "-c", "user.name=test", "-c", "user.email=t@example.com", "commit", "-q", "-m", "init"],
                check=True,
                timeout=10,
            )
            sha = subprocess.check_output(["git", "-C", str(repo), "rev-parse", "HEAD"], text=True, timeout=10).strip()

            store = root / "store"
            (store / "trees-by-commit").mkdir(parents=True)
            (store / "trees-by-commit" / sha).write_text("a" * 64 + "\n", encoding="utf-8")

            fake_bin = root / "bin"
            fake_bin.mkdir()
            log_file = root / "prism-bench.log"
            fake_bench = fake_bin / "prism-bench"
            fake_bench.write_text(
                "#!/bin/sh\n"
                f'echo "SOCK=${{PRISM_DAEMON_SOCKET:-}} ARGS=$*" >> "{log_file}"\n'
                'if [ "$1" = "git-pack" ]; then echo pack > "$4"; exit 0; fi\n'
                'if [ "$1" = "git-checkout" ]; then\n'
                '  if [ "${FAIL_FAST_PATH:-0}" = "1" ]; then exit 1; fi\n'
                '  mkdir -p "$6" && echo fast > "$6/fast-marker"\n'
                "  exit 0\n"
                "fi\n"
                "exit 1\n",
                encoding="utf-8",
            )
            os.chmod(fake_bench, 0o755)

            sock = os.path.join(tmp, "prismd.sock")
            srv = _FakePrismd(sock)
            try:
                dest_fast = root / "wt-fast"
                r_fast = self._run_env_helper(
                    f'cmux_prism_git_checkout --repo "{repo}" --commit "{sha}" --dest "{dest_fast}" --store "{store}"',
                    {
                        "PATH": f"{fake_bin}:{os.environ.get('PATH', '/usr/bin:/bin')}",
                        "CMUX_PRISMD_SOCKET": sock,
                    },
                )
                self.assertEqual(r_fast.returncode, 0, r_fast.stderr)
                self.assertTrue((dest_fast / "fast-marker").is_file())
                log_text = log_file.read_text(encoding="utf-8")
                self.assertIn(f"SOCK={sock}", log_text)
                self.assertIn("git-checkout", log_text)

                # Failing fast path gracefully falls back to plain git worktree
                dest_fb = root / "wt-fallback"
                r_fb = self._run_env_helper(
                    f'cmux_prism_git_checkout --repo "{repo}" --commit "{sha}" --dest "{dest_fb}" --store "{store}"',
                    {
                        "PATH": f"{fake_bin}:{os.environ.get('PATH', '/usr/bin:/bin')}",
                        "CMUX_PRISMD_SOCKET": sock,
                        "FAIL_FAST_PATH": "1",
                    },
                )
                self.assertEqual(r_fb.returncode, 0, r_fb.stderr)
                self.assertEqual((dest_fb / "hello.txt").read_text(encoding="utf-8"), "hi\n")
                self.assertFalse((dest_fb / "fast-marker").exists())

                # Explicit --no-prism skips fast path cleanly
                dest_no = root / "wt-noprism"
                r_no = self._run_env_helper(
                    f'cmux_prism_git_checkout --repo "{repo}" --commit "{sha}" --dest "{dest_no}" --store "{store}" --no-prism',
                    {"PATH": f"{fake_bin}:{os.environ.get('PATH', '/usr/bin:/bin')}"},
                )
                self.assertEqual(r_no.returncode, 0, r_no.stderr)
                self.assertEqual((dest_no / "hello.txt").read_text(encoding="utf-8"), "hi\n")
            finally:
                srv.close()


class TestPrismLocalSetupAndVerifyLocal(unittest.TestCase):
    def test_setup_dry_run_status_and_gc(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            dry = subprocess.run(
                [
                    "bash",
                    str(SETUP_SH),
                    "install",
                    "--dry-run",
                    "--bin-dir",
                    f"{tmp}/bin",
                    "--store",
                    f"{tmp}/store",
                    "--socket",
                    f"{tmp}/prismd.sock",
                    "--ac-cache-dir",
                    f"{tmp}/ac",
                    "--log-dir",
                    f"{tmp}/logs",
                    "--env-dropin",
                    f"{tmp}/env.sh",
                    "--plist",
                    f"{tmp}/com.cmuxterm.hq.prismd.plist",
                ],
                capture_output=True,
                text=True,
                timeout=10,
                check=False,
            )
            self.assertEqual(dry.returncode, 0, dry.stderr)
            self.assertIn("com.cmuxterm.hq.prismd", dry.stdout)
            self.assertIn("PRISM_DAEMON_SOCKET", dry.stdout)

            sock = os.path.join(tmp, "prismd.sock")
            srv = _FakePrismd(sock)
            try:
                st = subprocess.run(
                    ["bash", str(SETUP_SH), "status", "--socket", sock],
                    capture_output=True,
                    text=True,
                    timeout=10,
                    check=True,
                )
                parsed = json.loads(st.stdout)
                self.assertTrue(parsed["health"]["ok"])
                self.assertEqual(parsed["stats"]["ac_hits"], 3)

                gc = subprocess.run(
                    ["bash", str(SETUP_SH), "gc", "--socket", sock],
                    capture_output=True,
                    text=True,
                    timeout=10,
                    check=True,
                )
                self.assertEqual(json.loads(gc.stdout)["reclaimed_bytes"], 512)
            finally:
                srv.close()

    def test_setup_auto_discovers_readonly_upstream_and_never_embeds_token(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            root = Path(tmp)
            cfg_dir = root / "prism-cfg"
            cfg_dir.mkdir()
            (cfg_dir / "routes.env").write_text(
                "export PRISM_REMOTE_URL=https://prism-blobs.debussy.workers.dev\n",
                encoding="utf-8",
            )
            tok = cfg_dir / "r2-token"
            secret = "readonly-upstream-secret-token-abcdef123456"
            tok.write_text(secret + "\n", encoding="utf-8")
            os.chmod(tok, 0o600)

            dry = subprocess.run(
                [
                    "bash",
                    str(SETUP_SH),
                    "install",
                    "--dry-run",
                    "--bin-dir",
                    f"{tmp}/bin",
                    "--store",
                    f"{tmp}/store",
                    "--socket",
                    f"{tmp}/prismd.sock",
                    "--ac-cache-dir",
                    f"{tmp}/ac",
                    "--log-dir",
                    f"{tmp}/logs",
                    "--env-dropin",
                    f"{tmp}/env.sh",
                    "--plist",
                    f"{tmp}/com.cmuxterm.hq.prismd.plist",
                    "--prism-config-dir",
                    str(cfg_dir),
                ],
                capture_output=True,
                text=True,
                timeout=10,
                check=False,
            )
            self.assertEqual(dry.returncode, 0, dry.stderr)
            self.assertIn("--remote", dry.stdout)
            self.assertIn("--ac-upstream-url", dry.stdout)
            self.assertIn("https://prism-blobs.debussy.workers.dev", dry.stdout)
            self.assertIn("--ac-read-only", dry.stdout)
            self.assertIn(str(tok), dry.stdout)
            self.assertIn("PRISM_REMOTE_TOKEN_FILE", dry.stdout)
            self.assertNotIn(secret, dry.stdout)

            # --local-only suppresses auto-discovery cleanly
            dry_local = subprocess.run(
                [
                    "bash",
                    str(SETUP_SH),
                    "install",
                    "--dry-run",
                    "--local-only",
                    "--bin-dir",
                    f"{tmp}/bin",
                    "--store",
                    f"{tmp}/store",
                    "--socket",
                    f"{tmp}/prismd.sock",
                    "--ac-cache-dir",
                    f"{tmp}/ac",
                    "--log-dir",
                    f"{tmp}/logs",
                    "--env-dropin",
                    f"{tmp}/env.sh",
                    "--plist",
                    f"{tmp}/com.cmuxterm.hq.prismd.plist",
                    "--prism-config-dir",
                    str(cfg_dir),
                ],
                capture_output=True,
                text=True,
                timeout=10,
                check=False,
            )
            self.assertEqual(dry_local.returncode, 0, dry_local.stderr)
            self.assertNotIn("--ac-upstream-url", dry_local.stdout)

            # Insecure 0644 token is ignored by auto-discovery
            os.chmod(tok, 0o644)
            dry_bad = subprocess.run(
                [
                    "bash",
                    str(SETUP_SH),
                    "install",
                    "--dry-run",
                    "--bin-dir",
                    f"{tmp}/bin",
                    "--store",
                    f"{tmp}/store",
                    "--socket",
                    f"{tmp}/prismd.sock",
                    "--ac-cache-dir",
                    f"{tmp}/ac",
                    "--log-dir",
                    f"{tmp}/logs",
                    "--env-dropin",
                    f"{tmp}/env.sh",
                    "--plist",
                    f"{tmp}/com.cmuxterm.hq.prismd.plist",
                    "--prism-config-dir",
                    str(cfg_dir),
                ],
                capture_output=True,
                text=True,
                timeout=10,
                check=False,
            )
            self.assertEqual(dry_bad.returncode, 0, dry_bad.stderr)
            self.assertNotIn("--ac-upstream-url", dry_bad.stdout)


    def test_verify_local_prism_daemon_env_honors_rule_zero(self) -> None:
        sys.path.insert(0, str(REPO_ROOT / "scripts"))
        spec = importlib.util.spec_from_file_location("verify_local_mod", VERIFY_LOCAL_PY)
        assert spec and spec.loader
        mod = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = mod
        spec.loader.exec_module(mod)

        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            sock = os.path.join(tmp, "prismd.sock")
            srv = _FakePrismd(sock)
            try:
                env_auto = mod._prism_daemon_env({"PATH": "/usr/bin"}, candidates=(sock,))
                assert env_auto is not None
                self.assertEqual(env_auto["PRISM_DAEMON_SOCKET"], sock)

                # Rule #0: explicit PRISM_DAEMON_SOCKET (even "") yields -> returns None
                self.assertIsNone(mod._prism_daemon_env({"PRISM_DAEMON_SOCKET": ""}, candidates=(sock,)))
                self.assertIsNone(mod._prism_daemon_env({"PRISM_DAEMON_SOCKET": "/x"}, candidates=(sock,)))
                self.assertIsNone(mod._prism_daemon_env({"CMUX_PRISMD_DISABLE": "1"}, candidates=(sock,)))
                self.assertIsNone(mod._prism_daemon_env({"CMUX_PRISM_DAEMON": "off"}, candidates=(sock,)))
            finally:
                srv.close()

            # Dead socket -> returns None
            self.assertIsNone(mod._prism_daemon_env({"PATH": "/usr/bin"}, candidates=(sock,)))

    def test_git_checkout_registered_branch_hydration_and_rollback(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            root = Path(tmp)
            repo = root / "repo"
            repo.mkdir()
            subprocess.run(["git", "init", "-q", str(repo)], check=True, timeout=10)
            (repo / "app.txt").write_text("v1\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(repo), "add", "."], check=True, timeout=10)
            subprocess.run(
                ["git", "-C", str(repo), "-c", "user.name=test", "-c", "user.email=t@example.com", "commit", "-q", "-m", "init"],
                check=True,
                timeout=10,
            )
            sha = subprocess.check_output(["git", "-C", str(repo), "rev-parse", "HEAD"], text=True, timeout=10).strip()

            store = root / "store"
            (store / "trees-by-commit").mkdir(parents=True)
            (store / "trees-by-commit" / sha).write_text("b" * 64 + "\n", encoding="utf-8")

            fake_bin = root / "bin"
            fake_bin.mkdir()
            fake_bench = fake_bin / "prism-bench"
            fake_bench.write_text(
                "#!/bin/sh\n"
                'if [ "$1" = "materialize" ]; then\n'
                '  if [ "${FAIL_FAST_PATH:-0}" = "1" ]; then exit 1; fi\n'
                f'  git clone -q "{repo}" "$4" && rm -rf "$4/.git"\n'
                "  exit 0\n"
                "fi\n"
                "exit 1\n",
                encoding="utf-8",
            )
            os.chmod(fake_bench, 0o755)

            env = {
                "PATH": f"{fake_bin}:{os.environ.get('PATH', '/usr/bin:/bin')}",
                "HOME": "/tmp",
            }
            dest_br = root / "wt-branch"
            proc = subprocess.run(
                [
                    "bash",
                    "-c",
                    f'set -euo pipefail; source "{PRISM_ENV_SH}"; '
                    f'cmux_prism_git_checkout --repo "{repo}" --commit "{sha}" --dest "{dest_br}" '
                    f'--branch "feat/prism-hydrated" --no-track --store "{store}"',
                ],
                env=env,
                capture_output=True,
                text=True,
                timeout=15,
                check=False,
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertEqual((dest_br / "app.txt").read_text(encoding="utf-8"), "v1\n")
            cur_branch = subprocess.check_output(
                ["git", "-C", str(dest_br), "rev-parse", "--abbrev-ref", "HEAD"],
                text=True,
                timeout=10,
            ).strip()
            self.assertEqual(cur_branch, "feat/prism-hydrated")
            status = subprocess.check_output(
                ["git", "-C", str(dest_br), "status", "--porcelain"],
                text=True,
                timeout=10,
            ).strip()
            self.assertEqual(status, "")

            # Failure during hydration rolls back and cleanly falls back to plain git worktree add -b
            dest_fb = root / "wt-branch-fb"
            env_fb = dict(env, FAIL_FAST_PATH="1")
            proc_fb = subprocess.run(
                [
                    "bash",
                    "-c",
                    f'set -euo pipefail; source "{PRISM_ENV_SH}"; '
                    f'cmux_prism_git_checkout --repo "{repo}" --commit "{sha}" --dest "{dest_fb}" '
                    f'--branch "feat/prism-fallback" --no-track --store "{store}"',
                ],
                env=env_fb,
                capture_output=True,
                text=True,
                timeout=15,
                check=False,
            )
            self.assertEqual(proc_fb.returncode, 0, proc_fb.stderr)
            self.assertEqual((dest_fb / "app.txt").read_text(encoding="utf-8"), "v1\n")
            cur_branch_fb = subprocess.check_output(
                ["git", "-C", str(dest_fb), "rev-parse", "--abbrev-ref", "HEAD"],
                text=True,
                timeout=10,
            ).strip()
            self.assertEqual(cur_branch_fb, "feat/prism-fallback")

    def test_verify_local_prism_ac_hit_invalidation_and_opt_out(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            root = Path(tmp)
            repo = root / "repo"
            (repo / "scripts").mkdir(parents=True)
            (repo / "tests").mkdir(parents=True)
            (repo / "cmux.xcodeproj").mkdir(parents=True)
            (repo / "scripts/lint-pbxproj-test-wiring.sh").write_text("// pbxproj\n", encoding="utf-8")

            counter_file = root / "exec-count.txt"
            fail_flag = root / "should-fail.flag"
            check_script = repo / "tests/test_ci_pbxproj_test_wiring.sh"
            check_script.write_text(
                "#!/bin/sh\n"
                f'echo x >> "{counter_file}"\n'
                f'if [ -f "{fail_flag}" ]; then echo "boom" >&2; exit 1; fi\n'
                'echo "lint ok"\n',
                encoding="utf-8",
            )
            os.chmod(check_script, 0o755)

            subprocess.run(["git", "init", "-q", str(repo)], check=True, timeout=10)
            subprocess.run(["git", "-C", str(repo), "add", "."], check=True, timeout=10)
            subprocess.run(
                ["git", "-C", str(repo), "-c", "user.name=test", "-c", "user.email=t@example.com", "commit", "-q", "-m", "init"],
                check=True,
                timeout=10,
            )

            sock = os.path.join(tmp, "prismd.sock")
            srv = _FakePrismd(sock)
            try:
                base_env = {
                    "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
                    "HOME": str(root),
                    "PRISM_DAEMON_SOCKET": sock,
                }
                cmd = [sys.executable, str(VERIFY_LOCAL_PY), "--repo", str(repo), "--only", "test-wiring", "--receipt", "-"]

                def _check(payload: dict) -> dict:
                    matches = [c for c in payload["evidence"]["executions"] if c["id"] == "test-wiring"]
                    self.assertEqual(len(matches), 1, payload["evidence"]["executions"])
                    return matches[0]

                # 1. Cold run: executes check and writes AC verdict
                r1 = subprocess.run(cmd, env=base_env, capture_output=True, text=True, timeout=15, check=False)
                self.assertEqual(r1.returncode, 0, r1.stderr)
                c1 = _check(json.loads(r1.stdout))
                self.assertEqual(c1["status"], "passed")
                self.assertNotEqual(c1.get("cache"), "prismd")
                self.assertEqual(len(counter_file.read_text(encoding="utf-8").splitlines()), 1)
                self.assertEqual(len(srv.ac_store), 1)

                # 2. Warm run on identical tree: instant prismd AC hit, check script NOT re-executed
                r2 = subprocess.run(cmd, env=base_env, capture_output=True, text=True, timeout=15, check=False)
                self.assertEqual(r2.returncode, 0, r2.stderr)
                c2 = _check(json.loads(r2.stdout))
                self.assertEqual(c2["status"], "passed")
                self.assertEqual(c2.get("cache"), "prismd")
                self.assertEqual(len(counter_file.read_text(encoding="utf-8").splitlines()), 1)

                # 3. --no-prism-cache bypasses cache and re-executes
                r3 = subprocess.run(cmd + ["--no-prism-cache"], env=base_env, capture_output=True, text=True, timeout=15, check=False)
                self.assertEqual(r3.returncode, 0, r3.stderr)
                c3 = _check(json.loads(r3.stdout))
                self.assertNotEqual(c3.get("cache"), "prismd")
                self.assertEqual(len(counter_file.read_text(encoding="utf-8").splitlines()), 2)

                # 4. Dirty edit to a declared input invalidates cache key (zero false hits!)
                (repo / "scripts/lint-pbxproj-test-wiring.sh").write_text("// pbxproj changed\n", encoding="utf-8")
                r4 = subprocess.run(cmd, env=base_env, capture_output=True, text=True, timeout=15, check=False)
                self.assertEqual(r4.returncode, 0, r4.stderr)
                c4 = _check(json.loads(r4.stdout))
                self.assertNotEqual(c4.get("cache"), "prismd")
                self.assertEqual(len(counter_file.read_text(encoding="utf-8").splitlines()), 3)

                # 5. Failing check is NEVER cached
                (repo / "scripts/lint-pbxproj-test-wiring.sh").write_text("// pbxproj fail case\n", encoding="utf-8")
                fail_flag.write_text("1", encoding="utf-8")
                keys_before_fail = len(srv.ac_store)
                r5 = subprocess.run(cmd, env=base_env, capture_output=True, text=True, timeout=15, check=False)
                self.assertEqual(r5.returncode, 1)
                self.assertEqual(len(srv.ac_store), keys_before_fail)
                fail_flag.unlink()
                r6 = subprocess.run(cmd, env=base_env, capture_output=True, text=True, timeout=15, check=False)
                self.assertEqual(r6.returncode, 0, r6.stderr)
                c6 = _check(json.loads(r6.stdout))
                self.assertNotEqual(c6.get("cache"), "prismd")
            finally:
                srv.close()


    def test_verify_local_key_is_cross_platform_ci_aligned_and_timeout_bounded(self) -> None:
        scripts_dir = str(REPO_ROOT / "scripts")
        if scripts_dir not in sys.path:
            sys.path.insert(0, scripts_dir)
        spec = importlib.util.spec_from_file_location("verify_local_mod_w4", VERIFY_LOCAL_PY)
        assert spec and spec.loader
        mod = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = mod
        spec.loader.exec_module(mod)

        self.assertEqual(mod._prism_ac_timeout_s({}), 2.0)
        self.assertEqual(mod._prism_ac_timeout_s({"CMUX_VERIFY_PRISM_TIMEOUT_S": "0.01"}), 0.1)
        self.assertEqual(mod._prism_ac_timeout_s({"CMUX_VERIFY_PRISM_TIMEOUT_S": "99"}), 5.0)
        self.assertEqual(mod._prism_ac_timeout_s({"CMUX_VERIFY_PRISM_TIMEOUT_S": "bad"}), 2.0)

        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            repo = Path(tmp)
            script = repo / "scripts/lint-xcstrings.py"
            script.parent.mkdir(parents=True)
            script.write_text("#!/usr/bin/env python3\nprint('ok')\n", encoding="utf-8")
            item = ("xcstrings", "static_analysis", "XCStrings structure", ["python3", "scripts/lint-xcstrings.py"])
            before = {"tree": "1" * 40}
            root_commit = "2" * 40

            with mock.patch.object(mod.platform, "system", return_value="Linux"), \
                 mock.patch.object(mod.platform, "machine", return_value="x86_64"):
                k_linux = mod._prism_verify_cache_key(repo, item, before, "2" * 40, [])
            with mock.patch.object(mod.platform, "system", return_value="Darwin"), \
                 mock.patch.object(mod.platform, "machine", return_value="arm64"):
                k_macos = mod._prism_verify_cache_key(repo, item, before, "9" * 40, [])
            self.assertIsNotNone(k_linux)
            self.assertEqual(k_linux, k_macos)

    def test_verify_local_shallow_clone_matches_full_clone_and_https_l2_fallback(self) -> None:
        secret = "tok-verify-https-l2-secret-never-leak-777"
        store: dict[str, bytes] = {}
        seen_ops: list[tuple[str, str, str]] = []

        class _MockBlobs(BaseHTTPRequestHandler):
            def log_message(self, fmt: str, *args: object) -> None:  # noqa: ARG002
                pass

            def _auth_ok(self) -> bool:
                if self.headers.get("Authorization") != f"Bearer {secret}":
                    self.send_response(401)
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return False
                return True

            def do_GET(self) -> None:  # noqa: N802
                seen_ops.append(("GET", self.path, self.headers.get("User-Agent", "")))
                if not self._auth_ok():
                    return
                if self.path in store:
                    data = store[self.path]
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("X-Prism-Cache", "HIT")
                    self.send_header("Content-Length", str(len(data)))
                    self.end_headers()
                    self.wfile.write(data)
                    return
                self.send_response(404)
                self.send_header("Content-Length", "0")
                self.end_headers()

            def do_PUT(self) -> None:  # noqa: N802
                seen_ops.append(("PUT", self.path, self.headers.get("User-Agent", "")))
                ln = int(self.headers.get("Content-Length", "0"))
                body = self.rfile.read(ln)
                if not self._auth_ok():
                    return
                store[self.path] = body
                self.send_response(201)
                self.send_header("Content-Length", "0")
                self.end_headers()

        srv = HTTPServer(("127.0.0.1", 0), _MockBlobs)
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        host, port = srv.server_address
        url = f"http://{host}:{port}"

        try:
            with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
                root = Path(tmp)
                full_repo = root / "full"
                (full_repo / "tests").mkdir(parents=True)
                (full_repo / "scripts").mkdir(exist_ok=True)
                (full_repo / "scripts/lint-pbxproj-test-wiring.sh").write_text("// v1\n", encoding="utf-8")
                counter = root / "count.txt"
                script = full_repo / "tests/test_ci_pbxproj_test_wiring.sh"
                script.write_text(f'#!/bin/sh\necho x >> "{counter}"\necho ok\n', encoding="utf-8")
                os.chmod(script, 0o755)

                subprocess.run(["git", "init", "-q", str(full_repo)], check=True, timeout=10)
                subprocess.run(["git", "-C", str(full_repo), "add", "."], check=True, timeout=10)
                subprocess.run(
                    ["git", "-C", str(full_repo), "-c", "user.name=t", "-c", "user.email=t@e", "commit", "-q", "-m", "c1"],
                    check=True,
                    timeout=10,
                )
                (full_repo / "scripts/lint-pbxproj-test-wiring.sh").write_text("// v2\n", encoding="utf-8")
                subprocess.run(["git", "-C", str(full_repo), "add", "."], check=True, timeout=10)
                subprocess.run(
                    ["git", "-C", str(full_repo), "-c", "user.name=t", "-c", "user.email=t@e", "commit", "-q", "-m", "c2"],
                    check=True,
                    timeout=10,
                )
                (full_repo / "scripts/lint-pbxproj-test-wiring.sh").write_text("// v3\n", encoding="utf-8")
                subprocess.run(["git", "-C", str(full_repo), "add", "."], check=True, timeout=10)
                subprocess.run(
                    ["git", "-C", str(full_repo), "-c", "user.name=t", "-c", "user.email=t@e", "commit", "-q", "-m", "c3"],
                    check=True,
                    timeout=10,
                )

                # Simulate CI's `fetch-depth: 2` shallow checkout: identical HEAD^{tree} OID
                # with a different root commit (`git rev-list --max-parents=0 HEAD`).
                shallow_repo = root / "shallow"
                (shallow_repo / "tests").mkdir(parents=True)
                (shallow_repo / "scripts").mkdir(exist_ok=True)
                (shallow_repo / "scripts/lint-pbxproj-test-wiring.sh").write_text("// v3\n", encoding="utf-8")
                shallow_script = shallow_repo / "tests/test_ci_pbxproj_test_wiring.sh"
                shallow_script.write_text(script.read_text(encoding="utf-8"), encoding="utf-8")
                os.chmod(shallow_script, 0o755)
                subprocess.run(["git", "init", "-q", str(shallow_repo)], check=True, timeout=10)
                subprocess.run(["git", "-C", str(shallow_repo), "add", "."], check=True, timeout=10)
                subprocess.run(
                    ["git", "-C", str(shallow_repo), "-c", "user.name=ci", "-c", "user.email=ci@e", "commit", "-q", "-m", "shallow"],
                    check=True,
                    timeout=10,
                )
                full_tree = subprocess.check_output(["git", "-C", str(full_repo), "rev-parse", "HEAD^{tree}"], text=True).strip()
                shallow_tree = subprocess.check_output(["git", "-C", str(shallow_repo), "rev-parse", "HEAD^{tree}"], text=True).strip()
                self.assertEqual(full_tree, shallow_tree)
                full_root = subprocess.check_output(["git", "-C", str(full_repo), "rev-list", "--max-parents=0", "HEAD"], text=True).strip()
                shallow_root = subprocess.check_output(["git", "-C", str(shallow_repo), "rev-list", "--max-parents=0", "HEAD"], text=True).strip()
                self.assertNotEqual(full_root, shallow_root)

                tok_file = root / "ac.token"
                tok_file.write_text(secret + "\n", encoding="utf-8")
                os.chmod(tok_file, 0o600)

                # 1. Shallow CI runner warms HTTPS L2 Action Cache (no local prismd socket)
                ci_env = {
                    "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
                    "HOME": str(root),
                    "PRISM_DAEMON_SOCKET": "",
                    "CI_PRISM_AC_URL": url,
                    "CI_PRISM_AC_TOKEN_FILE": str(tok_file),
                }
                r_ci = subprocess.run(
                    [sys.executable, str(VERIFY_LOCAL_PY), "--repo", str(shallow_repo), "--only", "test-wiring", "--receipt", "-"],
                    env=ci_env,
                    capture_output=True,
                    text=True,
                    timeout=15,
                    check=False,
                )
                self.assertEqual(r_ci.returncode, 0, r_ci.stderr)
                self.assertEqual(len(store), 1)
                self.assertEqual(len(counter.read_text(encoding="utf-8").splitlines()), 1)
                self.assertNotIn(secret, r_ci.stdout + r_ci.stderr)

                # 2. Full-history local dev Mac hits the EXACT SAME key via read-only HTTPS L2!
                mac_env = {
                    **ci_env,
                    "CI_PRISM_AC_READ_ONLY": "1",
                }
                r_mac = subprocess.run(
                    [sys.executable, str(VERIFY_LOCAL_PY), "--repo", str(full_repo), "--only", "test-wiring", "--receipt", "-"],
                    env=mac_env,
                    capture_output=True,
                    text=True,
                    timeout=15,
                    check=False,
                )
                self.assertEqual(r_mac.returncode, 0, r_mac.stderr)
                rec_mac = json.loads(r_mac.stdout)
                ex_mac = [e for e in rec_mac["evidence"]["executions"] if e["id"] == "test-wiring"][0]
                self.assertEqual(ex_mac.get("cache"), "prism-https", ex_mac)
                self.assertEqual(ex_mac.get("cache_header"), "HIT", ex_mac)
                # Script was NOT re-executed on full-history Mac!
                self.assertEqual(len(counter.read_text(encoding="utf-8").splitlines()), 1)
                # Read-only mode never sends PUT even on miss
                (full_repo / "scripts/lint-pbxproj-test-wiring.sh").write_text("// dirty\n", encoding="utf-8")
                puts_before = sum(1 for op in seen_ops if op[0] == "PUT")
                r_ro_miss = subprocess.run(
                    [sys.executable, str(VERIFY_LOCAL_PY), "--repo", str(full_repo), "--only", "test-wiring", "--receipt", "-"],
                    env=mac_env,
                    capture_output=True,
                    text=True,
                    timeout=15,
                    check=False,
                )
                self.assertEqual(r_ro_miss.returncode, 0, r_ro_miss.stderr)
                self.assertEqual(sum(1 for op in seen_ops if op[0] == "PUT"), puts_before)
                # Tailscale / plaintext remote URLs fail closed
                scripts_dir = str(REPO_ROOT / "scripts")
                if scripts_dir not in sys.path:
                    sys.path.insert(0, scripts_dir)
                spec = importlib.util.spec_from_file_location("verify_local_mod_https", VERIFY_LOCAL_PY)
                assert spec and spec.loader
                mod = importlib.util.module_from_spec(spec)
                spec.loader.exec_module(mod)
                for bad_url in ("http://example.com", "https://box.tail123.ts.net", "https://100.64.1.2", "https://u:p@host"):
                    self.assertIsNone(mod._prism_resolve_https_ac({"CI_PRISM_AC_URL": bad_url, "CI_PRISM_AC_TOKEN": secret}))
        finally:
            srv.shutdown()
            srv.server_close()

    def test_setup_probe_upstream_classifies_200_404_401_without_leaking_token(self) -> None:
        secret = "tok-cmux-probe-secret-never-leak-54321"

        def start_server(mode: str) -> tuple[HTTPServer, str]:
            class _H(BaseHTTPRequestHandler):
                def log_message(self, fmt: str, *args: object) -> None:  # noqa: ARG002
                    pass

                def do_POST(self) -> None:  # noqa: N802
                    ln = int(self.headers.get("Content-Length", "0"))
                    _ = self.rfile.read(ln)
                    if mode == "401" or self.headers.get("Authorization") != f"Bearer {secret}":
                        self.send_response(401)
                        self.send_header("Content-Length", "13")
                        self.end_headers()
                        self.wfile.write(b"unauthorized\n")
                        return
                    if mode == "404":
                        self.send_response(404)
                        self.send_header("Content-Length", "10")
                        self.end_headers()
                        self.wfile.write(b"not found\n")
                        return
                    body = b'{"present":[],"missing":[]}'
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("X-Prism-Cache", "MISS")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)

            srv = HTTPServer(("127.0.0.1", 0), _H)
            threading.Thread(target=srv.serve_forever, daemon=True).start()
            h, p = srv.server_address
            return srv, f"http://{h}:{p}"

        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            tok = Path(tmp) / "r2-token"
            tok.write_text(secret + "\n", encoding="utf-8")
            os.chmod(tok, 0o600)

            for mode, exp_rc, exp_status in (("200", 0, "ok"), ("404", 1, "unsupported_worker_404"), ("401", 1, "unauthorized_401")):
                srv, url = start_server(mode)
                try:
                    proc = subprocess.run(
                        [
                            "bash",
                            str(SETUP_SH),
                            "probe-upstream",
                            "--ac-upstream-url",
                            url,
                            "--ac-token-file",
                            str(tok),
                        ],
                        capture_output=True,
                        text=True,
                        timeout=10,
                        check=False,
                    )
                    self.assertEqual(proc.returncode, exp_rc, proc.stderr)
                    self.assertNotIn(secret, proc.stdout + proc.stderr)
                    rep = json.loads(proc.stdout)
                    self.assertEqual(rep["status"], exp_status)
                finally:
                    srv.shutdown()
                    srv.server_close()

    def test_install_post_doctor_has_no_argv_index_error(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            root = Path(tmp)
            bin_dir = root / "bin"
            bin_dir.mkdir()
            for tool in ("prismd", "prism-bench", "prism-attach", "prism-artifact"):
                p = bin_dir / tool
                p.write_text(f"#!/bin/sh\necho '{tool} 0.1.0 testsha'\n", encoding="utf-8")
                os.chmod(p, 0o755)
            launchctl = bin_dir / "launchctl"
            launchctl.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            os.chmod(launchctl, 0o755)

            cfg_dir = root / "cfg"
            cfg_dir.mkdir()
            (cfg_dir / "routes.env").write_text("export PRISM_REMOTE_URL=https://prism-blobs.debussy.workers.dev\n", encoding="utf-8")
            tok = cfg_dir / "r2-token"
            tok.write_text("test-dummy-token-value\n", encoding="utf-8")
            os.chmod(tok, 0o600)

            env = {
                "PATH": f"{bin_dir}:{os.environ.get('PATH', '/usr/bin:/bin')}",
                "HOME": str(root),
            }
            proc = subprocess.run(
                [
                    "bash",
                    str(SETUP_SH),
                    "install",
                    "--skip-download",
                    "--no-probe-upstream",
                    "--bin-dir",
                    str(bin_dir),
                    "--store",
                    str(root / "store"),
                    "--socket",
                    str(root / "prismd.sock"),
                    "--ac-cache-dir",
                    str(root / "ac"),
                    "--log-dir",
                    str(root / "logs"),
                    "--env-dropin",
                    str(root / "env.sh"),
                    "--plist",
                    str(root / "com.cmuxterm.hq.prismd.plist"),
                    "--prism-config-dir",
                    str(cfg_dir),
                ],
                env=env,
                capture_output=True,
                text=True,
                timeout=15,
                check=False,
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertNotIn("Traceback", proc.stderr)
            self.assertNotIn("IndexError", proc.stderr)
            json_start = proc.stdout.find("{")
            self.assertNotEqual(json_start, -1, proc.stdout)
            report = json.loads(proc.stdout[json_start:])
            self.assertEqual(report["upstream_ac"]["status"], "skipped")
            self.assertTrue(report["launch_agent"]["installed"])
            self.assertTrue(report["env_dropin"]["installed"])

    def test_cmux_worktree_prism_git_index_fast_path_and_fallback(self) -> None:
        wt_py = REPO_ROOT / "scripts" / "cmux_worktree.py"
        if not wt_py.is_file():
            self.skipTest("scripts/cmux_worktree.py not present")
        spec = importlib.util.spec_from_file_location("cmux_worktree_mod", wt_py)
        assert spec and spec.loader
        wt_mod = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = wt_mod
        spec.loader.exec_module(wt_mod)

        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            root = Path(tmp)
            repo = root / "repo"
            repo.mkdir()
            subprocess.run(["git", "init", "-q", str(repo)], check=True, timeout=10)
            (repo / "README.md").write_text("hello\n", encoding="utf-8")
            (repo / "dir").mkdir()
            (repo / "dir" / "run.sh").write_text("#!/bin/sh\necho hi\n", encoding="utf-8")
            os.chmod(repo / "dir" / "run.sh", 0o755)
            os.symlink("README.md", repo / "link.md")
            subprocess.run(["git", "-C", str(repo), "add", "."], check=True, timeout=10)
            subprocess.run(
                ["git", "-C", str(repo), "update-index", "--add", "--cacheinfo", f"160000,{'1'*40},vendor/sub"],
                check=True,
                timeout=10,
            )
            subprocess.run(
                ["git", "-C", str(repo), "-c", "user.name=test", "-c", "user.email=t@example.com", "commit", "-q", "-m", "init"],
                check=True,
                timeout=10,
            )
            sha = subprocess.check_output(["git", "-C", str(repo), "rev-parse", "HEAD"], text=True, timeout=10).strip()

            store = root / "store"
            store.mkdir()
            log_file = root / "bench.log"
            fake_bench = root / "fake-prism-bench"
            fake_bench.write_text(
                "#!/bin/sh\n"
                f'echo "$*" >> "{log_file}"\n'
                'if [ "$1" = "materialize" ]; then\n'
                f'  mkdir -p "$4" && cp -R "{repo}/." "$4/" && rm -rf "$4/.git" && mkdir -p "$4/vendor/sub"\n'
                "  exit 0\n"
                "fi\n"
                'if [ "$1" = "git-index" ]; then\n'
                '  if [ "${FAIL_GIT_INDEX:-0}" = "1" ]; then exit 2; fi\n'
                '  git -C "$2" read-tree "$3" && git -C "$2" update-index --refresh -q\n'
                "  exit 0\n"
                "fi\n"
                "exit 1\n",
                encoding="utf-8",
            )
            os.chmod(fake_bench, 0o755)

            wt_fast = root / "wt-fast"
            subprocess.run(["git", "-C", str(repo), "worktree", "add", "--no-checkout", "--detach", str(wt_fast), sha], check=True, timeout=10)
            ok_fast = wt_mod._try_prism_materialize(wt_fast, sha, store, "d" * 64, str(fake_bench))
            self.assertTrue(ok_fast)
            self.assertIn("git-index ", log_file.read_text(encoding="utf-8"))
            self.assertEqual(subprocess.check_output(["git", "-C", str(wt_fast), "status", "--porcelain"], text=True).strip(), "")
            self.assertEqual(subprocess.check_output(["git", "-C", str(wt_fast), "diff-files", "--name-only"], text=True).strip(), "")
            self.assertTrue((wt_fast / ".git").is_file())

            wt_fb = root / "wt-fb"
            subprocess.run(["git", "-C", str(repo), "worktree", "add", "--no-checkout", "--detach", str(wt_fb), sha], check=True, timeout=10)
            orig = os.environ.get("FAIL_GIT_INDEX")
            os.environ["FAIL_GIT_INDEX"] = "1"
            try:
                ok_fb = wt_mod._try_prism_materialize(wt_fb, sha, store, "d" * 64, str(fake_bench))
            finally:
                if orig is None:
                    os.environ.pop("FAIL_GIT_INDEX", None)
                else:
                    os.environ["FAIL_GIT_INDEX"] = orig
            self.assertTrue(ok_fb)
            self.assertEqual(subprocess.check_output(["git", "-C", str(wt_fb), "status", "--porcelain"], text=True).strip(), "")
            self.assertTrue((wt_fb / ".git").is_file())

    def test_verify_local_batch_ac_has_preflight_skips_miss_gets_and_fails_open(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            root = Path(tmp)
            repo = root / "repo"
            (repo / "scripts").mkdir(parents=True)
            (repo / "tests").mkdir(parents=True)
            (repo / "scripts/lint-pbxproj-test-wiring.sh").write_text("# stub\n", encoding="utf-8")

            c1 = root / "c1.txt"
            c2 = root / "c2.txt"
            s1 = repo / "tests/test_ci_pbxproj_test_wiring.sh"
            s1.write_text(f"#!/bin/sh\necho x >> '{c1}'\necho wiring ok\n", encoding="utf-8")
            os.chmod(s1, 0o755)
            s2 = repo / "scripts/lint-feature-flags.py"
            s2.write_text(
                f"from pathlib import Path\nwith open({str(c2)!r}, 'a') as f: f.write('x\\n')\nprint('flags ok')\n",
                encoding="utf-8",
            )

            subprocess.run(["git", "init", "-q", str(repo)], check=True, timeout=10)
            subprocess.run(["git", "-C", str(repo), "add", "."], check=True, timeout=10)
            subprocess.run(
                ["git", "-C", str(repo), "-c", "user.name=test", "-c", "user.email=t@example.com", "commit", "-q", "-m", "init"],
                check=True,
                timeout=10,
            )

            sock = os.path.join(tmp, "prismd.sock")
            srv = _FakePrismd(sock, support_ac_has=True)
            try:
                env = {
                    "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
                    "HOME": str(root),
                    "PRISM_DAEMON_SOCKET": sock,
                }
                p_warm = subprocess.run(
                    [sys.executable, str(VERIFY_LOCAL_PY), "--repo", str(repo), "--only", "test-wiring", "--receipt", "-"],
                    env=env, capture_output=True, text=True, timeout=15, check=False,
                )
                self.assertEqual(p_warm.returncode, 0, p_warm.stderr)
                self.assertEqual(len(srv.ac_store), 1)
                srv.requests.clear()

                p_both = subprocess.run(
                    [sys.executable, str(VERIFY_LOCAL_PY), "--repo", str(repo), "--only", "test-wiring", "--only", "feature-flags", "--receipt", "-"],
                    env=env, capture_output=True, text=True, timeout=15, check=False,
                )
                self.assertEqual(p_both.returncode, 0, p_both.stderr)
                has_reqs = [r for r in srv.requests if r == ("POST", "/v1/ac/has")]
                get_reqs = [r for r in srv.requests if r[0] == "GET" and r[1].startswith("/v1/ac/")]
                self.assertEqual(len(has_reqs), 1, srv.requests)
                self.assertEqual(len(get_reqs), 1, srv.requests)
                execs = {e["id"]: e for e in json.loads(p_both.stdout)["evidence"]["executions"]}
                self.assertEqual(execs["test-wiring"].get("cache"), "prismd")
                self.assertIsNone(execs["feature-flags"].get("cache"))

                srv.support_ac_has = False
                srv.requests.clear()
                p_fo = subprocess.run(
                    [sys.executable, str(VERIFY_LOCAL_PY), "--repo", str(repo), "--only", "test-wiring", "--only", "feature-flags", "--receipt", "-"],
                    env=env, capture_output=True, text=True, timeout=15, check=False,
                )
                self.assertEqual(p_fo.returncode, 0, p_fo.stderr)
                execs_fo = {e["id"]: e for e in json.loads(p_fo.stdout)["evidence"]["executions"]}
                self.assertEqual(execs_fo["test-wiring"].get("cache"), "prismd")
                self.assertEqual(execs_fo["feature-flags"].get("cache"), "prismd")
                self.assertEqual(len(c1.read_text().splitlines()), 1)
                self.assertEqual(len(c2.read_text().splitlines()), 1)
            finally:
                srv.close()

    def test_cmux_worktree_ensure_seed_uses_prism_and_falls_back_cleanly(self) -> None:
        wt_py = REPO_ROOT / "scripts" / "cmux_worktree.py"
        if not wt_py.is_file():
            self.skipTest("scripts/cmux_worktree.py not present")
        spec = importlib.util.spec_from_file_location("cmux_worktree_seed_mod", wt_py)
        assert spec and spec.loader
        wt_mod = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = wt_mod
        spec.loader.exec_module(wt_mod)

        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            root = Path(tmp)
            repo = root / "repo"
            repo.mkdir()
            subprocess.run(["git", "init", "-q", str(repo)], check=True, timeout=10)
            (repo / "hello.txt").write_text("seed ok\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(repo), "add", "."], check=True, timeout=10)
            subprocess.run(
                ["git", "-C", str(repo), "-c", "user.name=test", "-c", "user.email=t@example.com", "commit", "-q", "-m", "init"],
                check=True,
                timeout=10,
            )
            sha = subprocess.check_output(["git", "-C", str(repo), "rev-parse", "HEAD"], text=True, timeout=10).strip()

            store = root / "store"
            (store / "trees-by-commit").mkdir(parents=True)
            (store / "trees-by-commit" / sha).write_text("e" * 64 + "\n", encoding="utf-8")

            log_file = root / "bench.log"
            bin_dir = root / "bin"
            bin_dir.mkdir()
            fake_bench = bin_dir / "prism-bench"
            fake_bench.write_text(
                "#!/bin/sh\n"
                f'echo "$*" >> "{log_file}"\n'
                'if [ "$1" = "materialize" ]; then\n'
                '  if [ "${FAIL_SEED_MAT:-0}" = "1" ]; then exit 1; fi\n'
                f'  mkdir -p "$4" && cp -R "{repo}/." "$4/" && rm -rf "$4/.git"\n'
                "  exit 0\n"
                "fi\n"
                'if [ "$1" = "git-index" ]; then\n'
                '  git -C "$2" read-tree "$3" && git -C "$2" update-index --refresh -q\n'
                "  exit 0\n"
                "fi\n"
                "exit 1\n",
                encoding="utf-8",
            )
            os.chmod(fake_bench, 0o755)

            orig_env = dict(os.environ)
            try:
                os.environ["PATH"] = f"{bin_dir}:{orig_env.get('PATH', '/usr/bin:/bin')}"
                os.environ["PRISM_STORE"] = str(store)
                os.environ.pop("CMUX_PRISM_WORKTREE", None)
                os.environ.pop("CMUX_WORKTREE_NO_CLONE", None)

                seed1 = wt_mod.ensure_seed(repo, root / "seed-prism", sha)
                self.assertTrue(seed1.exists())
                self.assertTrue(seed1.is_clean())
                self.assertEqual((seed1.root / "hello.txt").read_text(encoding="utf-8"), "seed ok\n")
                bench_log = log_file.read_text(encoding="utf-8")
                self.assertIn("materialize ", bench_log)
                self.assertIn("git-index ", bench_log)

                # Failure in prism materialize must fall back cleanly to plain git checkout
                os.environ["FAIL_SEED_MAT"] = "1"
                seed2 = wt_mod.ensure_seed(repo, root / "seed-fallback", sha)
                self.assertTrue(seed2.exists())
                self.assertTrue(seed2.is_clean())
                self.assertEqual((seed2.root / "hello.txt").read_text(encoding="utf-8"), "seed ok\n")
            finally:
                os.environ.clear()
                os.environ.update(orig_env)

    def test_wave8_cmux_worktree_sync_apfs_cache_and_bench(self) -> None:
        wt_py = REPO_ROOT / "scripts" / "cmux_worktree.py"
        if not wt_py.is_file():
            self.skipTest("scripts/cmux_worktree.py not present")
        spec = importlib.util.spec_from_file_location("cmux_worktree_w8_mod", wt_py)
        assert spec and spec.loader
        wt_mod = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = wt_mod
        spec.loader.exec_module(wt_mod)

        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            root = Path(tmp)
            # 1. bench + PRISM_ARTIFACT_BIN Rule #0
            bin_dir = root / "bin"
            bin_dir.mkdir()
            for tool in ("prism-bench", "prism-attach", "prismd", "prism-artifact"):
                p = bin_dir / tool
                p.write_text(f"#!/bin/sh\necho '{tool} 0.1.0 test'\n", encoding="utf-8")
                os.chmod(p, 0o755)
            store = root / "store"
            (store / "trees-by-commit").mkdir(parents=True)
            sock = os.path.join(tmp, "prismd.sock")
            srv = _FakePrismd(sock, support_ac_has=True)
            try:
                env_sh = subprocess.check_output(
                    ["bash", str(SETUP_SH), "env", "--socket", sock, "--bin-dir", str(bin_dir)],
                    text=True,
                    timeout=10,
                )
                self.assertIn("PRISM_ARTIFACT_BIN", env_sh)
                bench_proc = subprocess.run(
                    ["bash", str(SETUP_SH), "bench", "--bin-dir", str(bin_dir), "--store", str(store), "--socket", sock],
                    capture_output=True, text=True, timeout=10, check=False,
                )
                self.assertEqual(bench_proc.returncode, 0, bench_proc.stderr)
                brep = json.loads(bench_proc.stdout)
                self.assertTrue(brep["ok"], brep)
                self.assertIsNotNone(brep["daemon"]["ac_has_10_ms"])
            finally:
                srv.close()

            # 2. cmux_worktree.sync_worktree + APFS tree cache hit
            repo = root / "repo"
            repo.mkdir()
            subprocess.run(["git", "init", "-q", str(repo)], check=True, timeout=10)
            (repo / "f.txt").write_text("v1\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(repo), "add", "."], check=True, timeout=10)
            subprocess.run(
                ["git", "-C", str(repo), "-c", "user.name=test", "-c", "user.email=t@example.com", "commit", "-q", "-m", "v1"],
                check=True, timeout=10,
            )
            sha1 = subprocess.check_output(["git", "-C", str(repo), "rev-parse", "HEAD"], text=True).strip()
            (repo / "f.txt").write_text("v2\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(repo), "add", "."], check=True, timeout=10)
            subprocess.run(
                ["git", "-C", str(repo), "-c", "user.name=test", "-c", "user.email=t@example.com", "commit", "-q", "-m", "v2"],
                check=True, timeout=10,
            )
            sha2 = subprocess.check_output(["git", "-C", str(repo), "rev-parse", "HEAD"], text=True).strip()

            log_file = root / "bench.log"
            fake_bench = root / "fake-prism-bench"
            fake_bench.write_text(
                "#!/bin/sh\n"
                f'echo "$*" >> "{log_file}"\n'
                'if [ "$1" = "materialize" ]; then\n'
                f'  mkdir -p "$4" && cp -R "{repo}/." "$4/" && rm -rf "$4/.git"\n'
                "  exit 0\n"
                "fi\n"
                'if [ "$1" = "git-index" ]; then\n'
                '  git -C "$2" read-tree "$3" && git -C "$2" update-index --refresh -q\n'
                "  exit 0\n"
                "fi\n"
                'if [ "$1" = "workspace" ]; then\n'
                '  if [ "${FAIL_SYNC:-0}" = "1" ]; then exit 2; fi\n'
                '  git -C "$4" checkout -q --detach "$3"\n'
                '  if [ -f "$4/.prism-workspace-tree" ]; then echo "' + ("b" * 64) + '" > "$4/.prism-workspace-tree"; fi\n'
                "  exit 0\n"
                "fi\n"
                "exit 1\n",
                encoding="utf-8",
            )
            os.chmod(fake_bench, 0o755)

            (store / "trees-by-commit").mkdir(parents=True, exist_ok=True)
            (store / "trees-by-commit" / sha1).write_text("a" * 64 + "\n", encoding="utf-8")
            dest = root / "wt-sync"
            subprocess.run(["git", "-C", str(repo), "worktree", "add", "--detach", str(dest), sha1], check=True, capture_output=True)
            (dest / "target").mkdir()
            (dest / "target" / "a.o").write_text("keep\n", encoding="utf-8")

            rep = wt_mod.sync_worktree(repo, dest, sha2, preserve=["target"], store=store, prism_bench=str(fake_bench))
            self.assertTrue(rep["ok"])
            self.assertEqual(rep["method"], "prism")
            self.assertEqual(rep.get("index_method"), "prism-workspace-sync+git-index")
            self.assertFalse((dest / ".prism-workspace-tree").exists())
            sync_log = log_file.read_text(encoding="utf-8")
            self.assertIn("--sync --preserve .git --preserve target", sync_log)
            self.assertNotIn("--git --sync", sync_log)
            self.assertEqual((dest / "f.txt").read_text(encoding="utf-8"), "v2\n")
            self.assertEqual((dest / "target" / "a.o").read_text(encoding="utf-8"), "keep\n")

            (dest / "f.txt").write_text("dirty\n", encoding="utf-8")
            with self.assertRaises(wt_mod.GitError):
                wt_mod.sync_worktree(repo, dest, sha1, store=store, prism_bench=str(fake_bench))
            (dest / "f.txt").write_text("v2\n", encoding="utf-8")

            orig_fail = os.environ.get("FAIL_SYNC")
            os.environ["FAIL_SYNC"] = "1"
            try:
                rep_fb = wt_mod.sync_worktree(repo, dest, sha1, store=store, prism_bench=str(fake_bench), fallback_git=True)
            finally:
                if orig_fail is None:
                    os.environ.pop("FAIL_SYNC", None)
                else:
                    os.environ["FAIL_SYNC"] = orig_fail
            self.assertTrue(rep_fb["ok"])
            self.assertEqual(rep_fb["method"], "git")
            self.assertEqual((dest / "f.txt").read_text(encoding="utf-8"), "v1\n")

            if sys.platform == "darwin":
                t2 = "f" * 64
                wt_a = root / "wt-apfs-a"
                wt_b = root / "wt-apfs-b"
                subprocess.run(["git", "-C", str(repo), "worktree", "add", "--no-checkout", "--detach", str(wt_a), sha2], check=True, capture_output=True)
                subprocess.run(["git", "-C", str(repo), "worktree", "add", "--no-checkout", "--detach", str(wt_b), sha2], check=True, capture_output=True)
                self.assertTrue(wt_mod._try_prism_materialize(wt_a, sha2, store, t2, str(fake_bench)))
                self.assertTrue((store / "apfs-trees" / f"{t2}.complete").is_file())
                before_log = log_file.read_text(encoding="utf-8")
                self.assertTrue(wt_mod._try_prism_materialize(wt_b, sha2, store, t2, str(fake_bench)))
                delta = log_file.read_text(encoding="utf-8")[len(before_log):]
                self.assertNotIn("materialize ", delta)
                self.assertIn("git-index ", delta)
                self.assertEqual(subprocess.check_output(["git", "-C", str(wt_b), "status", "--porcelain"], text=True).strip(), "")

    def test_wave9_partial_pass_verify_cache_and_preemptive_apfs_warm(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            root = Path(tmp)
            # 1. verify-local caches passing checks even when sibling check fails
            repo = root / "repo"
            (repo / "scripts").mkdir(parents=True)
            (repo / "tests").mkdir(parents=True)
            (repo / "scripts/lint-pbxproj-test-wiring.sh").write_text("# stub\n", encoding="utf-8")

            c1 = root / "c1.txt"
            c2 = root / "c2.txt"
            fail_flag = root / "fail-c2.flag"
            fail_flag.write_text("1\n", encoding="utf-8")
            s1 = repo / "tests/test_ci_pbxproj_test_wiring.sh"
            s1.write_text(f"#!/bin/sh\necho x >> '{c1}'\necho wiring ok\n", encoding="utf-8")
            os.chmod(s1, 0o755)
            s2 = repo / "scripts/lint-feature-flags.py"
            s2.write_text(
                f"import os, sys\nwith open({str(c2)!r}, 'a') as f: f.write('x\\n')\n"
                f"if os.path.exists({str(fail_flag)!r}): print('fail', file=sys.stderr); sys.exit(1)\n"
                "print('flags ok')\n",
                encoding="utf-8",
            )

            subprocess.run(["git", "init", "-q", str(repo)], check=True, timeout=10)
            subprocess.run(["git", "-C", str(repo), "add", "."], check=True, timeout=10)
            subprocess.run(
                ["git", "-C", str(repo), "-c", "user.name=test", "-c", "user.email=t@example.com", "commit", "-q", "-m", "init"],
                check=True, timeout=10,
            )

            sock = os.path.join(tmp, "prismd.sock")
            srv = _FakePrismd(sock, support_ac_has=True)
            try:
                env = {
                    "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
                    "HOME": str(root),
                    "PRISM_DAEMON_SOCKET": sock,
                }
                p1 = subprocess.run(
                    [sys.executable, str(VERIFY_LOCAL_PY), "--repo", str(repo), "--only", "test-wiring", "--only", "feature-flags", "--receipt", "-"],
                    env=env, capture_output=True, text=True, timeout=15, check=False,
                )
                self.assertNotEqual(p1.returncode, 0)
                self.assertEqual(len(srv.ac_store), 1)

                fail_flag.unlink()
                p2 = subprocess.run(
                    [sys.executable, str(VERIFY_LOCAL_PY), "--repo", str(repo), "--only", "test-wiring", "--only", "feature-flags", "--receipt", "-"],
                    env=env, capture_output=True, text=True, timeout=15, check=False,
                )
                self.assertEqual(p2.returncode, 0, p2.stderr)
                execs = {e["id"]: e for e in json.loads(p2.stdout)["evidence"]["executions"]}
                self.assertEqual(execs["test-wiring"].get("cache"), "prismd")
                self.assertEqual(len(c1.read_text().splitlines()), 1)
                self.assertEqual(len(c2.read_text().splitlines()), 2)
            finally:
                srv.close()

            # 2. cmux_worktree._prism_warm_commit pre-warms apfs-trees/<tree_hash>
            wt_py = REPO_ROOT / "scripts" / "cmux_worktree.py"
            if wt_py.is_file():
                spec = importlib.util.spec_from_file_location("cmux_worktree_w9_mod", wt_py)
                assert spec and spec.loader
                wt_mod = importlib.util.module_from_spec(spec)
                sys.modules[spec.name] = wt_mod
                spec.loader.exec_module(wt_mod)

                tree_hex = "9" * 64
                store = root / "store"
                fake_bench = root / "fake-bench"
                fake_bench.write_text(
                    "#!/bin/sh\n"
                    'if [ "$1" = "ingest-commit" ]; then\n'
                    f'  echo \'{{"tree":"{tree_hex}"}}\'\n'
                    "  exit 0\n"
                    "fi\n"
                    'if [ "$1" = "materialize" ]; then\n'
                    '  mkdir -p "$4" && echo "warmed" > "$4/f.txt"\n'
                    "  exit 0\n"
                    "fi\n"
                    'if [ "$1" = "gc" ]; then echo \'{"ok":true}\'; exit 0; fi\n'
                    "exit 2\n",
                    encoding="utf-8",
                )
                os.chmod(fake_bench, 0o755)
                with mock.patch.object(wt_mod, "_prism_apfs_tree_cache_enabled", return_value=True):
                    # P1 regression: a markerless partial directory (e.g. interrupted gc) must be
                    # replaced by the freshly materialized tree, never trusted with a new marker.
                    partial_dir = store / "apfs-trees" / tree_hex
                    partial_dir.mkdir(parents=True, exist_ok=True)
                    (partial_dir / "partial-stale.txt").write_text("incomplete\n", encoding="utf-8")

                    rep = wt_mod._prism_warm_commit(repo, "HEAD", store, str(fake_bench), run_gc=False)
                    self.assertTrue(rep["ok"], rep)
                    self.assertEqual(rep["apfs_tree"], "warmed")
                    marker = store / "apfs-trees" / f"{tree_hex}.complete"
                    self.assertTrue(marker.is_file())
                    self.assertTrue((partial_dir / "f.txt").is_file())
                    self.assertFalse((partial_dir / "partial-stale.txt").exists())

                    # P2 regression: a cached warm hit must refresh the marker mtime so LRU
                    # keeps the re-warmed tree ahead of an older sibling.
                    stale_ts = 1_700_000_000
                    os.utime(marker, (stale_ts, stale_ts))
                    rep2 = wt_mod._prism_warm_commit(repo, "HEAD", store, str(fake_bench), run_gc=False)
                    self.assertTrue(rep2["ok"], rep2)
                    self.assertTrue(rep2["cached"])
                    self.assertEqual(rep2["apfs_tree"], "cached")
                    self.assertGreater(marker.stat().st_mtime, stale_ts)


    def test_wave10_prism_ac_run_and_bench_l1_probe(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            root = Path(tmp)
            sock = os.path.join(tmp, "prismd.sock")
            srv = _FakePrismd(sock, support_ac_has=True)
            try:
                bin_dir = root / "bin"
                bin_dir.mkdir()
                for tool in ("prism-bench", "prism-attach", "prismd", "prism-artifact"):
                    tpath = bin_dir / tool
                    tpath.write_text(f"#!/bin/sh\necho '{tool} 0.1.0 test'\n", encoding="utf-8")
                    os.chmod(tpath, 0o755)
                store = root / "store"
                store.mkdir()
                pb = subprocess.run(
                    ["bash", str(SETUP_SH), "bench", "--bin-dir", str(bin_dir), "--store", str(store), "--socket", sock],
                    capture_output=True, text=True, timeout=15, check=False,
                )
                self.assertEqual(pb.returncode, 0, pb.stderr)
                bdata = json.loads(pb.stdout)
                self.assertTrue(bdata["ok"], bdata)
                self.assertIsNotNone(bdata["daemon"].get("ac_l1_put_ms"), bdata)
                self.assertIsNotNone(bdata["daemon"].get("ac_l1_hit_ms"), bdata)

                repo = root / "ac-repo"
                repo.mkdir()
                (repo / "src.txt").write_text("clean\n", encoding="utf-8")
                subprocess.run(["git", "init", "-q", str(repo)], check=True, timeout=10)
                subprocess.run(["git", "-C", str(repo), "add", "."], check=True, timeout=10)
                subprocess.run(
                    ["git", "-C", str(repo), "-c", "user.name=test", "-c", "user.email=test@example.com", "commit", "-q", "-m", "init"],
                    check=True, timeout=10,
                )
                runs_log = root / "ac_runs.log"
                check_sh = root / "check.sh"
                check_sh.write_text(f"#!/bin/sh\necho x >> {str(runs_log)!r}\necho 'check ok'\n", encoding="utf-8")
                os.chmod(check_sh, 0o755)

                env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "HOME": str(root), "PRISM_DAEMON_SOCKET": sock}
                cmd_str = f'set -euo pipefail; source "{PRISM_ENV_SH}"; cmux_prism_ac_run --scope test-w10-next --repo "{repo}" -- "{check_sh}"'

                r1 = subprocess.run(["bash", "-c", cmd_str], env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=15)
                self.assertEqual(r1.returncode, 0, r1.stderr)
                self.assertEqual(len(runs_log.read_text().splitlines()), 1)

                r2 = subprocess.run(["bash", "-c", cmd_str], env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=15)
                self.assertEqual(r2.returncode, 0, r2.stderr)
                self.assertIn("[prismd-cache hit]", r2.stderr)
                self.assertEqual(len(runs_log.read_text().splitlines()), 1)

                r3 = subprocess.run(["bash", "-c", cmd_str], env=dict(env, CMUX_PRISM_AC_RUN="0"), stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=15)
                self.assertEqual(r3.returncode, 0, r3.stderr)
                self.assertEqual(len(runs_log.read_text().splitlines()), 2)

                # P1 regression: different cwd subdirectories must not share a cache key
                (repo / "sub").mkdir(exist_ok=True)
                r_sub = subprocess.run(["bash", "-c", cmd_str], cwd=repo / "sub", env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=15)
                self.assertEqual(r_sub.returncode, 0, r_sub.stderr)
                self.assertNotIn("[prismd-cache hit]", r_sub.stderr)
                self.assertEqual(len(runs_log.read_text().splitlines()), 3)
                # P2 regression: piped stdin reaches command intact and bypasses cache
                cat_cmd = f'set -euo pipefail; source "{PRISM_ENV_SH}"; cmux_prism_ac_run --scope test-w10-pipe --repo "{repo}" -- cat'
                r_pipe = subprocess.run(["bash", "-c", cat_cmd], env=env, input="hello-pipe\n", capture_output=True, text=True, timeout=15)
                self.assertEqual(r_pipe.returncode, 0, r_pipe.stderr)
                self.assertEqual(r_pipe.stdout, "hello-pipe\n")
                (repo / "dirty.txt").write_text("untracked\n", encoding="utf-8")
                r4 = subprocess.run(["bash", "-c", cmd_str], env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=15)
                self.assertEqual(r4.returncode, 0, r4.stderr)
                self.assertEqual(len(runs_log.read_text().splitlines()), 4)
            finally:
                srv.close()


    def test_wave11_setup_ac_run_auto_warm_hooks_and_worktree_sync_all(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            root = Path(tmp)
            repo = root / "repo"
            repo.mkdir()
            (repo / "f.txt").write_text("v1\n", encoding="utf-8")
            subprocess.run(["git", "init", "-q", str(repo)], check=True, timeout=10)
            subprocess.run(["git", "-C", str(repo), "add", "."], check=True, timeout=10)
            subprocess.run(
                ["git", "-C", str(repo), "-c", "user.name=test", "-c", "user.email=test@example.com", "commit", "-q", "-m", "v1"],
                check=True, timeout=10,
            )
            sha1 = subprocess.check_output(["git", "-C", str(repo), "rev-parse", "HEAD"], text=True).strip()
            (repo / "f.txt").write_text("v2\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(repo), "add", "."], check=True, timeout=10)
            subprocess.run(
                ["git", "-C", str(repo), "-c", "user.name=test", "-c", "user.email=test@example.com", "commit", "-q", "-m", "v2"],
                check=True, timeout=10,
            )
            sha2 = subprocess.check_output(["git", "-C", str(repo), "rev-parse", "HEAD"], text=True).strip()

            # 1. install-hooks preserves existing hook lines, is idempotent, and uninstall-hooks cleans only managed block
            pm = repo / ".git" / "hooks" / "post-merge"
            pm.parent.mkdir(parents=True, exist_ok=True)
            pm.write_text("#!/usr/bin/env bash\necho custom-hook\n", encoding="utf-8")
            os.chmod(pm, 0o755)
            p_inst1 = subprocess.run(
                ["bash", str(SETUP_SH), "install-hooks", "--repo", str(repo), "--store", str(root / "store")],
                capture_output=True, text=True, timeout=15, check=False,
            )
            self.assertEqual(p_inst1.returncode, 0, p_inst1.stderr)
            pm_txt = pm.read_text(encoding="utf-8")
            self.assertIn("echo custom-hook", pm_txt)
            self.assertIn("# >>> cmux-prism-local-auto-warm >>>", pm_txt)
            pc = repo / ".git" / "hooks" / "post-checkout"
            self.assertTrue(pc.is_file())
            self.assertIn('[ "${3:-1}" = "1" ]', pc.read_text(encoding="utf-8"))

            # Idempotent re-install
            p_inst2 = subprocess.run(
                ["bash", str(SETUP_SH), "install-hooks", "--repo", str(repo), "--store", str(root / "store")],
                capture_output=True, text=True, timeout=15, check=False,
            )
            self.assertEqual(p_inst2.returncode, 0, p_inst2.stderr)
            self.assertEqual(pm.read_text(encoding="utf-8").count("# >>> cmux-prism-local-auto-warm >>>"), 1)

            # Uninstall preserves custom-hook in post-merge and removes empty post-checkout
            p_un = subprocess.run(
                ["bash", str(SETUP_SH), "uninstall-hooks", "--repo", str(repo)],
                capture_output=True, text=True, timeout=15, check=False,
            )
            self.assertEqual(p_un.returncode, 0, p_un.stderr)
            self.assertIn("echo custom-hook", pm.read_text(encoding="utf-8"))
            self.assertNotIn("# >>> cmux-prism-local-auto-warm >>>", pm.read_text(encoding="utf-8"))
            self.assertFalse(pc.exists())

            # 2. prism-local-setup.sh ac-run delegates cleanly to cmux_prism_ac_run
            sock = os.path.join(tmp, "prismd.sock")
            srv = _FakePrismd(sock, support_ac_has=True)
            try:
                runs_log = root / "w11_ac.log"
                chk = root / "chk.sh"
                chk.write_text(f"#!/bin/sh\necho hit >> {str(runs_log)!r}\necho w11-ok\n", encoding="utf-8")
                os.chmod(chk, 0o755)
                env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "HOME": str(root), "PRISM_DAEMON_SOCKET": sock}
                a1 = subprocess.run(
                    ["bash", str(SETUP_SH), "ac-run", "--scope", "w11-cli", "--repo", str(repo), "--", str(chk)],
                    env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=15,
                )
                self.assertEqual(a1.returncode, 0, a1.stderr)
                self.assertIn("w11-ok", a1.stdout)
                a2 = subprocess.run(
                    ["bash", str(SETUP_SH), "ac-run", "--scope", "w11-cli", "--repo", str(repo), "--", str(chk)],
                    env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=15,
                )
                self.assertEqual(a2.returncode, 0, a2.stderr)
                self.assertIn("[prismd-cache hit]", a2.stderr)
                self.assertEqual(len(runs_log.read_text().splitlines()), 1)
            finally:
                srv.close()

            # 3. cmux_worktree.sync_all_worktrees fast-syncs only clean detached secondary worktrees behind target
            wt_py = REPO_ROOT / "scripts" / "cmux_worktree.py"
            if wt_py.is_file():
                spec = importlib.util.spec_from_file_location("cmux_worktree_w11_mod", wt_py)
                assert spec and spec.loader
                wt_mod = importlib.util.module_from_spec(spec)
                sys.modules[spec.name] = wt_mod
                spec.loader.exec_module(wt_mod)

                store = root / "store"
                (store / "trees-by-commit").mkdir(parents=True, exist_ok=True)
                (store / "trees-by-commit" / sha1).write_text("a" * 64 + "\n", encoding="utf-8")
                fake_bench = root / "fake-bench"
                fake_bench.write_text(
                    "#!/bin/sh\nset -eu\n"
                    'if [ "$1" = "workspace" ]; then\n'
                    '  git -C "$4" checkout -q --detach "$3"\n'
                    '  if [ -f "$4/.prism-workspace-tree" ]; then echo "' + ("b" * 64) + '" > "$4/.prism-workspace-tree"; fi\n'
                    "  exit 0\n"
                    "fi\n"
                    'if [ "$1" = "git-index" ]; then\n'
                    '  git -C "$2" read-tree "$3" && git -C "$2" update-index --refresh -q\n'
                    "  exit 0\n"
                    "fi\n"
                    "exit 1\n",
                    encoding="utf-8",
                )
                os.chmod(fake_bench, 0o755)

                wt_clean = root / "wt-clean"
                wt_dirty = root / "wt-dirty"
                wt_branch = root / "wt-branch"
                subprocess.run(["git", "-C", str(repo), "worktree", "add", "--detach", str(wt_clean), sha1], check=True, capture_output=True)
                subprocess.run(["git", "-C", str(repo), "worktree", "add", "--detach", str(wt_dirty), sha1], check=True, capture_output=True)
                (wt_dirty / "untracked.txt").write_text("dirty\n", encoding="utf-8")
                subprocess.run(["git", "-C", str(repo), "worktree", "add", "-b", "feat/keep", str(wt_branch), sha1], check=True, capture_output=True)

                rep = wt_mod.sync_all_worktrees(repo, sha2, store=store, prism_bench=str(fake_bench))
                self.assertTrue(rep["ok"], rep)
                self.assertEqual(len(rep["synced"]), 1, rep)
                self.assertEqual(Path(rep["synced"][0]["path"]).resolve(), wt_clean.resolve())
                self.assertEqual(rep["synced"][0]["method"], "prism")
                self.assertEqual((wt_clean / "f.txt").read_text(encoding="utf-8"), "v2\n")
                skipped_reasons = {Path(s["path"]).resolve(): s["reason"] for s in rep["skipped"]}
                self.assertEqual(skipped_reasons[repo.resolve()], "primary")
                self.assertEqual(skipped_reasons[wt_dirty.resolve()], "dirty")
                self.assertEqual(skipped_reasons[wt_branch.resolve()], "on_branch")



    def test_wave12_scoped_verify_cross_commit_cache_seed_and_scoped_ac_run(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            root = Path(tmp)

            # 1. verify-local.py scoped keys survive unrelated commits & dirty edits
            vl_py = REPO_ROOT / "scripts" / "verify-local.py"
            if vl_py.is_file():
                sys.path.insert(0, str(REPO_ROOT / "scripts"))
                try:
                    spec = importlib.util.spec_from_file_location("verify_local_w12_mod", vl_py)
                    assert spec and spec.loader
                    vl_mod = importlib.util.module_from_spec(spec)
                    spec.loader.exec_module(vl_mod)
                finally:
                    if str(REPO_ROOT / "scripts") in sys.path:
                        sys.path.remove(str(REPO_ROOT / "scripts"))

                repo = root / "vl-repo"
                (repo / "scripts").mkdir(parents=True)
                (repo / "agent-chat" / "adapters").mkdir(parents=True)
                (repo / "cmux.xcworkspace").mkdir(parents=True)
                (repo / "Packages" / "macOS" / "PkgA").mkdir(parents=True)
                run_log = root / "vl-runs.log"
                (repo / "scripts" / "generate-claude-launch-environment-policy.py").write_text(
                    "import sys\n"
                    f"open({str(run_log)!r}, 'a').write('run\\n')\n"
                    "print('ok')\n",
                    encoding="utf-8",
                )
                (repo / "scripts" / "claude-launch-environment-policy.json").write_text("{}\n", encoding="utf-8")
                (repo / "agent-chat" / "adapters" / "claude-environment-policy.generated.ts").write_text(
                    "export const x = [];\n", encoding="utf-8"
                )
                (repo / "scripts" / "check-workspace-package-groups.py").write_text("print('ok')\n", encoding="utf-8")
                (repo / "cmux.xcworkspace" / "contents.xcworkspacedata").write_text("<Workspace/>\n", encoding="utf-8")
                (repo / "Packages" / "macOS" / "PkgA" / "Package.swift").write_text("// swift\n", encoding="utf-8")
                (repo / "Packages" / "macOS" / "PkgA" / "Foo.swift").write_text("let a = 1\n", encoding="utf-8")
                (repo / "README.md").write_text("v1\n", encoding="utf-8")

                subprocess.run(["git", "init", "-q", str(repo)], check=True)
                subprocess.run(["git", "-C", str(repo), "config", "user.email", "t@example.com"], check=True)
                subprocess.run(["git", "-C", str(repo), "config", "user.name", "T"], check=True)
                subprocess.run(["git", "-C", str(repo), "add", "."], check=True)
                subprocess.run(["git", "-C", str(repo), "commit", "-q", "-m", "c1"], check=True)

                before1 = vl_mod.receipt.observe(repo)
                dirty1 = vl_mod._prism_dirty_paths(repo)
                lp_item = next(c for c in vl_mod.CHECKS if c[0] == "launch-policy")
                pg_item = next(c for c in vl_mod.CHECKS if c[0] == "package-groups")
                k_lp_1 = vl_mod._prism_verify_cache_key(repo, lp_item, before1, dirty_paths=dirty1)
                k_pg_1 = vl_mod._prism_verify_cache_key(repo, pg_item, before1, dirty_paths=dirty1)
                self.assertIsNotNone(k_lp_1)
                self.assertIsNotNone(k_pg_1)

                # Start fake prismd AF_UNIX AC server and run launch-policy on commit 1
                sock_path = str(root / "prismd-w12.sock")
                ac_store: dict[str, bytes] = {}
                srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
                srv.bind(sock_path)
                srv.listen(16)

                def _serve() -> None:
                    while True:
                        try:
                            conn, _ = srv.accept()
                        except OSError:
                            break
                        try:
                            raw = conn.recv(65536)
                            if not raw:
                                continue
                            head_txt, _, body = raw.partition(b"\r\n\r\n")
                            parts = head_txt.decode("utf-8", errors="ignore").splitlines()[0].split()
                            method, path = parts[0], parts[1]
                            clen = 0
                            for line in head_txt.decode("utf-8", errors="ignore").splitlines()[1:]:
                                if line.lower().startswith("content-length:"):
                                    clen = int(line.split(":", 1)[1].strip())
                            while len(body) < clen:
                                chunk = conn.recv(65536)
                                if not chunk:
                                    break
                                body += chunk
                            if method == "PUT":
                                ac_store[path] = body
                                conn.sendall(b"HTTP/1.1 204 No Content\r\nContent-Length: 0\r\n\r\n")
                            elif method == "GET" and path in ac_store:
                                b = ac_store[path]
                                conn.sendall(
                                    f"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {len(b)}\r\n\r\n".encode()
                                    + b
                                )
                            else:
                                conn.sendall(b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n")
                        finally:
                            conn.close()

                threading.Thread(target=_serve, daemon=True).start()
                orig_sock = os.environ.get("PRISM_DAEMON_SOCKET")
                orig_dis = os.environ.get("CMUX_PRISMD_DISABLE")
                orig_nocache = os.environ.get("CMUX_VERIFY_NO_PRISM_CACHE")
                try:
                    os.environ["PRISM_DAEMON_SOCKET"] = sock_path
                    os.environ.pop("CMUX_PRISMD_DISABLE", None)
                    os.environ.pop("CMUX_VERIFY_NO_PRISM_CACHE", None)

                    res1 = vl_mod.run(repo, ["launch-policy"], timeout=30, stream=io.StringIO())
                    self.assertEqual(res1["outcome"]["status"], "passed")
                    self.assertEqual(len(run_log.read_text(encoding="utf-8").splitlines()), 1)

                    # Commit an unrelated README edit AND edit an unrelated Swift file inside PkgA
                    (repo / "README.md").write_text("v2 unrelated commit\n", encoding="utf-8")
                    (repo / "Packages" / "macOS" / "PkgA" / "Foo.swift").write_text("let a = 2\n", encoding="utf-8")
                    subprocess.run(["git", "-C", str(repo), "add", "README.md", "Packages/macOS/PkgA/Foo.swift"], check=True)
                    subprocess.run(["git", "-C", str(repo), "commit", "-q", "-m", "c2 unrelated"], check=True)

                    before2 = vl_mod.receipt.observe(repo)
                    dirty2 = vl_mod._prism_dirty_paths(repo)
                    self.assertNotEqual(before1["tree"], before2["tree"])
                    self.assertEqual(vl_mod._prism_verify_cache_key(repo, lp_item, before2, dirty_paths=dirty2), k_lp_1)
                    self.assertEqual(vl_mod._prism_verify_cache_key(repo, pg_item, before2, dirty_paths=dirty2), k_pg_1)

                    # Warm run on commit 2 MUST hit prismd L1 AC without re-executing script!
                    res2 = vl_mod.run(repo, ["launch-policy"], timeout=30, stream=io.StringIO())
                    self.assertEqual(res2["outcome"]["status"], "passed")
                    self.assertEqual(res2["evidence"]["executions"][0].get("cache"), "prismd")
                    self.assertEqual(len(run_log.read_text(encoding="utf-8").splitlines()), 1)

                    # Adding a new SwiftPM package folder changes package-groups key; editing policy JSON changes launch-policy key
                    (repo / "Packages" / "macOS" / "PkgB").mkdir(parents=True)
                    (repo / "Packages" / "macOS" / "PkgB" / "Package.swift").write_text("// new pkg\n", encoding="utf-8")
                    self.assertNotEqual(vl_mod._prism_verify_cache_key(repo, pg_item, before2, dirty_paths=vl_mod._prism_dirty_paths(repo)), k_pg_1)
                    (repo / "scripts" / "claude-launch-environment-policy.json").write_text('{"a":1}\n', encoding="utf-8")
                    self.assertNotEqual(vl_mod._prism_verify_cache_key(repo, lp_item, before2, dirty_paths=vl_mod._prism_dirty_paths(repo)), k_lp_1)

                    # 2. cmux_prism_ac_run --input-path hits L1 AC even with dirty unrelated files & across commits
                    ac_runs = root / "ac-scoped-runs.log"
                    (repo / "target.txt").write_text("alpha\n", encoding="utf-8")
                    env_ac = dict(os.environ, PRISM_DAEMON_SOCKET=sock_path)
                    env_ac.pop("CI", None)
                    env_ac.pop("GITHUB_ACTIONS", None)
                    cmd_str = (
                        f"source {shlex.quote(str(REPO_ROOT / "scripts" / "lib" / "prism-local-env.sh"))} && "
                        f"cmux_prism_ac_run --scope w12-scoped --repo {shlex.quote(str(repo))} --input-path target.txt -- "
                        f"python3 -c \"open({str(ac_runs)!r}, 'a').write('x\\n'); print('scoped-ok')\""
                    )
                    r1 = subprocess.run(["bash", "-c", cmd_str], cwd=repo, env=env_ac, capture_output=True, text=True, timeout=15)
                    self.assertEqual(r1.returncode, 0, r1.stderr)
                    self.assertIn("scoped-ok", r1.stdout)
                    self.assertEqual(len(ac_runs.read_text(encoding="utf-8").splitlines()), 1)

                    # Dirty an unrelated file -> still hits L1 AC!
                    (repo / "unrelated-dirty.txt").write_text("dirty\n", encoding="utf-8")
                    r2 = subprocess.run(["bash", "-c", cmd_str], cwd=repo, env=env_ac, capture_output=True, text=True, timeout=15)
                    self.assertEqual(r2.returncode, 0, r2.stderr)
                    self.assertIn("[prismd-cache hit]", r2.stderr)
                    self.assertEqual(len(ac_runs.read_text(encoding="utf-8").splitlines()), 1)

                    # Edit target.txt -> cache misses and re-runs!
                    (repo / "target.txt").write_text("beta\n", encoding="utf-8")
                    r3 = subprocess.run(["bash", "-c", cmd_str], cwd=repo, env=env_ac, capture_output=True, text=True, timeout=15)
                    self.assertEqual(r3.returncode, 0, r3.stderr)
                    self.assertNotIn("[prismd-cache hit]", r3.stderr)
                    self.assertEqual(len(ac_runs.read_text(encoding="utf-8").splitlines()), 2)
                finally:
                    srv.close()
                    if orig_sock is None:
                        os.environ.pop("PRISM_DAEMON_SOCKET", None)
                    else:
                        os.environ["PRISM_DAEMON_SOCKET"] = orig_sock
                    if orig_dis is not None:
                        os.environ["CMUX_PRISMD_DISABLE"] = orig_dis
                    if orig_nocache is not None:
                        os.environ["CMUX_VERIFY_NO_PRISM_CACHE"] = orig_nocache

            # 3. cmux_worktree._seed_prism_workspace_cache_tree_blob seeds PRISM_CACHE/blobs atomically
            wt_py = REPO_ROOT / "scripts" / "cmux_worktree.py"
            if wt_py.is_file():
                spec = importlib.util.spec_from_file_location("cmux_worktree_w12_mod", wt_py)
                assert spec and spec.loader
                wt_mod = importlib.util.module_from_spec(spec)
                sys.modules[spec.name] = wt_mod
                spec.loader.exec_module(wt_mod)

                tree_h = "f4" + ("a" * 62)
                store = root / "seed-store"
                (store / "f4").mkdir(parents=True)
                (store / "f4" / ("a" * 62)).write_bytes(b"tree-listing-bytes")
                pcache = root / "prism-cache"
                seeded = wt_mod._seed_prism_workspace_cache_tree_blob(store, tree_h, {"PRISM_CACHE": str(pcache)})
                self.assertTrue(seeded)
                dst = pcache / "blobs" / "f4" / ("a" * 62)
                self.assertTrue(dst.is_file())
                self.assertEqual(dst.read_bytes(), b"tree-listing-bytes")
    def test_wave11_verify_local_caches_swift_syntax_and_invalidates_on_edit_or_toolchain(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            root = Path(tmp)
            repo = root / "repo"
            (repo / "Sources").mkdir(parents=True)
            swift_file = repo / "Sources/Sample.swift"
            swift_file.write_text("let greeting = \"hello\"\n", encoding="utf-8")
            subprocess.run(["git", "init", "-q", str(repo)], check=True, timeout=10)
            subprocess.run(["git", "-C", str(repo), "add", "."], check=True, timeout=10)
            subprocess.run(
                ["git", "-C", str(repo), "-c", "user.name=test", "-c", "user.email=t@example.com", "commit", "-q", "-m", "init"],
                check=True, timeout=10,
            )

            bin_dir = root / "bin"
            bin_dir.mkdir()
            parse_count = root / "swiftc-parses.txt"
            ver_file = root / "swiftc-version.txt"
            ver_file.write_text("Apple Swift version 6.1 (swiftlang-6.1.0)\n", encoding="utf-8")
            fake_swiftc = bin_dir / "swiftc"
            fake_swiftc.write_text(
                "#!/bin/sh\n"
                "if [ \"$1\" = \"--version\" ]; then\n"
                f"  cat '{ver_file}'\n"
                "  exit 0\n"
                "fi\n"
                f"echo parse >> '{parse_count}'\n"
                "exit 0\n",
                encoding="utf-8",
            )
            os.chmod(fake_swiftc, 0o755)

            sock = os.path.join(tmp, "prismd.sock")
            srv = _FakePrismd(sock, support_ac_has=True)
            try:
                env = {
                    "PATH": f"{bin_dir}:{os.environ.get('PATH', '/usr/bin:/bin')}",
                    "HOME": str(root),
                    "PRISM_DAEMON_SOCKET": sock,
                }
                cmd = [sys.executable, str(VERIFY_LOCAL_PY), "--repo", str(repo), "--only", "swift-syntax", "--swift", "Sources/Sample.swift", "--receipt", "-"]
                # Run 1: cold miss -> runs swiftc and caches verdict in prismd
                p1 = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=15, check=False)
                self.assertEqual(p1.returncode, 0, p1.stderr)
                e1 = json.loads(p1.stdout)["evidence"]["executions"][0]
                self.assertEqual(e1["id"], "swift-syntax")
                self.assertIsNone(e1.get("cache"))
                self.assertEqual(len(parse_count.read_text().splitlines()), 1)

                # Run 2: warm hit -> skips swiftc completely
                p2 = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=15, check=False)
                self.assertEqual(p2.returncode, 0, p2.stderr)
                e2 = json.loads(p2.stdout)["evidence"]["executions"][0]
                self.assertEqual(e2.get("cache"), "prismd")
                self.assertEqual(len(parse_count.read_text().splitlines()), 1)

                # Run 3: dirty edit to Sample.swift -> cache miss, then Run 4 hits even while dirty!
                swift_file.write_text("let greeting = \"updated\"\n", encoding="utf-8")
                p3 = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=15, check=False)
                self.assertEqual(p3.returncode, 0, p3.stderr)
                self.assertIsNone(json.loads(p3.stdout)["evidence"]["executions"][0].get("cache"))
                self.assertEqual(len(parse_count.read_text().splitlines()), 2)

                p4 = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=15, check=False)
                self.assertEqual(p4.returncode, 0, p4.stderr)
                self.assertEqual(json.loads(p4.stdout)["evidence"]["executions"][0].get("cache"), "prismd")
                self.assertEqual(len(parse_count.read_text().splitlines()), 2)

                # Run 5: toolchain version bump -> cache miss (never serves stale Xcode/Swift verdict)
                ver_file.write_text("Apple Swift version 6.2 (swiftlang-6.2.0)\n", encoding="utf-8")
                p5 = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=15, check=False)
                self.assertEqual(p5.returncode, 0, p5.stderr)
                self.assertIsNone(json.loads(p5.stdout)["evidence"]["executions"][0].get("cache"))
                self.assertEqual(len(parse_count.read_text().splitlines()), 3)
            finally:
                srv.close()


    def test_wave12_periodic_warm_launchagent_warm_all_and_doctor_status(self) -> None:
        import plistlib as _plistlib

        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            root = Path(tmp)
            repo1 = root / "repo1"
            repo2 = root / "repo2"
            repo1.mkdir()
            repo2.mkdir()
            for r in (repo1, repo2):
                subprocess.run(["git", "init", "-q", str(r)], check=True, timeout=10)
                (r / "f.txt").write_text(r.name + "\n", encoding="utf-8")
                subprocess.run(["git", "-C", str(r), "add", "."], check=True, timeout=10)
                subprocess.run(
                    ["git", "-C", str(r), "-c", "user.name=test", "-c", "user.email=t@example.com", "commit", "-q", "-m", "init"],
                    check=True, timeout=10,
                )

            env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "HOME": str(root)}
            warm_plist = root / "com.cmuxterm.hq.prism-warm.plist"
            store = root / "store"

            # Reject unsafe interval bounds
            p_bad = subprocess.run(
                [
                    "bash", str(SETUP_SH), "install-warm-agent",
                    "--repo", str(repo1), "--interval-s", "10", "--dry-run",
                ],
                env=env, capture_output=True, text=True, timeout=10, check=False,
            )
            self.assertNotEqual(p_bad.returncode, 0)

            # Install valid bounded LaunchAgent plist (--no-launchd)
            p_ok = subprocess.run(
                [
                    "bash", str(SETUP_SH), "install-warm-agent",
                    "--repo", str(repo1), "--repo", str(repo2),
                    "--store", str(store), "--log-dir", str(root / "logs"),
                    "--interval-s", "900", "--warm-plist", str(warm_plist),
                    "--no-launchd",
                ],
                env=env, capture_output=True, text=True, timeout=10, check=False,
            )
            self.assertEqual(p_ok.returncode, 0, p_ok.stderr)
            self.assertTrue(warm_plist.is_file())
            parsed = _plistlib.loads(warm_plist.read_bytes())
            self.assertEqual(parsed["Label"], "com.cmuxterm.hq.prism-warm")
            self.assertEqual(parsed["StartInterval"], 900)
            self.assertTrue(parsed["LowPriorityIO"])
            self.assertEqual(parsed["Nice"], 10)
            self.assertEqual(parsed["ProcessType"], "Background")
            self.assertIn("warm-all", parsed["ProgramArguments"])
            self.assertIn(str(repo1.resolve()), parsed["ProgramArguments"])
            self.assertIn(str(repo2.resolve()), parsed["ProgramArguments"])
            self.assertNotIn("token", warm_plist.read_text(encoding="utf-8").lower())

            # warm-all honors CMUX_PRISM_WARM=0 kill switch
            p_off = subprocess.run(
                ["bash", str(SETUP_SH), "warm-all", "--repo", str(repo1), "--store", str(store), "--json"],
                env=dict(env, CMUX_PRISM_WARM="0"), capture_output=True, text=True, timeout=10, check=False,
            )
            self.assertEqual(p_off.returncode, 0, p_off.stderr)
            self.assertTrue(json.loads(p_off.stdout)["skipped"])

            # warm-all skips missing repos cleanly and warms valid repo with fake prism-bench
            fake_bin = root / "bin"
            fake_bin.mkdir()
            tree_hex = "c" * 64
            fake_bench = fake_bin / "prism-bench"
            fake_bench.write_text(
                "\n".join([
                    "#!/bin/sh",
                    "case \"$1\" in",
                    "  ingest-commit) echo '{\"tree\":\"" + tree_hex + "\"}' ;;",
                    "  materialize) mkdir -p \"$4\" && echo ok > \"$4/f.txt\" ;;",
                    "  gc) echo '{\"ok\":true}' ;;",
                    "esac",
                    "",
                ]),
                encoding="utf-8",
            )
            os.chmod(fake_bench, 0o755)
            p_wa = subprocess.run(
                [
                    "bash", str(SETUP_SH), "warm-all",
                    "--repo", str(root / "missing-repo"), "--repo", str(repo1),
                    "--ref", "HEAD", "--store", str(store), "--no-gc", "--json",
                ],
                env=dict(env, PATH=f"{fake_bin}:{env['PATH']}", CMUX_PRISM_APFS_TREE_CACHE="0"),
                capture_output=True, text=True, timeout=15, check=False,
            )
            self.assertEqual(p_wa.returncode, 0, p_wa.stderr)
            wa_out = json.loads(p_wa.stdout)
            self.assertTrue(wa_out["ok"], wa_out)
            self.assertTrue(wa_out["repos"][0]["skipped_missing_repo"])
            self.assertTrue(wa_out["repos"][1]["ok"])

            # uninstall-warm-agent cleans up plist
            p_rm = subprocess.run(
                ["bash", str(SETUP_SH), "uninstall-warm-agent", "--warm-plist", str(warm_plist), "--no-launchd"],
                env=env, capture_output=True, text=True, timeout=10, check=False,
            )
            self.assertEqual(p_rm.returncode, 0, p_rm.stderr)
            self.assertFalse(warm_plist.exists())


    def test_wave13_scoped_localization_cloud_handlers_ac_and_warm_all_timeout(self) -> None:
        import plistlib as _plistlib

        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            root = Path(tmp)
            repo = root / "repo"
            (repo / "scripts/cmux-next").mkdir(parents=True)
            (repo / "plans/cmux-next").mkdir(parents=True)
            (repo / "Packages/macOS/CmuxNext/Sources").mkdir(parents=True)
            (repo / "Resources").mkdir(parents=True)

            loc_runs = root / "loc-runs.txt"
            ch_runs = root / "ch-runs.txt"
            (repo / "scripts/localization_catalog.py").write_text(
                f"with open({str(loc_runs)!r}, 'a') as f: f.write('1\\n')\nprint('loc ok')\n",
                encoding="utf-8",
            )
            (repo / "scripts/localization-allowed-omissions.json").write_text("{}\n", encoding="utf-8")
            (repo / "scripts/localization-plurals.json").write_text("{}\n", encoding="utf-8")
            (repo / "scripts/localization-debt-baseline.json").write_text("{}\n", encoding="utf-8")
            (repo / "Resources/Localizable.xcstrings").write_text('{"strings":{}}\n', encoding="utf-8")

            (repo / "scripts/cmux-next/check-cloud-action-handlers.py").write_text(
                f"with open({str(ch_runs)!r}, 'a') as f: f.write('1\\n')\nprint('ch ok')\n",
                encoding="utf-8",
            )
            (repo / "plans/cmux-next/action-catalog.json").write_text('{"actions":[]}\n', encoding="utf-8")
            (repo / "plans/cmux-next/cloud-actions-without-handler.txt").write_text("# empty\n", encoding="utf-8")
            (repo / "Packages/macOS/CmuxNext/Sources/Handlers.swift").write_text("// handlers\n", encoding="utf-8")
            (repo / "README.md").write_text("v1\n", encoding="utf-8")

            subprocess.run(["git", "init", "-q", str(repo)], check=True, timeout=10)
            subprocess.run(["git", "-C", str(repo), "add", "."], check=True, timeout=10)
            subprocess.run(
                ["git", "-C", str(repo), "-c", "user.name=test", "-c", "user.email=t@example.com", "commit", "-q", "-m", "c0"],
                check=True, timeout=10,
            )
            (repo / "README.md").write_text("v1b\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(repo), "add", "README.md"], check=True, timeout=10)
            subprocess.run(
                ["git", "-C", str(repo), "-c", "user.name=test", "-c", "user.email=t@example.com", "commit", "-q", "-m", "c1"],
                check=True, timeout=10,
            )

            sock = os.path.join(tmp, "prismd.sock")
            srv = _FakePrismd(sock, support_ac_has=True)
            try:
                env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "HOME": str(root), "PRISM_DAEMON_SOCKET": sock}
                cmd = [sys.executable, str(VERIFY_LOCAL_PY), "--repo", str(repo), "--only", "localization", "--only", "cloud-handlers", "--receipt", "-"]

                # Commit 1: cold miss -> runs both
                p1 = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=15, check=False)
                self.assertEqual(p1.returncode, 0, p1.stderr)
                self.assertEqual(len(loc_runs.read_text().splitlines()), 1)
                self.assertEqual(len(ch_runs.read_text().splitlines()), 1)

                # Commit 2 touching ONLY unrelated README.md -> BOTH hit prismd across commits!
                (repo / "README.md").write_text("v2\n", encoding="utf-8")
                subprocess.run(["git", "-C", str(repo), "add", "README.md"], check=True, timeout=10)
                subprocess.run(
                    ["git", "-C", str(repo), "-c", "user.name=test", "-c", "user.email=t@example.com", "commit", "-q", "-m", "c2"],
                    check=True, timeout=10,
                )
                p2 = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=15, check=False)
                self.assertEqual(p2.returncode, 0, p2.stderr)
                execs2 = {e["id"]: e for e in json.loads(p2.stdout)["evidence"]["executions"]}
                self.assertEqual(execs2["localization"].get("cache"), "prismd")
                self.assertEqual(execs2["cloud-handlers"].get("cache"), "prismd")
                self.assertEqual(len(loc_runs.read_text().splitlines()), 1)
                self.assertEqual(len(ch_runs.read_text().splitlines()), 1)

                # Dirty edit to Localizable.xcstrings -> invalidates ONLY localization, cloud-handlers STILL hits!
                (repo / "Resources/Localizable.xcstrings").write_text('{"strings":{"a":{}}}\n', encoding="utf-8")
                p3 = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=15, check=False)
                self.assertEqual(p3.returncode, 0, p3.stderr)
                execs3 = {e["id"]: e for e in json.loads(p3.stdout)["evidence"]["executions"]}
                self.assertIsNone(execs3["localization"].get("cache"))
                self.assertEqual(execs3["cloud-handlers"].get("cache"), "prismd")
                self.assertEqual(len(loc_runs.read_text().splitlines()), 2)
                self.assertEqual(len(ch_runs.read_text().splitlines()), 1)

                # Dirty edit to Packages/macOS/CmuxNext/Sources/Handlers.swift -> invalidates cloud-handlers!
                (repo / "Packages/macOS/CmuxNext/Sources/Handlers.swift").write_text("// updated\n", encoding="utf-8")
                p4 = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=15, check=False)
                self.assertEqual(p4.returncode, 0, p4.stderr)
                execs4 = {e["id"]: e for e in json.loads(p4.stdout)["evidence"]["executions"]}
                self.assertIsNone(execs4["cloud-handlers"].get("cache"))
                self.assertEqual(len(ch_runs.read_text().splitlines()), 2)

                # Verify install-warm-agent --timeout-s propagates into rendered plist and rejects invalid bounds
                p_bad = subprocess.run(
                    ["bash", str(SETUP_SH), "install-warm-agent", "--repo", str(repo), "--timeout-s", "5", "--dry-run"],
                    env=env, capture_output=True, text=True, timeout=10, check=False,
                )
                self.assertNotEqual(p_bad.returncode, 0)
                wp = root / "com.cmuxterm.hq.prism-warm.plist"
                p_wp = subprocess.run(
                    [
                        "bash", str(SETUP_SH), "install-warm-agent",
                        "--repo", str(repo), "--timeout-s", "450",
                        "--warm-plist", str(wp), "--no-launchd",
                    ],
                    env=env, capture_output=True, text=True, timeout=10, check=False,
                )
                self.assertEqual(p_wp.returncode, 0, p_wp.stderr)
                parsed_wp = _plistlib.loads(wp.read_bytes())
                self.assertIn("--timeout-s", parsed_wp["ProgramArguments"])
                self.assertIn("450", parsed_wp["ProgramArguments"])
            finally:
                srv.close()


    def test_wave14_scoped_feature_flags_backend_migrations_and_partial_clone_warm(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            root = Path(tmp)
            repo = root / "repo"
            (repo / "scripts/ci").mkdir(parents=True)
            (repo / "web/app/lib").mkdir(parents=True)
            (repo / "Packages/Shared/Foo").mkdir(parents=True)
            (repo / "backend/db/migrations").mkdir(parents=True)

            ff_count = root / "ff.count"
            bm_count = root / "bm.count"
            (repo / "scripts/ci/cmux_now_epoch.py").write_text("EPOCH = 1\n", encoding="utf-8")
            (repo / "scripts/retired-feature-flags.txt").write_text("# retired\n", encoding="utf-8")
            (repo / "web/app/lib/feature-flags.ts").write_text("export const FEATURE_FLAGS = [];\n", encoding="utf-8")
            (repo / "Packages/Shared/Foo/Flag.swift").write_text("let flag = true\n", encoding="utf-8")
            (repo / "backend/db/migrations/0001_init.sql").write_text("SELECT 1;\n", encoding="utf-8")
            (repo / "README.md").write_text("v1\n", encoding="utf-8")

            (repo / "scripts/lint-feature-flags.py").write_text(
                f"with open({str(ff_count)!r}, 'a') as f: f.write('x\\n')\nprint('flags ok')\n",
                encoding="utf-8",
            )
            (repo / "scripts/check-backend-migration-flow.py").write_text(
                f"with open({str(bm_count)!r}, 'a') as f: f.write('x\\n')\nprint('migrations ok')\n",
                encoding="utf-8",
            )

            subprocess.run(["git", "init", "-q", str(repo)], check=True, timeout=10)
            subprocess.run(["git", "-C", str(repo), "add", "."], check=True, timeout=10)
            subprocess.run(
                ["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "-m", "c1"],
                check=True,
                timeout=10,
            )
            c1_sha = subprocess.run(
                ["git", "-C", str(repo), "rev-parse", "HEAD"],
                capture_output=True, text=True, check=True, timeout=10,
            ).stdout.strip()
            subprocess.run(
                ["git", "-C", str(repo), "update-ref", "refs/remotes/origin/feat-cmux-next", c1_sha],
                check=True, timeout=10,
            )

            sock = os.path.join(tmp, "prismd.sock")
            srv = _FakePrismd(sock, support_ac_has=True)
            try:
                env = {
                    "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
                    "HOME": str(root),
                    "PRISM_DAEMON_SOCKET": sock,
                    "CMUX_NOW_EPOCH": "1767225600",
                }
                # 1. Cold run populates prismd AC for both feature-flags and backend-migrations
                p1 = subprocess.run(
                    [sys.executable, str(VERIFY_LOCAL_PY), "--repo", str(repo), "--only", "feature-flags", "--only", "backend-migrations", "--receipt", "-"],
                    env=env, capture_output=True, text=True, timeout=15, check=False,
                )
                self.assertEqual(p1.returncode, 0, p1.stderr)
                self.assertEqual(len(ff_count.read_text().splitlines()), 1)
                self.assertEqual(len(bm_count.read_text().splitlines()), 1)

                # 2. Unrelated commit hits prismd AC for BOTH checks across commits!
                (repo / "README.md").write_text("v2\n", encoding="utf-8")
                subprocess.run(["git", "-C", str(repo), "add", "README.md"], check=True, timeout=10)
                subprocess.run(
                    ["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "-m", "c2"],
                    check=True,
                    timeout=10,
                )
                p2 = subprocess.run(
                    [sys.executable, str(VERIFY_LOCAL_PY), "--repo", str(repo), "--only", "feature-flags", "--only", "backend-migrations", "--receipt", "-"],
                    env=env, capture_output=True, text=True, timeout=15, check=False,
                )
                self.assertEqual(p2.returncode, 0, p2.stderr)
                execs2 = {e["id"]: e for e in json.loads(p2.stdout)["evidence"]["executions"]}
                self.assertEqual(execs2["feature-flags"].get("cache"), "prismd")
                self.assertEqual(execs2["backend-migrations"].get("cache"), "prismd")
                self.assertEqual(len(ff_count.read_text().splitlines()), 1)
                self.assertEqual(len(bm_count.read_text().splitlines()), 1)

                # 3. Editing a Swift file under Packages/ invalidates feature-flags only
                (repo / "Packages/Shared/Foo/Flag.swift").write_text("let flag = false\n", encoding="utf-8")
                p3 = subprocess.run(
                    [sys.executable, str(VERIFY_LOCAL_PY), "--repo", str(repo), "--only", "feature-flags", "--only", "backend-migrations", "--receipt", "-"],
                    env=env, capture_output=True, text=True, timeout=15, check=False,
                )
                self.assertEqual(p3.returncode, 0, p3.stderr)
                execs3 = {e["id"]: e for e in json.loads(p3.stdout)["evidence"]["executions"]}
                self.assertIsNone(execs3["feature-flags"].get("cache"))
                self.assertEqual(execs3["backend-migrations"].get("cache"), "prismd")
                self.assertEqual(len(ff_count.read_text().splitlines()), 2)
                self.assertEqual(len(bm_count.read_text().splitlines()), 1)

                # 4. Changing CMUX_NOW_EPOCH invalidates feature-flags
                env_later = dict(env, CMUX_NOW_EPOCH="1767312000")
                p4 = subprocess.run(
                    [sys.executable, str(VERIFY_LOCAL_PY), "--repo", str(repo), "--only", "feature-flags", "--receipt", "-"],
                    env=env_later, capture_output=True, text=True, timeout=15, check=False,
                )
                self.assertEqual(p4.returncode, 0, p4.stderr)
                execs4 = {e["id"]: e for e in json.loads(p4.stdout)["evidence"]["executions"]}
                self.assertIsNone(execs4["feature-flags"].get("cache"))
                self.assertEqual(len(ff_count.read_text().splitlines()), 3)

                # 5. Adding a dirty migration file bypasses backend-migrations cache (live gh PR check)
                (repo / "backend/db/migrations/0002_new.sql").write_text("SELECT 2;\n", encoding="utf-8")
                p5 = subprocess.run(
                    [sys.executable, str(VERIFY_LOCAL_PY), "--repo", str(repo), "--only", "backend-migrations", "--receipt", "-"],
                    env=env, capture_output=True, text=True, timeout=15, check=False,
                )
                self.assertEqual(p5.returncode, 0, p5.stderr)
                execs5 = {e["id"]: e for e in json.loads(p5.stdout)["evidence"]["executions"]}
                self.assertIsNone(execs5["backend-migrations"].get("cache"))
                self.assertEqual(len(bm_count.read_text().splitlines()), 2)
                p6 = subprocess.run(
                    [sys.executable, str(VERIFY_LOCAL_PY), "--repo", str(repo), "--only", "backend-migrations", "--receipt", "-"],
                    env=env, capture_output=True, text=True, timeout=15, check=False,
                )
                self.assertEqual(p6.returncode, 0, p6.stderr)
                execs6 = {e["id"]: e for e in json.loads(p6.stdout)["evidence"]["executions"]}
                self.assertIsNone(execs6["backend-migrations"].get("cache"))
                self.assertEqual(len(bm_count.read_text().splitlines()), 3)
            finally:
                srv.close()

            # 6. Partial-clone no-lazy-fetch fast-fail in cmux_worktree prism-warm & prism-local-setup.sh warm-all
            p_repo = root / "partial"
            p_repo.mkdir()
            subprocess.run(["git", "init", "-q", str(p_repo)], check=True, timeout=10)
            (p_repo / "a.txt").write_text("1\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(p_repo), "add", "."], check=True, timeout=10)
            subprocess.run(
                ["git", "-C", str(p_repo), "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "-m", "m1"],
                check=True, timeout=10,
            )
            m1 = subprocess.run(
                ["git", "-C", str(p_repo), "rev-parse", "HEAD"],
                capture_output=True, text=True, check=True, timeout=10,
            ).stdout.strip()
            subprocess.run(["git", "-C", str(p_repo), "update-ref", "refs/remotes/origin/main", m1], check=True, timeout=10)
            (p_repo / "b.txt").write_text("2\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(p_repo), "add", "."], check=True, timeout=10)
            subprocess.run(
                ["git", "-C", str(p_repo), "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "-m", "m2"],
                check=True, timeout=10,
            )
            m2 = subprocess.run(
                ["git", "-C", str(p_repo), "rev-parse", "HEAD"],
                capture_output=True, text=True, check=True, timeout=10,
            ).stdout.strip()
            subprocess.run(["git", "-C", str(p_repo), "config", "remote.origin.promisor", "true"], check=True, timeout=10)
            subprocess.run(["git", "-C", str(p_repo), "config", "remote.origin.partialclonefilter", "blob:none"], check=True, timeout=10)

            env_log = root / "bench-env.log"
            bin_dir = root / "bin"
            bin_dir.mkdir()
            fake_bench = bin_dir / "prism-bench"
            fake_bench.write_text(
                f"""#!/usr/bin/env python3
import json, os, sys
with open({str(env_log)!r}, "a", encoding="utf-8") as fh:
    fh.write(f"{{os.environ.get('GIT_NO_LAZY_FETCH')}}|{{os.environ.get('GIT_TERMINAL_PROMPT')}}|{{sys.argv[1:]}}" + chr(10))
if sys.argv[1] == "ingest-commit":
    if sys.argv[3] == {m1!r}:
        print("prism-bench: git cat-file --batch: unexpected header: a2bd855d794e036f8525d15bbf3a3b6f50a506b0 missing", file=sys.stderr)
        sys.exit(1)
    print(json.dumps({{"tree": "d" * 64}}))
    sys.exit(0)
sys.exit(0)
""",
                encoding="utf-8",
            )
            fake_bench.chmod(0o755)
            store = root / "store"
            w_env = {
                "PATH": f"{bin_dir}:{os.environ.get('PATH', '/usr/bin:/bin')}",
                "HOME": str(root),
                "CMUX_PRISM_APFS_TREE_CACHE": "0",
            }
            p_warm = subprocess.run(
                [
                    "bash", str(SETUP_SH), "warm-all",
                    "--store", str(store),
                    "--repo", str(p_repo),
                    "--ref", "refs/remotes/origin/main",
                    "--ref", "HEAD",
                    "--timeout-s", "30",
                    "--no-gc",
                    "--json",
                ],
                env=w_env, capture_output=True, text=True, timeout=20, check=False,
            )
            self.assertEqual(p_warm.returncode, 0, p_warm.stdout + p_warm.stderr)
            rep = json.loads(p_warm.stdout)
            self.assertTrue(rep["ok"], rep)
            refs = {x["ref"]: x for x in rep["repos"][0]["refs"]}
            self.assertTrue(refs["refs/remotes/origin/main"].get("skipped"))
            self.assertEqual(refs["refs/remotes/origin/main"].get("reason"), "partial_clone_missing_blobs")
            self.assertTrue(refs["HEAD"]["report"]["ingested"])
            self.assertEqual(refs["HEAD"]["commit"], m2)
            for line in env_log.read_text(encoding="utf-8").splitlines():
                self.assertTrue(line.startswith("1|0|"), line)

    def test_wave15_apfs_cow_git_checkout_tree_keyed_ac_run_and_doctor_launchctl(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            root = Path(tmp)
            repo = root / "repo"
            repo.mkdir()
            (repo / "hello.txt").write_text("wave15\n", encoding="utf-8")
            subprocess.run(["git", "init", "-q", str(repo)], check=True, timeout=10)
            subprocess.run(["git", "-C", str(repo), "add", "."], check=True, timeout=10)
            subprocess.run(
                ["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "-m", "c1"],
                check=True,
                timeout=10,
            )
            c1 = subprocess.run(
                ["git", "-C", str(repo), "rev-parse", "HEAD"],
                capture_output=True, text=True, check=True, timeout=10,
            ).stdout.strip()

            # 1. cmux_prism_ac_run hits L1 AC across an empty commit (same HEAD^{tree}, different HEAD SHA)
            sock = os.path.join(tmp, "prismd.sock")
            srv = _FakePrismd(sock, support_ac_has=True)
            try:
                runs = root / "ac-tree.log"
                env = {
                    "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
                    "HOME": str(root),
                    "PRISM_DAEMON_SOCKET": sock,
                }
                cmd_str = (
                    f"set -euo pipefail; source {shlex.quote(str(PRISM_ENV_SH))}; "
                    f"cmux_prism_ac_run --scope w15-tree --repo {shlex.quote(str(repo))} -- "
                    f"""python3 -c "open({str(runs)!r}, 'a').write('x\\n'); print('tree-ok')" """
                )
                p1 = subprocess.run(["bash", "-c", cmd_str], env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=15)
                self.assertEqual(p1.returncode, 0, p1.stderr)
                self.assertEqual(len(runs.read_text().splitlines()), 1)

                # Create an empty commit: HEAD changes, HEAD^{tree} stays identical -> MUST HIT!
                subprocess.run(
                    ["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "--allow-empty", "-q", "-m", "empty"],
                    check=True, timeout=10,
                )
                p2 = subprocess.run(["bash", "-c", cmd_str], env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=15)
                self.assertEqual(p2.returncode, 0, p2.stderr)
                self.assertIn("[prismd-cache hit] w15-tree", p2.stderr)
                self.assertEqual(len(runs.read_text().splitlines()), 1)
            finally:
                srv.close()

            # 2. On macOS, cmux_prism_git_checkout uses pre-warmed apfs-trees/<tree_hash> via cp -cR without calling materialize
            if sys.platform == "darwin":
                store = root / "store"
                tree_hash = "e" * 64
                (store / "trees-by-commit").mkdir(parents=True)
                (store / "trees-by-commit" / c1).write_text(tree_hash + "\n", encoding="utf-8")
                apfs_tree = store / "apfs-trees" / tree_hash
                apfs_tree.mkdir(parents=True)
                (apfs_tree / "hello.txt").write_text("wave15\n", encoding="utf-8")
                (store / "apfs-trees" / f"{tree_hash}.complete").write_text("ok\n", encoding="utf-8")

                bin_dir = root / "bin"
                bin_dir.mkdir()
                fake_bench = bin_dir / "prism-bench"
                fake_bench.write_text(
                    "#!/usr/bin/env python3\nimport sys\n"
                    "if sys.argv[1] == 'materialize':\n    sys.exit(99)\n"
                    "sys.exit(1)\n",
                    encoding="utf-8",
                )
                fake_bench.chmod(0o755)
                dest = root / "wt-apfs"
                co_env = {
                    "PATH": f"{bin_dir}:{os.environ.get('PATH', '/usr/bin:/bin')}",
                    "HOME": str(root),
                    "CMUX_PRISMD_DISABLE": "1",
                }
                co_cmd = (
                    f"set -euo pipefail; source {shlex.quote(str(PRISM_ENV_SH))}; "
                    f"cmux_prism_git_checkout --repo {shlex.quote(str(repo))} --commit {c1} "
                    f"--dest {shlex.quote(str(dest))} --branch w15-apfs-br --store {shlex.quote(str(store))}"
                )
                p_co = subprocess.run(["bash", "-c", co_cmd], env=co_env, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=20)
                self.assertEqual(p_co.returncode, 0, p_co.stdout + p_co.stderr)
                self.assertEqual((dest / "hello.txt").read_text(encoding="utf-8"), "wave15\n")
                self.assertTrue((dest / ".git").is_file())

            # 3. prism-local-setup.sh doctor reports launchctl loaded/last_exit_status and warm-agent remediation
            doc_bin = root / "doc-bin"
            doc_bin.mkdir()
            for tool in ("prism-bench", "prism-attach", "prismd", "prism-artifact"):
                t = doc_bin / tool
                t.write_text(f"#!/bin/sh\necho '{tool} 0.1.0 test'\n", encoding="utf-8")
                t.chmod(0o755)
            fake_launchctl = doc_bin / "launchctl"
            fake_launchctl.write_text(
                "#!/bin/sh\nprintf 'PID\tStatus\tLabel\n4242\t0\tcom.cmuxterm.hq.prismd\n-\t1\tcom.cmuxterm.hq.prism-warm\n'\n",
                encoding="utf-8",
            )
            fake_launchctl.chmod(0o755)
            plist_dir = root / "la"
            plist_dir.mkdir()
            valid_plist = '<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict/></plist>'
            (plist_dir / "com.cmuxterm.hq.prismd.plist").write_text(valid_plist, encoding="utf-8")
            (plist_dir / "com.cmuxterm.hq.prism-warm.plist").write_text(valid_plist, encoding="utf-8")
            doc_sock = os.path.join(tmp, "doc-prismd.sock")
            doc_srv = _FakePrismd(doc_sock, support_ac_has=True)
            try:
                doc_env = {
                    "PATH": f"{doc_bin}:{os.environ.get('PATH', '/usr/bin:/bin')}",
                    "HOME": str(root),
                }
                p_doc = subprocess.run(
                    [
                        "bash", str(SETUP_SH), "doctor",
                        "--bin-dir", str(doc_bin),
                        "--store", str(root / "doc-store"),
                        "--socket", doc_sock,
                        "--plist", str(plist_dir / "com.cmuxterm.hq.prismd.plist"),
                        "--env-dropin", str(root / "env.sh"),
                        "--no-probe-upstream",
                    ],
                    env=doc_env, capture_output=True, text=True, timeout=15, check=False,
                )
                self.assertEqual(p_doc.returncode, 0, p_doc.stdout + p_doc.stderr)
                doc = json.loads(p_doc.stdout)
                if sys.platform == "darwin":
                    self.assertTrue(doc["launch_agent"]["loaded"])
                    self.assertEqual(doc["launch_agent"]["pid"], 4242)
                    self.assertTrue(doc["warm_agent"]["loaded"])
                    self.assertEqual(doc["warm_agent"]["last_exit_status"], 1)
                    self.assertIn("warm-agent.err.log", doc["warm_agent"].get("remediation", ""))
            finally:
                doc_srv.close()

if __name__ == "__main__":
    unittest.main()


