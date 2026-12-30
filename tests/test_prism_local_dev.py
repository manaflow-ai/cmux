#!/usr/bin/env python3
"""Unit tests for local macOS Prism dev setup, Rule #0 socket wiring, and checkout fallback."""

from __future__ import annotations

from http.server import BaseHTTPRequestHandler, HTTPServer
import importlib.util
import json
import os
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

    def test_dev_scripts_wire_prism_local_env_and_pass_bash_syntax(self) -> None:
        for rel in (
            "scripts/reload.sh",
            "scripts/ci/guards-local.sh",
            "scripts/setup.sh",
            "scripts/dev/prism-local-setup.sh",
            "scripts/lib/prism-local-env.sh",
        ):
            path = REPO_ROOT / rel
            proc = subprocess.run(["bash", "-n", str(path)], capture_output=True, text=True, timeout=10, check=False)
            self.assertEqual(proc.returncode, 0, f"{rel}: {proc.stderr}")
            if rel in ("scripts/reload.sh", "scripts/ci/guards-local.sh", "scripts/setup.sh"):
                self.assertIn("cmux_prism_export_daemon_socket", path.read_text(encoding="utf-8"))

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
            (repo / "cmux.xcodeproj/project.pbxproj").write_text("// pbxproj\n", encoding="utf-8")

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
                (repo / "cmux.xcodeproj/project.pbxproj").write_text("// pbxproj changed\n", encoding="utf-8")
                r4 = subprocess.run(cmd, env=base_env, capture_output=True, text=True, timeout=15, check=False)
                self.assertEqual(r4.returncode, 0, r4.stderr)
                c4 = _check(json.loads(r4.stdout))
                self.assertNotEqual(c4.get("cache"), "prismd")
                self.assertEqual(len(counter_file.read_text(encoding="utf-8").splitlines()), 3)

                # 5. Failing check is NEVER cached
                (repo / "cmux.xcodeproj/project.pbxproj").write_text("// pbxproj fail case\n", encoding="utf-8")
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

    def test_run_ci_guards_prism_ac_hit_and_safety(self) -> None:
        spec = importlib.util.spec_from_file_location("run_ci_guards_mod", RUN_CI_GUARDS_PY)
        assert spec and spec.loader
        mod = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = mod
        spec.loader.exec_module(mod)

        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            root = Path(tmp)
            repo = root / "repo"
            repo.mkdir()
            subprocess.run(["git", "init", "-q", str(repo)], check=True, timeout=10)
            (repo / "f.txt").write_text("clean\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(repo), "add", "."], check=True, timeout=10)
            subprocess.run(
                ["git", "-C", str(repo), "-c", "user.name=test", "-c", "user.email=t@example.com", "commit", "-q", "-m", "init"],
                check=True,
                timeout=10,
            )
            head_tree = subprocess.check_output(["git", "-C", str(repo), "rev-parse", "HEAD^{tree}"], text=True, timeout=10).strip()

            sock = os.path.join(tmp, "prismd.sock")
            srv = _FakePrismd(sock)
            old_root = mod.ROOT
            try:
                mod.ROOT = repo
                # Rule #0 Yield-If-Set & kill switches on _prism_guard_socket
                self.assertEqual(mod._prism_guard_socket({"PRISM_DAEMON_SOCKET": sock}), sock)
                self.assertEqual(mod._prism_guard_socket({"PRISM_DAEMON_SOCKET": ""}), "")
                self.assertEqual(mod._prism_guard_socket({"CMUX_GUARDS_NO_PRISM_CACHE": "1"}, candidates=(sock,)), "")
                self.assertEqual(mod._prism_guard_socket({"CMUX_PRISMD_DISABLE": "1"}, candidates=(sock,)), "")

                counter = root / "guard-count.txt"
                step = mod.Step(name="Check sample guard", run=f'echo run >> "{counter}"', env={}, working_directory=None)
                unit = mod.Unit(job="ci-guards", group="sample", steps=[step])
                cache_ctx = (sock, head_tree, "")
                base_env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "HOME": str(root)}

                # Cold miss -> executes and caches
                res1 = mod.run_steps(unit, [step], base_env, "", keep_going=False, prism_cache=cache_ctx)
                self.assertEqual(len(res1), 1)
                self.assertTrue(res1[0].ok)
                self.assertFalse(res1[0].cached)
                self.assertEqual(len(counter.read_text(encoding="utf-8").splitlines()), 1)
                self.assertEqual(len(srv.ac_store), 1)

                # Warm hit -> does not re-execute
                res2 = mod.run_steps(unit, [step], base_env, "", keep_going=False, prism_cache=cache_ctx)
                self.assertEqual(len(res2), 1)
                self.assertTrue(res2[0].ok)
                self.assertTrue(res2[0].cached)
                self.assertEqual(len(counter.read_text(encoding="utf-8").splitlines()), 1)

                # Different tree hash -> cache miss
                res3 = mod.run_steps(unit, [step], base_env, "", keep_going=False, prism_cache=(sock, "0" * 40, ""))
                self.assertTrue(res3[0].ok)
                self.assertFalse(res3[0].cached)
                self.assertEqual(len(counter.read_text(encoding="utf-8").splitlines()), 2)

                # Failing step is NEVER cached
                bad_step = mod.Step(name="Failing guard", run="exit 1", env={}, working_directory=None)
                bad_unit = mod.Unit(job="ci-guards", group="sample", steps=[bad_step])
                before_keys = len(srv.ac_store)
                res_fail = mod.run_steps(bad_unit, [bad_step], base_env, "", keep_going=False, prism_cache=cache_ctx)
                self.assertFalse(res_fail[0].ok)
                self.assertFalse(res_fail[0].cached)
                self.assertEqual(len(srv.ac_store), before_keys)
            finally:
                mod.ROOT = old_root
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
                (full_repo / "cmux.xcodeproj").mkdir()
                (full_repo / "cmux.xcodeproj/project.pbxproj").write_text("// v1\n", encoding="utf-8")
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
                (full_repo / "cmux.xcodeproj/project.pbxproj").write_text("// v2\n", encoding="utf-8")
                subprocess.run(["git", "-C", str(full_repo), "add", "."], check=True, timeout=10)
                subprocess.run(
                    ["git", "-C", str(full_repo), "-c", "user.name=t", "-c", "user.email=t@e", "commit", "-q", "-m", "c2"],
                    check=True,
                    timeout=10,
                )
                (full_repo / "cmux.xcodeproj/project.pbxproj").write_text("// v3\n", encoding="utf-8")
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
                (shallow_repo / "cmux.xcodeproj").mkdir()
                (shallow_repo / "cmux.xcodeproj/project.pbxproj").write_text("// v3\n", encoding="utf-8")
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
                (full_repo / "cmux.xcodeproj/project.pbxproj").write_text("// dirty\n", encoding="utf-8")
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
            # Fake prismd + prism-bench + launchctl/plutil shims so `install` runs all the way to trailing `doctor`.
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

    def test_git_checkout_uses_prism_git_index_and_falls_back_cleanly(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            root = Path(tmp)
            repo = root / "repo"
            repo.mkdir()
            subprocess.run(["git", "init", "-q", str(repo)], check=True, timeout=10)
            (repo / "app.txt").write_text("v1\n", encoding="utf-8")
            (repo / "sub").mkdir()
            (repo / "sub" / "run.sh").write_text("#!/bin/sh\necho ok\n", encoding="utf-8")
            os.chmod(repo / "sub" / "run.sh", 0o755)
            subprocess.run(["git", "-C", str(repo), "add", "."], check=True, timeout=10)
            subprocess.run(
                ["git", "-C", str(repo), "-c", "user.name=test", "-c", "user.email=t@example.com", "commit", "-q", "-m", "init"],
                check=True,
                timeout=10,
            )
            sha = subprocess.check_output(["git", "-C", str(repo), "rev-parse", "HEAD"], text=True, timeout=10).strip()

            store = root / "store"
            (store / "trees-by-commit").mkdir(parents=True)
            (store / "trees-by-commit" / sha).write_text("c" * 64 + "\n", encoding="utf-8")

            log_file = root / "bench.log"
            fake_bin = root / "bin"
            fake_bin.mkdir()
            fake_bench = fake_bin / "prism-bench"
            fake_bench.write_text(
                "#!/bin/sh\n"
                f'echo "$*" >> "{log_file}"\n'
                'if [ "$1" = "materialize" ]; then\n'
                f'  mkdir -p "$4" && cp -R "{repo}/." "$4/" && rm -rf "$4/.git"\n'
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

            env = {"PATH": f"{fake_bin}:{os.environ.get('PATH', '/usr/bin:/bin')}", "HOME": str(root)}
            dest_fast = root / "wt-fast"
            p1 = subprocess.run(
                [
                    "bash",
                    "-c",
                    f'set -euo pipefail; source "{PRISM_ENV_SH}"; '
                    f'cmux_prism_git_checkout --repo "{repo}" --commit "{sha}" --dest "{dest_fast}" '
                    f'--branch "feat/git-index-fast" --no-track --store "{store}"',
                ],
                env=env,
                capture_output=True,
                text=True,
                timeout=15,
                check=False,
            )
            self.assertEqual(p1.returncode, 0, p1.stderr)
            self.assertIn("git-index ", log_file.read_text(encoding="utf-8"))
            self.assertEqual(subprocess.check_output(["git", "-C", str(dest_fast), "status", "--porcelain"], text=True).strip(), "")
            self.assertEqual(subprocess.check_output(["git", "-C", str(dest_fast), "diff-files", "--name-only"], text=True).strip(), "")
            self.assertTrue((dest_fast / ".git").is_file())

            dest_fb = root / "wt-git-index-fb"
            p2 = subprocess.run(
                [
                    "bash",
                    "-c",
                    f'set -euo pipefail; source "{PRISM_ENV_SH}"; '
                    f'cmux_prism_git_checkout --repo "{repo}" --commit "{sha}" --dest "{dest_fb}" '
                    f'--branch "feat/git-index-fb" --no-track --store "{store}"',
                ],
                env=dict(env, FAIL_GIT_INDEX="1"),
                capture_output=True,
                text=True,
                timeout=15,
                check=False,
            )
            self.assertEqual(p2.returncode, 0, p2.stderr)
            self.assertEqual(subprocess.check_output(["git", "-C", str(dest_fb), "status", "--porcelain"], text=True).strip(), "")
            self.assertTrue((dest_fb / ".git").is_file())

    def test_verify_local_batch_ac_has_preflight_skips_miss_gets_and_fails_open(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            root = Path(tmp)
            repo = root / "repo"
            (repo / "scripts").mkdir(parents=True)
            (repo / "tests").mkdir(parents=True)
            (repo / "cmux.xcodeproj").mkdir(parents=True)
            (repo / "cmux.xcodeproj/project.pbxproj").write_text("// pbxproj\n", encoding="utf-8")

            c1 = root / "c1.txt"
            c2 = root / "c2.txt"
            s1 = repo / "tests/test_ci_pbxproj_test_wiring.sh"
            s1.write_text(f"#!/bin/sh\necho x >> '{c1}'\necho wiring ok\n", encoding="utf-8")
            os.chmod(s1, 0o755)
            s2 = repo / "scripts/lint-feature-flags.py"
            s2.write_text(
                f"with open({str(c2)!r}, 'a') as f: f.write('x\\n')\nprint('flags ok')\n",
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
                # Warm ONLY test-wiring (1 check -> no batch /has needed).
                p_warm = subprocess.run(
                    [sys.executable, str(VERIFY_LOCAL_PY), "--repo", str(repo), "--only", "test-wiring", "--receipt", "-"],
                    env=env, capture_output=True, text=True, timeout=15, check=False,
                )
                self.assertEqual(p_warm.returncode, 0, p_warm.stderr)
                self.assertEqual(len(srv.ac_store), 1)
                srv.requests.clear()

                # Run BOTH checks: POST /v1/ac/has should run ONCE, and GET /v1/ac/... should run ONLY ONCE (skipping miss GET!).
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

                # Disable /v1/ac/has (404) -> must fail open transparently to direct GET and hit BOTH cached entries!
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

    def test_wave8_git_sync_bench_and_prism_artifact_bin_rule_zero(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            root = Path(tmp)
            # 1. PRISM_ARTIFACT_BIN Rule #0 Yield-If-Set in render-env + bench telemetry
            bin_dir = root / "bin"
            bin_dir.mkdir()
            for tool in ("prism-bench", "prism-attach", "prismd", "prism-artifact"):
                p = bin_dir / tool
                p.write_text(f"#!/bin/sh\necho '{tool} 0.1.0 test'\n", encoding="utf-8")
                os.chmod(p, 0o755)
            store = root / "store"
            (store / "trees-by-commit").mkdir(parents=True)
            (store / "trees-by-commit" / ("a" * 40)).write_text("b" * 64 + "\n", encoding="utf-8")
            (store / "apfs-trees").mkdir(parents=True)
            (store / "apfs-trees" / ("b" * 64 + ".complete")).write_text("b" * 64 + "\n", encoding="utf-8")

            sock = os.path.join(tmp, "prismd.sock")
            srv = _FakePrismd(sock, support_ac_has=True)
            try:
                env_sh = subprocess.check_output(
                    ["bash", str(SETUP_SH), "env", "--socket", sock, "--bin-dir", str(bin_dir)],
                    text=True,
                    timeout=10,
                )
                self.assertIn("PRISM_ARTIFACT_BIN", env_sh)
                # Sourcing dropin exports PRISM_ARTIFACT_BIN when unset, yields when explicit ""
                out_set = subprocess.check_output(
                    ["bash", "-c", f'eval "$1"; printf "%s" "${{PRISM_ARTIFACT_BIN:-}}"', "--", env_sh],
                    env={"PATH": "/usr/bin:/bin", "HOME": str(root)},
                    text=True,
                    timeout=10,
                )
                self.assertEqual(out_set, str(bin_dir / "prism-artifact"))
                out_yield = subprocess.check_output(
                    ["bash", "-c", f'eval "$1"; printf "%s" "${{PRISM_ARTIFACT_BIN:-}}"', "--", env_sh],
                    env={"PATH": "/usr/bin:/bin", "HOME": str(root), "PRISM_ARTIFACT_BIN": ""},
                    text=True,
                    timeout=10,
                )
                self.assertEqual(out_yield, "")

                bench_proc = subprocess.run(
                    ["bash", str(SETUP_SH), "bench", "--bin-dir", str(bin_dir), "--store", str(store), "--socket", sock],
                    capture_output=True,
                    text=True,
                    timeout=10,
                    check=False,
                )
                self.assertEqual(bench_proc.returncode, 0, bench_proc.stderr)
                brep = json.loads(bench_proc.stdout)
                self.assertTrue(brep["ok"], brep)
                self.assertEqual(brep["store"]["cached_commits"], 1)
                self.assertEqual(brep["store"]["apfs_tree_cache_entries"], 1)
                self.assertIsNotNone(brep["daemon"]["health_ms"])
                self.assertIsNotNone(brep["daemon"]["ac_has_1_ms"])
                self.assertIsNotNone(brep["daemon"]["ac_has_10_ms"])
            finally:
                srv.close()

            # 2. cmux_prism_git_sync fast path, dirty-tree guard, and git fallback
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

            (store / "trees-by-commit").mkdir(parents=True, exist_ok=True)
            (store / "trees-by-commit" / sha1).write_text("a" * 64 + "\n", encoding="utf-8")
            dest = root / "wt-sync"
            subprocess.run(["git", "-C", str(repo), "worktree", "add", "--detach", str(dest), sha1], check=True, capture_output=True)
            (dest / "target").mkdir()
            (dest / "target" / "a.o").write_text("keep\n", encoding="utf-8")

            log_file = root / "sync.log"
            fake_bin = root / "sync-bin"
            fake_bin.mkdir()
            fb = fake_bin / "prism-bench"
            fb.write_text(
                "#!/bin/sh\n"
                f'echo "$*" >> "{log_file}"\n'
                'if [ "$1" = "workspace" ]; then\n'
                '  if [ "${FAIL_SYNC:-0}" = "1" ]; then exit 2; fi\n'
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
            os.chmod(fb, 0o755)
            senv = {"PATH": f"{fake_bin}:{os.environ.get('PATH', '/usr/bin:/bin')}", "HOME": str(root)}

            p1 = subprocess.run(
                [
                    "bash", "-c",
                    f'set -euo pipefail; source "{PRISM_ENV_SH}"; '
                    f'cmux_prism_git_sync --repo "{repo}" --dest "{dest}" --commit "{sha2}" --preserve target --store "{store}"',
                ],
                env=senv, capture_output=True, text=True, timeout=15, check=False,
            )
            self.assertEqual(p1.returncode, 0, p1.stderr)
            self.assertIn("--sync --preserve .git --preserve target", log_file.read_text(encoding="utf-8"))
            self.assertEqual((dest / "f.txt").read_text(encoding="utf-8"), "v2\n")
            self.assertEqual((dest / "target" / "a.o").read_text(encoding="utf-8"), "keep\n")

            # Dirty tracked edit refused without --force
            (dest / "f.txt").write_text("dirty\n", encoding="utf-8")
            p_dirty = subprocess.run(
                [
                    "bash", "-c",
                    f'set -euo pipefail; source "{PRISM_ENV_SH}"; '
                    f'cmux_prism_git_sync --repo "{repo}" --dest "{dest}" --commit "{sha1}" --store "{store}"',
                ],
                env=senv, capture_output=True, text=True, timeout=15, check=False,
            )
            self.assertNotEqual(p_dirty.returncode, 0)
            (dest / "f.txt").write_text("v2\n", encoding="utf-8")

            # Fallback to plain git on prism-bench failure
            p_fb = subprocess.run(
                [
                    "bash", "-c",
                    f'set -euo pipefail; source "{PRISM_ENV_SH}"; '
                    f'cmux_prism_git_sync --repo "{repo}" --dest "{dest}" --commit "{sha1}" --store "{store}"',
                ],
                env=dict(senv, FAIL_SYNC="1"), capture_output=True, text=True, timeout=15, check=False,
            )
            self.assertEqual(p_fb.returncode, 0, p_fb.stderr)
            self.assertEqual((dest / "f.txt").read_text(encoding="utf-8"), "v1\n")

    def test_verify_local_caches_passing_checks_even_when_sibling_fails_and_gc_prunes_apfs(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            root = Path(tmp)
            repo = root / "repo"
            (repo / "scripts").mkdir(parents=True)
            (repo / "tests").mkdir(parents=True)
            (repo / "cmux.xcodeproj").mkdir(parents=True)
            (repo / "cmux.xcodeproj/project.pbxproj").write_text("// pbxproj\n", encoding="utf-8")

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
                # Run 1: test-wiring PASSES while feature-flags FAILS -> test-wiring MUST still be cached!
                p1 = subprocess.run(
                    [sys.executable, str(VERIFY_LOCAL_PY), "--repo", str(repo), "--only", "test-wiring", "--only", "feature-flags", "--receipt", "-"],
                    env=env, capture_output=True, text=True, timeout=15, check=False,
                )
                self.assertNotEqual(p1.returncode, 0)
                self.assertEqual(len(srv.ac_store), 1, srv.ac_store)

                # Fix feature-flags and re-run: test-wiring MUST hit cache (c1 stays at 1 exec), feature-flags runs & passes!
                fail_flag.unlink()
                p2 = subprocess.run(
                    [sys.executable, str(VERIFY_LOCAL_PY), "--repo", str(repo), "--only", "test-wiring", "--only", "feature-flags", "--receipt", "-"],
                    env=env, capture_output=True, text=True, timeout=15, check=False,
                )
                self.assertEqual(p2.returncode, 0, p2.stderr)
                execs = {e["id"]: e for e in json.loads(p2.stdout)["evidence"]["executions"]}
                self.assertEqual(execs["test-wiring"].get("cache"), "prismd")
                self.assertIsNone(execs["feature-flags"].get("cache"))
                self.assertEqual(len(c1.read_text().splitlines()), 1)
                self.assertEqual(len(c2.read_text().splitlines()), 2)

                # Verify setup gc sweeps stale apfs-trees entries alongside prismd /v1/gc
                store = root / "store"
                apfs_dir = store / "apfs-trees"
                apfs_dir.mkdir(parents=True)
                old_tmp = apfs_dir / ".tmp-orphan"
                old_tmp.mkdir()
                import time as _time
                old_ts = _time.time() - 7200
                os.utime(old_tmp, (old_ts, old_ts))
                p_gc = subprocess.run(
                    ["bash", str(SETUP_SH), "gc", "--socket", sock, "--store", str(store)],
                    env=env, capture_output=True, text=True, timeout=10, check=False,
                )
                self.assertEqual(p_gc.returncode, 0, p_gc.stderr)
                gc_out = json.loads(p_gc.stdout)
                self.assertEqual(gc_out["reclaimed_bytes"], 512)
                self.assertEqual(gc_out["apfs_tree_gc"]["tmp_reaped"], 1)
                self.assertFalse(old_tmp.exists())
            finally:
                srv.close()


    def test_wave10_prism_ac_run_registered_wt_sync_and_bench_l1(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            root = Path(tmp)

            # 1. prism-local-setup.sh bench reports sub-ms ac_l1_hit_ms against _FakePrismd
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

                # 2. cmux_prism_ac_run caches clean-tree check passes in prismd L1 AC, replays stdout,
                #    and bypasses on CMUX_PRISM_AC_RUN=0 or dirty working trees.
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
                check_sh.write_text(
                    f"#!/bin/sh\necho x >> {str(runs_log)!r}\necho 'check ok'\n",
                    encoding="utf-8",
                )
                os.chmod(check_sh, 0o755)

                env = {
                    "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
                    "HOME": str(root),
                    "PRISM_DAEMON_SOCKET": sock,
                }
                cmd_str = f'set -euo pipefail; source "{PRISM_ENV_SH}"; cmux_prism_ac_run --scope test-w10-check --repo "{repo}" -- "{check_sh}"'

                r1 = subprocess.run(["bash", "-c", cmd_str], env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=15)
                self.assertEqual(r1.returncode, 0, r1.stderr)
                self.assertIn("check ok", r1.stdout)
                self.assertEqual(len(runs_log.read_text().splitlines()), 1)

                # Warm hit: command NOT re-run, stdout replayed, [prismd-cache hit] logged on stderr
                r2 = subprocess.run(["bash", "-c", cmd_str], env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=15)
                self.assertEqual(r2.returncode, 0, r2.stderr)
                self.assertIn("check ok", r2.stdout)
                self.assertIn("[prismd-cache hit]", r2.stderr)
                self.assertEqual(len(runs_log.read_text().splitlines()), 1)

                # Opt-out bypasses cache
                r3 = subprocess.run(["bash", "-c", cmd_str], env=dict(env, CMUX_PRISM_AC_RUN="0"), stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=15)
                self.assertEqual(r3.returncode, 0, r3.stderr)
                self.assertEqual(len(runs_log.read_text().splitlines()), 2)

                # Dirty tree bypasses cache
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


if __name__ == "__main__":
    unittest.main()
