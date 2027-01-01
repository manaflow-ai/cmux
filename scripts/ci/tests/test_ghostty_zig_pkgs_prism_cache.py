#!/usr/bin/env python3
"""Unit + real prism-artifact/prismd tests for ghostty_zig_pkgs_prism_cache."""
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

import ghostty_zig_pkgs_prism_cache as cache  # noqa: E402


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


class GhosttyZigPkgsPrismCacheTests(unittest.TestCase):
    def test_yield_if_set_disable_and_zon_hash_extraction(self) -> None:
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
                    cache.resolve_prismd_socket({"PRISM_DAEMON_SOCKET": str(sock), "CMUX_GHOSTTY_ZIG_NO_PRISM_CACHE": "1"}),
                    "",
                )
                self.assertEqual(cache.resolve_artifact_store(sock_path="", env={"HOME": td}), "")

                src = tdp / "ghostty"
                src.mkdir()
                (src / "build.zig.zon").write_text(
                    ".{ .dependencies = .{ .ft = .{ .hash = \"freetype-2.13.2-abcdef1234\" }, .hb = .{ .hash = \"1220deadbeef01234567\" } } }\n",
                    encoding="utf-8",
                )
                self.assertEqual(
                    cache.extract_zon_hashes(src),
                    ["freetype-2.13.2-abcdef1234", "1220deadbeef01234567"],
                )
            finally:
                srv.shutdown()
                srv.server_close()

    def test_real_prism_artifact_and_prismd_roundtrip_and_early_cutoff(self) -> None:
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

                src = tdp / "ghostty"
                src.mkdir()
                h1 = "freetype-2.13.2-abcdef1234"
                h2 = "harfbuzz-9.0.0-fedcba9876"
                (src / "build.zig.zon").write_text(
                    f".{{ .a = .{{ .hash = \"{h1}\" }}, .b = .{{ .hash = \"{h2}\" }} }}\n",
                    encoding="utf-8",
                )
                zcache1 = tdp / "zcache1"
                for h in (h1, h2):
                    d = zcache1 / "p" / h
                    d.mkdir(parents=True)
                    (d / "build.zig").write_text(f"// {h}\n", encoding="utf-8")

                env = {
                    "PRISM_ARTIFACT_BIN": art_bin,
                    "PRISM_DAEMON_SOCKET": str(sock),
                    "CMUX_GHOSTTY_ZIG_PRISM_STORE": str(tdp / "prism-store"),
                }

                # 1. Cold store
                s1 = cache.store_packages(source_dir=src, zig_cache=zcache1, env=env)
                self.assertTrue(s1["stored"], s1)
                self.assertEqual(s1["stored_count"], 2)
                self.assertEqual(s1["early_cutoff_count"], 0)

                # 2. Repeat store hits output-digest early cutoff
                s2 = cache.store_packages(source_dir=src, zig_cache=zcache1, env=env)
                self.assertTrue(s2["stored"], s2)
                self.assertEqual(s2["early_cutoff_count"], 2)

                # 3. Restore into fresh zcache2 (preserving unrelated package in zcache2/p/other!)
                zcache2 = tdp / "zcache2"
                (zcache2 / "p" / "unrelated-pkg-0001").mkdir(parents=True)
                (zcache2 / "p" / "unrelated-pkg-0001" / "keep.txt").write_text("keep\n", encoding="utf-8")
                r1 = cache.restore_packages(source_dir=src, zig_cache=zcache2, env=env)
                self.assertTrue(r1["all_hit"], r1)
                self.assertEqual(r1["restored_count"], 2)
                self.assertEqual(r1["early_cutoff_count"], 0)
                self.assertEqual((zcache2 / "p" / h1 / "build.zig").read_text(encoding="utf-8"), f"// {h1}\n")
                self.assertEqual((zcache2 / "p" / "unrelated-pkg-0001" / "keep.txt").read_text(encoding="utf-8"), "keep\n")

                # 4. Second restore into zcache2 hits Buck2 zero-copy early cutoff (0 bytes restored)
                r2 = cache.restore_packages(source_dir=src, zig_cache=zcache2, env=env)
                self.assertTrue(r2["all_hit"], r2)
                self.assertEqual(r2["early_cutoff_count"], 2)
                self.assertEqual(r2["bytes_restored"], 0)
            finally:
                proc.terminate()
                try:
                    proc.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    proc.kill()


if __name__ == "__main__":
    unittest.main()
