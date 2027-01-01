#!/usr/bin/env python3
"""Unit + real prism-artifact/prismd integration tests for chrome_headless_shell_prism_cache."""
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
import zipfile

CI_DIR = Path(__file__).resolve().parents[1]
if str(CI_DIR) not in sys.path:
    sys.path.insert(0, str(CI_DIR))

import chrome_headless_shell_prism_cache as cache  # noqa: E402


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


def _make_fake_shell_tree(root: Path, platform: str = "linux64", payload: bytes = b"#!/bin/sh\necho headless\n") -> Path:
    sub = root / f"chrome-headless-shell-{platform}"
    sub.mkdir(parents=True, exist_ok=True)
    bin_path = sub / "chrome-headless-shell"
    bin_path.write_bytes(payload)
    bin_path.chmod(0o755)
    (sub / "resources.pak").write_bytes(b"pak-data-" * 1024)
    return bin_path


class ChromeHeadlessShellPrismCacheTests(unittest.TestCase):
    def test_yield_if_set_and_disable_flags(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            sock = Path(td) / "prismd.sock"
            srv = _FakePrismACServer(str(sock))
            t = threading.Thread(target=srv.serve_forever, daemon=True, kwargs={"poll_interval": 0.01})
            t.start()
            fake_bin = Path(td) / "prism-artifact"
            fake_bin.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            fake_bin.chmod(0o755)
            try:
                self.assertEqual(cache.resolve_prismd_socket({"PRISM_DAEMON_SOCKET": ""}), "")
                self.assertEqual(cache.resolve_prismd_socket({"PRISM_DAEMON_SOCKET": str(sock)}), str(sock))
                self.assertEqual(
                    cache.resolve_prismd_socket({"PRISM_DAEMON_SOCKET": str(sock), "CMUX_PRISMD_DISABLE": "1"}),
                    "",
                )
                self.assertEqual(
                    cache.resolve_prismd_socket(
                        {"PRISM_DAEMON_SOCKET": str(sock), "CMUX_CHROME_HEADLESS_SHELL_NO_PRISM_CACHE": "1"}
                    ),
                    "",
                )
                self.assertEqual(
                    cache.resolve_prismd_socket({"PRISM_DAEMON_SOCKET": str(sock), "CMUX_PRISM_DAEMON": "off"}),
                    "",
                )
                self.assertEqual(cache.resolve_prism_artifact_bin({"PRISM_ARTIFACT_BIN": ""}), "")
                self.assertEqual(
                    cache.resolve_prism_artifact_bin({"PRISM_ARTIFACT_BIN": str(fake_bin)}),
                    str(fake_bin),
                )
            finally:
                srv.shutdown()
                srv.server_close()

    def test_invalid_coords_rejected(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tdp = Path(td)
            res = cache.restore_shell(version="../bad", platform="linux64", dest_dir=tdp / "d", env={})
            self.assertFalse(res["hit"])
            self.assertEqual(res["reason"], "disabled")
            res2 = cache.store_shell(version="157.0.8103.78", platform="win64", src_dir=tdp, env={})
            self.assertFalse(res2["stored"])
            self.assertEqual(res2["reason"], "disabled")

    def test_store_resolution_precedence(self) -> None:
        self.assertEqual(
            cache.resolve_artifact_store(
                env={
                    "CMUX_CHROME_HEADLESS_SHELL_PRISM_STORE": "/custom/chs",
                    "PRISM_ARTIFACT_STORE": "/other/store",
                    "CMUX_CI_CACHE_DIR": "/ci/cache",
                }
            ),
            "/custom/chs",
        )
        self.assertEqual(
            cache.resolve_artifact_store(env={"CMUX_CI_CACHE_DIR": "/ci/cache"}),
            "/ci/cache/prism-artifacts",
        )

    def test_real_prism_artifact_and_fake_ac_roundtrip_and_early_cutoff(self) -> None:
        art_bin = shutil.which("prism-artifact") or "/opt/cmux/prism/prism-artifact"
        if not os.path.isfile(art_bin) or not os.access(art_bin, os.X_OK):
            self.skipTest("prism-artifact not installed")
        with tempfile.TemporaryDirectory() as td:
            tdp = Path(td)
            sock = tdp / "prismd.sock"
            srv = _FakePrismACServer(str(sock))
            t = threading.Thread(target=srv.serve_forever, daemon=True, kwargs={"poll_interval": 0.01})
            t.start()
            try:
                store_dir = tdp / "store"
                src_dir = tdp / "src-shell"
                dest_dir = tdp / "dest-shell"
                _make_fake_shell_tree(src_dir, "linux64")
                env = {
                    "PRISM_ARTIFACT_BIN": art_bin,
                    "PRISM_DAEMON_SOCKET": str(sock),
                    "CMUX_CHROME_HEADLESS_SHELL_PRISM_STORE": str(store_dir),
                }

                # 1. Cold miss
                miss = cache.restore_shell(version="157.0.8103.78", platform="linux64", dest_dir=dest_dir, env=env)
                self.assertFalse(miss["hit"])

                # 2. Cold store populates CAS + AC
                stored = cache.store_shell(version="157.0.8103.78", platform="linux64", src_dir=src_dir, env=env)
                self.assertTrue(stored["stored"], stored)
                self.assertTrue(stored["ac_written"], stored)
                self.assertFalse(stored["early_cutoff"])
                self.assertEqual(srv.puts, 1)

                # 3. Second store with identical content hits output-digest early cutoff
                stored2 = cache.store_shell(version="157.0.8103.78", platform="linux64", src_dir=src_dir, env=env)
                self.assertTrue(stored2["stored"], stored2)
                self.assertTrue(stored2["early_cutoff"], stored2)
                self.assertEqual(srv.puts, 1)

                # 4. Warm restore into fresh dest materializes from prismd AC + CAS
                restored = cache.restore_shell(version="157.0.8103.78", platform="linux64", dest_dir=dest_dir, env=env)
                self.assertTrue(restored["hit"], restored)
                self.assertFalse(restored["early_cutoff"])
                self.assertEqual(restored["source"], "prismd_ac+cas")
                dest_bin = cache.shell_binary_path(dest_dir, "linux64")
                self.assertTrue(dest_bin.is_file() and os.access(dest_bin, os.X_OK))
                inode_before = dest_bin.stat().st_ino

                # 5. Second restore into existing dest hits Buck2 zero-copy early cutoff (inode preserved)
                cutoff = cache.restore_shell(version="157.0.8103.78", platform="linux64", dest_dir=dest_dir, env=env)
                self.assertTrue(cutoff["hit"], cutoff)
                self.assertTrue(cutoff["early_cutoff"], cutoff)
                self.assertEqual(cutoff["source"], "early_cutoff")
                self.assertEqual(cutoff["bytes_restored"], 0)
                self.assertEqual(dest_bin.stat().st_ino, inode_before)

                # 6. Tampered AC receipt bin_sha256 is rejected without clobbering dest
                bad_dest = tdp / "tamper-dest"
                digest = cache.ac_digest_for("157.0.8103.78", "linux64")
                key_path = f"/v1/ac/{cache.PRISM_AC_SCOPE}/{digest}"
                tampered = json.loads(srv.store[key_path].decode("utf-8"))
                tampered["bin_sha256"] = "0" * 64
                srv.store[key_path] = json.dumps(tampered).encode("utf-8")
                bad = cache.restore_shell(version="157.0.8103.78", platform="linux64", dest_dir=bad_dest, env=env)
                self.assertFalse(bad["hit"])
                self.assertEqual(bad["reason"], "bin_sha256_mismatch")
                self.assertFalse(bad_dest.exists())
            finally:
                srv.shutdown()
                srv.server_close()

    def test_ensure_system_chrome_shell_integration_and_real_prismd(self) -> None:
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

                # Build a fake zip that stub curl serves on cold run.
                zip_src = tdp / "zip-src"
                _make_fake_shell_tree(zip_src, "linux64", b"#!/bin/sh\necho chs-157\n")
                zip_file = tdp / "shell.zip"
                with zipfile.ZipFile(zip_file, "w") as zf:
                    for p in zip_src.rglob("*"):
                        if p.is_file():
                            info = zipfile.ZipInfo(p.relative_to(zip_src).as_posix())
                            info.external_attr = (p.stat().st_mode & 0xFFFF) << 16
                            zf.writestr(info, p.read_bytes())

                fake_bin = tdp / "bin"
                fake_bin.mkdir()
                curl_calls = tdp / "curl.calls"
                (fake_bin / "curl").write_text(
                    f"""#!/usr/bin/env bash
echo "$@" >> "{curl_calls}"
out=""
while [ "$#" -gt 0 ]; do
  if [ "$1" = "-o" ]; then out="$2"; shift 2; continue; fi
  shift
done
cp "{zip_file}" "$out"
""",
                    encoding="utf-8",
                )
                (fake_bin / "curl").chmod(0o755)
                (fake_bin / "google-chrome-stable").write_text(
                    "#!/bin/sh\necho Google Chrome 157.0.8103.78\n", encoding="utf-8"
                )
                (fake_bin / "google-chrome-stable").chmod(0o755)

                cache1 = tdp / "cache1"
                cache2 = tdp / "cache2"
                prism_store = tdp / "prism-store"
                env = os.environ.copy()
                env["PATH"] = f"{fake_bin}:{env.get('PATH', '')}"
                env["PRISM_ARTIFACT_BIN"] = art_bin
                env["PRISM_DAEMON_SOCKET"] = str(sock)
                env["CMUX_CHROME_HEADLESS_SHELL_PRISM_STORE"] = str(prism_store)
                env["GITHUB_ACTIONS"] = "true"
                env.pop("CMUX_PRISMD_DISABLE", None)
                env.pop("CMUX_CHROME_HEADLESS_SHELL_NO_PRISM_CACHE", None)

                # Run 1 (cold cache1): calls curl once, stores into Prism CAS + prismd AC
                env1 = dict(env, CMUX_CI_CACHE_DIR=str(cache1))
                r1 = subprocess.run(
                    ["bash", str(CI_DIR / "ensure-system-chrome.sh")],
                    env=env1,
                    capture_output=True,
                    text=True,
                    check=True,
                )
                self.assertIn(f"CMUX_CHROME_HEADLESS_SHELL={cache1}/chrome-headless-shell-157.0.8103.78/chrome-headless-shell-linux64/chrome-headless-shell", r1.stdout)
                self.assertEqual(len(curl_calls.read_text(encoding="utf-8").splitlines()), 1)

                # Run 2 (fresh empty cache2): restores from Prism CAS with ZERO curl calls!
                env2 = dict(env, CMUX_CI_CACHE_DIR=str(cache2))
                r2 = subprocess.run(
                    ["bash", str(CI_DIR / "ensure-system-chrome.sh")],
                    env=env2,
                    capture_output=True,
                    text=True,
                    check=True,
                )
                self.assertIn(f"CMUX_CHROME_HEADLESS_SHELL={cache2}/chrome-headless-shell-157.0.8103.78/chrome-headless-shell-linux64/chrome-headless-shell", r2.stdout)
                self.assertEqual(len(curl_calls.read_text(encoding="utf-8").splitlines()), 1)
                self.assertTrue((cache2 / "chrome-headless-shell-157.0.8103.78/chrome-headless-shell-linux64/chrome-headless-shell").is_file())
            finally:
                proc.terminate()
                try:
                    proc.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    proc.kill()


if __name__ == "__main__":
    unittest.main()
