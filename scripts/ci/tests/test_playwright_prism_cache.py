#!/usr/bin/env python3
"""Unit + real prism-artifact/prismd + playwright-install.sh tests for playwright_prism_cache."""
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

import playwright_prism_cache as cache  # noqa: E402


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


def _write_browsers_json(project_dir: Path) -> None:
    p = project_dir / "node_modules" / "playwright-core" / "browsers.json"
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_text(
        json.dumps(
            {
                "browsers": [
                    {"name": "chromium", "revision": "1234"},
                    {"name": "chromium-headless-shell", "revision": "1234"},
                    {"name": "ffmpeg", "revision": "1011"},
                    {"name": "webkit", "revision": "2336", "revisionOverrides": {"ubuntu20.04-x64": "2092"}},
                ]
            }
        ),
        encoding="utf-8",
    )


class PlaywrightPrismCacheTests(unittest.TestCase):
    def test_yield_if_set_disable_and_browsers_json_resolution(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tdp = Path(td)
            sock = tdp / "prismd.sock"
            srv = _FakePrismACServer(str(sock))
            t = threading.Thread(target=srv.serve_forever, daemon=True, kwargs={"poll_interval": 0.01})
            t.start()
            try:
                self.assertEqual(cache.resolve_prismd_socket({"PRISM_DAEMON_SOCKET": ""}), "")
                self.assertEqual(cache.resolve_prismd_socket({"PRISM_DAEMON_SOCKET": str(sock)}), str(sock))
                self.assertEqual(
                    cache.resolve_prismd_socket({"PRISM_DAEMON_SOCKET": str(sock), "CMUX_PLAYWRIGHT_NO_PRISM_CACHE": "1"}),
                    "",
                )
                self.assertEqual(cache.resolve_artifact_store(sock_path="", env={"HOME": td}), "")

                proj = tdp / "proj"
                _write_browsers_json(proj)
                self.assertEqual(
                    cache.resolve_browser_dirs(proj, ["webkit"], env={"CMUX_PLAYWRIGHT_HOST_PLATFORM": "ubuntu24.04-x64"}),
                    ["webkit-2336"],
                )
                self.assertEqual(
                    cache.resolve_browser_dirs(proj, ["webkit"], env={"CMUX_PLAYWRIGHT_HOST_PLATFORM": "ubuntu20.04-x64"}),
                    ["webkit-2092"],
                )
                self.assertEqual(
                    cache.resolve_browser_dirs(proj, ["chromium"], env={"CMUX_PLAYWRIGHT_HOST_PLATFORM": "ubuntu24.04-x64"}),
                    ["chromium-1234", "chromium_headless_shell-1234", "ffmpeg-1011"],
                )
            finally:
                srv.shutdown()
                srv.server_close()

    def test_real_prism_artifact_roundtrip_and_early_cutoff(self) -> None:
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
                _write_browsers_json(proj)
                pw_root1 = tdp / "pw1"
                wk = pw_root1 / "webkit-2336"
                wk.mkdir(parents=True)
                (wk / "INSTALLATION_COMPLETE").write_text("", encoding="utf-8")
                (wk / "pw_run.sh").write_bytes(b"#!/bin/sh\necho webkit\n")
                (wk / "pw_run.sh").chmod(0o755)

                store_dir = tdp / "store"
                env1 = {
                    "PRISM_ARTIFACT_BIN": art_bin,
                    "PRISM_DAEMON_SOCKET": str(sock),
                    "CMUX_PLAYWRIGHT_PRISM_STORE": str(store_dir),
                    "PLAYWRIGHT_BROWSERS_PATH": str(pw_root1),
                    "CMUX_PLAYWRIGHT_HOST_PLATFORM": "linux-ubuntu24.04-x64",
                }
                # 1. Cold store
                s1 = cache.store_browsers(project_dir=proj, browsers=["webkit"], env=env1)
                self.assertTrue(s1["stored"], s1)
                self.assertEqual(srv.puts, 1)

                # 2. Repeat store hits early cutoff
                s2 = cache.store_browsers(project_dir=proj, browsers=["webkit"], env=env1)
                self.assertTrue(s2["stored"], s2)
                self.assertTrue(s2["items"][0]["early_cutoff"], s2)
                self.assertEqual(srv.puts, 1)

                # 3. Warm restore into fresh pw_root2
                pw_root2 = tdp / "pw2"
                env2 = dict(env1, PLAYWRIGHT_BROWSERS_PATH=str(pw_root2))
                r1 = cache.restore_browsers(project_dir=proj, browsers=["webkit"], env=env2)
                self.assertTrue(r1["hit"], r1)
                self.assertFalse(r1["early_cutoff"])
                self.assertEqual(r1["items"][0]["source"], "prismd_ac+cas")
                run_sh = pw_root2 / "webkit-2336" / "pw_run.sh"
                self.assertTrue((pw_root2 / "webkit-2336" / "INSTALLATION_COMPLETE").is_file())
                ino_before = run_sh.stat().st_ino

                # 4. Second restore into unmodified pw_root2 hits Buck2 zero-copy early cutoff
                r2 = cache.restore_browsers(project_dir=proj, browsers=["webkit"], env=env2)
                self.assertTrue(r2["hit"], r2)
                self.assertTrue(r2["early_cutoff"], r2)
                self.assertEqual(r2["items"][0]["bytes_restored"], 0)
                self.assertEqual(run_sh.stat().st_ino, ino_before)
            finally:
                srv.shutdown()
                srv.server_close()

    def test_playwright_install_shell_wrapper_with_real_prismd(self) -> None:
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

                proj = tdp / "proj"
                _write_browsers_json(proj)
                pw_calls = tdp / "pw.calls"
                pw_bin = proj / "node_modules" / ".bin" / "playwright"
                pw_bin.parent.mkdir(parents=True, exist_ok=True)
                pw_bin.write_text(
                    f"""#!/usr/bin/env bash
echo "$@" >> "{pw_calls}"
if [ "${{1:-}}" = "install" ]; then
  mkdir -p "$PLAYWRIGHT_BROWSERS_PATH/webkit-2336"
  touch "$PLAYWRIGHT_BROWSERS_PATH/webkit-2336/INSTALLATION_COMPLETE"
  echo "webkit-bin" > "$PLAYWRIGHT_BROWSERS_PATH/webkit-2336/MiniBrowser"
  exit 0
fi
if [ "${{1:-}}" = "install-deps" ]; then
  exit 0
fi
exit 0
""",
                    encoding="utf-8",
                )
                pw_bin.chmod(0o755)
                # Stub sudo to return non-zero so we exercise the no-sudo path deterministically
                fake_bin = tdp / "bin"
                fake_bin.mkdir()
                (fake_bin / "sudo").write_text("#!/bin/sh\nexit 1\n", encoding="utf-8")
                (fake_bin / "sudo").chmod(0o755)

                env = os.environ.copy()
                env["PATH"] = str(fake_bin) + ":" + env.get("PATH", "")
                env["PRISM_ARTIFACT_BIN"] = art_bin
                env["PRISM_DAEMON_SOCKET"] = str(sock)
                env["CMUX_PLAYWRIGHT_PRISM_STORE"] = str(tdp / "prism-store")
                env["CMUX_PLAYWRIGHT_HOST_PLATFORM"] = "linux-ubuntu24.04-x64"
                env.pop("CMUX_PRISMD_DISABLE", None)
                env.pop("CMUX_PLAYWRIGHT_NO_PRISM_CACHE", None)

                # Run 1 (cold pw1): calls playwright install webkit, stores to Prism CAS
                pw1 = tdp / "pw1"
                r1 = subprocess.run(
                    ["bash", str(CI_DIR / "playwright-install.sh"), "webkit"],
                    cwd=proj,
                    env=dict(env, PLAYWRIGHT_BROWSERS_PATH=str(pw1)),
                    capture_output=True,
                    text=True,
                    check=True,
                )
                calls1 = [line for line in pw_calls.read_text(encoding="utf-8").splitlines() if line.startswith("install ")]
                self.assertEqual(len(calls1), 1, r1.stdout + r1.stderr)

                # Run 2 (fresh pw2): restores from Prism CAS with ZERO playwright install calls!
                pw2 = tdp / "pw2"
                r2 = subprocess.run(
                    ["bash", str(CI_DIR / "playwright-install.sh"), "webkit"],
                    cwd=proj,
                    env=dict(env, PLAYWRIGHT_BROWSERS_PATH=str(pw2)),
                    capture_output=True,
                    text=True,
                    check=True,
                )
                self.assertIn("restored webkit from prism-cas", r2.stdout)
                calls2 = [line for line in pw_calls.read_text(encoding="utf-8").splitlines() if line.startswith("install ")]
                self.assertEqual(len(calls2), 1)
                self.assertEqual((pw2 / "webkit-2336" / "MiniBrowser").read_text(encoding="utf-8"), "webkit-bin\n")
            finally:
                proc.terminate()
                try:
                    proc.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    proc.kill()


if __name__ == "__main__":
    unittest.main()
