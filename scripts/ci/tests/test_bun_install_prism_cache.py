#!/usr/bin/env python3
"""Unit + real prism-artifact/prismd + bun-install.sh tests for bun_install_prism_cache."""
from __future__ import annotations

import http.server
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

import bun_install_prism_cache as cache  # noqa: E402


class _FakePrismACServer(socketserver.UnixStreamServer):
    allow_reuse_address = True

    def __init__(self, sock_path: str) -> None:
        self.store: dict[str, bytes] = {}
        self.gets = 0
        self.puts = 0
        super().__init__(sock_path, _FakePrismACHandler)


class _FakePrismACHandler(http.server.BaseHTTPRequestHandler):
    def log_message(self, format: str, *args: object) -> None:  # noqa: A002
        return

    def do_GET(self) -> None:  # noqa: N802
        self.server.gets += 1  # type: ignore[attr-defined]
        body = self.server.store.get(self.path)  # type: ignore[attr-defined]
        if body is None:
            self.send_response(404)
            self.end_headers()
            return
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_PUT(self) -> None:  # noqa: N802
        self.server.puts += 1  # type: ignore[attr-defined]
        length = int(self.headers.get("Content-Length", "0"))
        self.server.store[self.path] = self.rfile.read(length)  # type: ignore[attr-defined]
        self.send_response(200)
        self.end_headers()


class BunInstallPrismCacheTests(unittest.TestCase):
    def test_yield_if_set_disable_and_flag_eligibility(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            sock = Path(td) / "prismd.sock"
            srv = _FakePrismACServer(str(sock))
            t = threading.Thread(target=srv.serve_forever, daemon=True, kwargs={"poll_interval": 0.01})
            t.start()
            try:
                self.assertEqual(cache.resolve_prismd_socket({"PRISM_DAEMON_SOCKET": ""}), "")
                self.assertEqual(cache.resolve_prismd_socket({"PRISM_DAEMON_SOCKET": str(sock)}), str(sock))
                self.assertEqual(
                    cache.resolve_prismd_socket({"PRISM_DAEMON_SOCKET": str(sock), "CMUX_BUN_INSTALL_NO_PRISM_CACHE": "1"}),
                    "",
                )
                self.assertEqual(cache.resolve_artifact_store(sock_path="", env={"HOME": td}), "")
                self.assertEqual(cache.normalize_install_flags([]), ["--frozen-lockfile"])
                self.assertEqual(cache.normalize_install_flags(["--frozen-lockfile"]), ["--frozen-lockfile"])
                self.assertIsNone(cache.normalize_install_flags(["--production"]))
                self.assertIsNone(cache.normalize_install_flags(["--frozen-lockfile", "--dry-run"]))
            finally:
                srv.shutdown()
                srv.server_close()

    def test_real_prism_artifact_roundtrip_lockfile_invalidation_and_early_cutoff(self) -> None:
        art_bin = shutil.which("prism-artifact") or "/opt/cmux/prism/prism-artifact"
        if not (os.path.isfile(art_bin) and os.access(art_bin, os.X_OK)):
            self.skipTest("prism-artifact not installed")
        with tempfile.TemporaryDirectory() as td:
            tdp = Path(td)
            sock = tdp / "prismd.sock"
            srv = _FakePrismACServer(str(sock))
            t = threading.Thread(target=srv.serve_forever, daemon=True, kwargs={"poll_interval": 0.01})
            t.start()
            try:
                proj = tdp / "proj"
                proj.mkdir()
                (proj / "package.json").write_text("{\"name\":\"demo\",\"version\":\"1.0.0\"}\n", encoding="utf-8")
                (proj / "bun.lock").write_text("lock-v1\n", encoding="utf-8")
                nm = proj / "node_modules" / "pkg-a"
                nm.mkdir(parents=True)
                (nm / "index.js").write_text("export const x = 1;\n", encoding="utf-8")

                store_dir = tdp / "store"
                env = {
                    "PRISM_ARTIFACT_BIN": art_bin,
                    "PRISM_DAEMON_SOCKET": str(sock),
                    "CMUX_BUN_INSTALL_PRISM_STORE": str(store_dir),
                    "CMUX_BUN_VERSION_OVERRIDE": "1.2.15",
                }

                # 1. Cold store
                s1 = cache.store_node_modules(project_dir=proj, install_args=["--frozen-lockfile"], env=env)
                self.assertTrue(s1["stored"], s1)
                self.assertTrue(s1["ac_written"], s1)
                self.assertFalse(s1["early_cutoff"])
                self.assertEqual(srv.puts, 1)

                # 2. Repeat store hits early cutoff
                s2 = cache.store_node_modules(project_dir=proj, install_args=["--frozen-lockfile"], env=env)
                self.assertTrue(s2["stored"], s2)
                self.assertTrue(s2["early_cutoff"], s2)
                self.assertEqual(srv.puts, 1)

                # 3. Restore into clean project (node_modules removed)
                shutil.rmtree(proj / "node_modules")
                r1 = cache.restore_node_modules(project_dir=proj, install_args=["--frozen-lockfile"], env=env)
                self.assertTrue(r1["hit"], r1)
                self.assertFalse(r1["early_cutoff"])
                self.assertEqual(r1["source"], "prismd_ac+cas")
                idx = proj / "node_modules" / "pkg-a" / "index.js"
                self.assertEqual(idx.read_text(encoding="utf-8"), "export const x = 1;\n")
                ino_before = idx.stat().st_ino

                # 4. Second restore hits Buck2 zero-copy early cutoff (inode preserved)
                r2 = cache.restore_node_modules(project_dir=proj, install_args=["--frozen-lockfile"], env=env)
                self.assertTrue(r2["hit"], r2)
                self.assertTrue(r2["early_cutoff"], r2)
                self.assertEqual(r2["bytes_restored"], 0)
                self.assertEqual(idx.stat().st_ino, ino_before)

                # 5. Lockfile change invalidates cleanly
                (proj / "bun.lock").write_text("lock-v2\n", encoding="utf-8")
                r3 = cache.restore_node_modules(project_dir=proj, install_args=["--frozen-lockfile"], env=env)
                self.assertFalse(r3["hit"])
            finally:
                srv.shutdown()
                srv.server_close()

    def test_bun_install_shell_wrapper_with_real_prismd(self) -> None:
        art_bin = shutil.which("prism-artifact") or "/opt/cmux/prism/prism-artifact"
        prismd = shutil.which("prismd") or "/opt/cmux/prism/prismd"
        if not (os.path.isfile(art_bin) and os.path.isfile(prismd)):
            self.skipTest("prism-artifact or prismd not installed")
        with tempfile.TemporaryDirectory() as td:
            tdp = Path(td)
            cas = tdp / "cas"
            ac = tdp / "ac"
            sock = tdp / "prismd.sock"
            cas.mkdir()
            ac.mkdir()
            proc = subprocess.Popen(
                [prismd, "serve", str(cas), "--read-only", "--socket", str(sock), "--ac-cache-dir", str(ac), "--ac-cache-mb", "16"],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            try:
                for _ in range(100):
                    if sock.exists():
                        break
                    time.sleep(0.02)
                self.assertTrue(sock.exists(), "prismd socket did not start")

                fake_bin = tdp / "bin"
                fake_bin.mkdir()
                bun_calls = tdp / "bun.calls"
                (fake_bin / "bun").write_text(
                    f"""#!/usr/bin/env bash
if [ "${{1:-}}" = "--version" ]; then
  echo "1.2.15"
  exit 0
fi
echo "$@" >> "{bun_calls}"
mkdir -p node_modules/left-pad
echo "module.exports = 42;" > node_modules/left-pad/index.js
""",
                    encoding="utf-8",
                )
                (fake_bin / "bun").chmod(0o755)
                (fake_bin / "curl").write_text("#!/bin/sh\necho HTTP 200 in 0.01s from 127.0.0.1\n", encoding="utf-8")
                (fake_bin / "curl").chmod(0o755)

                proj = tdp / "proj"
                proj.mkdir()
                (proj / "package.json").write_text("{\"name\":\"demo\"}\n", encoding="utf-8")
                (proj / "bun.lock").write_text("v1\n", encoding="utf-8")

                env = os.environ.copy()
                env["PATH"] = str(fake_bin) + ":" + env.get("PATH", "")
                env["PRISM_ARTIFACT_BIN"] = art_bin
                env["PRISM_DAEMON_SOCKET"] = str(sock)
                env["CMUX_BUN_INSTALL_PRISM_STORE"] = str(tdp / "prism-store")
                env.pop("CMUX_PRISMD_DISABLE", None)
                env.pop("CMUX_BUN_INSTALL_NO_PRISM_CACHE", None)

                # Run 1 (cold): invokes bun install once and populates Prism CAS
                r1 = subprocess.run(
                    ["bash", str(CI_DIR / "bun-install.sh"), "--frozen-lockfile"],
                    cwd=proj,
                    env=env,
                    capture_output=True,
                    text=True,
                    check=True,
                )
                self.assertIn("bun-install: installed in", r1.stdout)
                self.assertEqual(len(bun_calls.read_text(encoding="utf-8").splitlines()), 1)

                # Run 2 (clean node_modules): restores from Prism CAS with ZERO bun install invocations!
                shutil.rmtree(proj / "node_modules")
                r2 = subprocess.run(
                    ["bash", str(CI_DIR / "bun-install.sh"), "--frozen-lockfile"],
                    cwd=proj,
                    env=env,
                    capture_output=True,
                    text=True,
                    check=True,
                )
                self.assertIn("bun-install: restored node_modules from prism-cas", r2.stdout)
                self.assertEqual(len(bun_calls.read_text(encoding="utf-8").splitlines()), 1)
                self.assertEqual((proj / "node_modules" / "left-pad" / "index.js").read_text(encoding="utf-8"), "module.exports = 42;\n")
            finally:
                proc.terminate()
                try:
                    proc.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    proc.kill()


if __name__ == "__main__":
    unittest.main()
