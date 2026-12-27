#!/usr/bin/env python3
"""Unit tests for local macOS Prism dev setup, Rule #0 socket wiring, and checkout fallback."""

from __future__ import annotations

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

REPO_ROOT = Path(__file__).resolve().parents[1]
PRISM_ENV_SH = REPO_ROOT / "scripts/lib/prism-local-env.sh"
SETUP_SH = REPO_ROOT / "scripts/dev/prism-local-setup.sh"
VERIFY_LOCAL_PY = REPO_ROOT / "scripts/verify-local.py"


class _FakePrismd:
    def __init__(self, sock_path: str) -> None:
        self.sock_path = sock_path
        self._stop = threading.Event()
        self._sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self._sock.bind(sock_path)
        os.chmod(sock_path, 0o600)
        self._sock.listen(8)
        self._sock.settimeout(0.1)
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
            with conn:
                conn.settimeout(2.0)
                try:
                    data = conn.recv(4096)
                except OSError:
                    continue
                if not data:
                    continue
                first = data.split(b"\r\n", 1)[0].decode("utf-8", errors="replace").split()
                if len(first) < 2:
                    continue
                method, path = first[0], first[1]
                if (method, path) == ("GET", "/health"):
                    body = b'{"ok":true}'
                    status = "200 OK"
                elif (method, path) == ("GET", "/v1/stats"):
                    body = b'{"ac_hits":3,"tree_key_hits":11}'
                    status = "200 OK"
                elif (method, path) == ("POST", "/v1/gc"):
                    body = b'{"reclaimed_bytes":512}'
                    status = "200 OK"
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


if __name__ == "__main__":
    unittest.main()
