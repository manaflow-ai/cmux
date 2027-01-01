#!/usr/bin/env python3
"""Unit + real prism-artifact/prismd + r2-cache.sh integration tests for r2_cache_prism_cache."""
from __future__ import annotations

import http.server
import os
from pathlib import Path
import shutil
import socketserver
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
import unittest

CI_DIR = Path(__file__).resolve().parents[1]
if str(CI_DIR) not in sys.path:
    sys.path.insert(0, str(CI_DIR))

import r2_cache_prism_cache as cache  # noqa: E402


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


class R2CachePrismCacheTests(unittest.TestCase):
    def test_yield_if_set_disable_and_inactive_guard(self) -> None:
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
                    cache.resolve_prismd_socket({"PRISM_DAEMON_SOCKET": str(sock), "CMUX_R2_CACHE_NO_PRISM_CACHE": "1"}),
                    "",
                )
                self.assertEqual(
                    cache.resolve_prismd_socket({"PRISM_DAEMON_SOCKET": str(sock), "CI_CACHE_R2_NO_PRISM_CACHE": "1"}),
                    "",
                )
                self.assertEqual(cache.resolve_prism_artifact_bin({"PRISM_ARTIFACT_BIN": ""}), "")
                self.assertEqual(cache.resolve_prism_artifact_bin({"PRISM_ARTIFACT_BIN": str(fake_bin)}), str(fake_bin))
                # Inactive guard: no explicit store AND no live prismd socket -> returns ""
                self.assertEqual(cache.resolve_artifact_store(sock_path="", env={"HOME": td}), "")
                # Active with live prismd socket -> resolves under HOME/.cache/cmux-ci/prism-artifacts
                self.assertEqual(
                    cache.resolve_artifact_store(sock_path=str(sock), env={"HOME": td}),
                    os.path.join(td, ".cache", "cmux-ci", "prism-artifacts"),
                )
            finally:
                srv.shutdown()
                srv.server_close()

    def test_invalid_coords_rejected(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            res = cache.restore_dir_entry(namespace="../bad", key="k1", dest_dir=Path(td) / "d", env={})
            self.assertFalse(res["hit"])
            self.assertEqual(res["reason"], "disabled")
            res2 = cache.store_dir_entry(namespace="Linux-X64", key="bad key!", src_dir=Path(td), env={})
            self.assertFalse(res2["stored"])
            self.assertEqual(res2["reason"], "disabled")

    def test_real_prism_artifact_roundtrip_zero_pollution_and_early_cutoff(self) -> None:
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
                store_dir = tdp / "store"
                src = tdp / "src"
                (src / "sub").mkdir(parents=True)
                (src / "sub" / "artifact.bin").write_bytes(b"payload-bytes-" * 4096)
                dest = tdp / "dest"
                env = {
                    "PRISM_ARTIFACT_BIN": art_bin,
                    "PRISM_DAEMON_SOCKET": str(sock),
                    "CMUX_R2_CACHE_PRISM_STORE": str(store_dir),
                }

                # 1. Cold miss
                self.assertFalse(cache.restore_dir_entry(namespace="Linux-X64", key="bun-v1", dest_dir=dest, env=env)["hit"])

                # 2. Cold store
                s1 = cache.store_dir_entry(namespace="Linux-X64", key="bun-v1", src_dir=src, env=env)
                self.assertTrue(s1["stored"], s1)
                self.assertTrue(s1["ac_written"], s1)
                self.assertFalse(s1["early_cutoff"])
                self.assertEqual(srv.puts, 1)

                # 3. Repeat store hits output-digest early cutoff
                s2 = cache.store_dir_entry(namespace="Linux-X64", key="bun-v1", src_dir=src, env=env)
                self.assertTrue(s2["stored"], s2)
                self.assertTrue(s2["early_cutoff"], s2)
                self.assertEqual(srv.puts, 1)

                # 4. Warm restore into fresh dest leaves ZERO extra dotfiles inside dest
                r1 = cache.restore_dir_entry(namespace="Linux-X64", key="bun-v1", dest_dir=dest, env=env)
                self.assertTrue(r1["hit"], r1)
                self.assertFalse(r1["early_cutoff"])
                self.assertEqual(r1["source"], "prismd_ac+cas")
                self.assertEqual(sorted(p.name for p in dest.iterdir()), ["sub"])
                art_file = dest / "sub" / "artifact.bin"
                self.assertEqual(art_file.read_bytes(), (src / "sub" / "artifact.bin").read_bytes())
                ino_before = art_file.stat().st_ino

                # 5. Repeat restore into unmodified dest hits Buck2 zero-copy early cutoff (inode preserved)
                r2 = cache.restore_dir_entry(namespace="Linux-X64", key="bun-v1", dest_dir=dest, env=env)
                self.assertTrue(r2["hit"], r2)
                self.assertTrue(r2["early_cutoff"], r2)
                self.assertEqual(r2["bytes_restored"], 0)
                self.assertEqual(art_file.stat().st_ino, ino_before)

                # 6. Mutating dest invalidates external stamp and re-materializes clean bytes
                art_file.write_bytes(b"corrupted!")
                r3 = cache.restore_dir_entry(namespace="Linux-X64", key="bun-v1", dest_dir=dest, env=env)
                self.assertTrue(r3["hit"], r3)
                self.assertFalse(r3["early_cutoff"])
                self.assertEqual(art_file.read_bytes(), (src / "sub" / "artifact.bin").read_bytes())
            finally:
                srv.shutdown()
                srv.server_close()

    def test_r2_cache_shell_integration_with_real_prismd(self) -> None:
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

                src = tdp / "src"
                (src / "deps").mkdir(parents=True)
                (src / "deps" / "libfoo.rlib").write_bytes(b"rlib-data-" * 8192)
                bucket = tdp / "bucket"
                bucket.mkdir()
                tar_gz = bucket / "k-prism-1.tar.gz"
                with tarfile.open(tar_gz, "w:gz") as tf:
                    tf.add(src / "deps", arcname="deps")

                fake_bin = tdp / "bin"
                fake_bin.mkdir()
                curl_log = tdp / "curl.log"
                (fake_bin / "curl").write_text(
                    f"""#!/usr/bin/env bash
out="" url="" is_head=0
while (($#)); do
  case "$1" in
    -o) out="$2"; shift ;;
    --head|-I|-*I*) is_head=1 ;;
    --retry|--retry-delay|--connect-timeout|--max-time|--speed-limit|--speed-time|-H|-w|--dump-header|-X) shift ;;
    -*) ;;
    *) url="$1" ;;
  esac
  shift
done
[[ "$is_head" == 1 ]] && exit 22
echo "$url" >> "{curl_log}"
f="{bucket}/${{url##*/}}"
[[ -n "$out" && -f "$f" ]] || exit 22
cp "$f" "$out"
""",
                    encoding="utf-8",
                )
                (fake_bin / "curl").chmod(0o755)

                gh_out1 = tdp / "gh_out1"
                gh_out2 = tdp / "gh_out2"
                prism_store = tdp / "prism-store"
                env = os.environ.copy()
                env["PATH"] = str(fake_bin) + ":" + env.get("PATH", "")
                env["RUNNER_OS"] = "Linux"
                env["RUNNER_ARCH"] = "X64"
                env["CI_CACHE_R2_PUBLIC_URL"] = "https://pub.example"
                env["CMUX_LAN_CACHE_SOCKET"] = str(tdp / "no-lan.sock")
                env["PRISM_ARTIFACT_BIN"] = art_bin
                env["PRISM_DAEMON_SOCKET"] = str(sock)
                env["CMUX_R2_CACHE_PRISM_STORE"] = str(prism_store)
                env.pop("CMUX_HOST_OBJECT_CACHE", None)
                env.pop("CMUX_PRISMD_DISABLE", None)
                env.pop("CMUX_R2_CACHE_NO_PRISM_CACHE", None)
                env.pop("CI_CACHE_R2_NO_PRISM_CACHE", None)

                # Run 1 (cold): fetches from R2 once and populates Prism CAS + prismd AC
                d1 = tdp / "dest1"
                r1 = subprocess.run(
                    ["bash", str(CI_DIR / "r2-cache.sh"), "restore", str(d1), "k-prism-1"],
                    env=dict(env, GITHUB_OUTPUT=str(gh_out1)),
                    capture_output=True,
                    text=True,
                    check=True,
                )
                self.assertIn("r2-cache: restored k-prism-1", r1.stdout)
                cold_calls = len(curl_log.read_text(encoding="utf-8").splitlines())
                self.assertGreaterEqual(cold_calls, 1)

                # Run 2 (fresh dest2): hits Prism CAS with ZERO additional R2 downloads!
                d2 = tdp / "dest2"
                r2 = subprocess.run(
                    ["bash", str(CI_DIR / "r2-cache.sh"), "restore", str(d2), "k-prism-1"],
                    env=dict(env, GITHUB_OUTPUT=str(gh_out2)),
                    capture_output=True,
                    text=True,
                    check=True,
                )
                self.assertIn("r2-cache: restored k-prism-1 (prism-cas)", r2.stdout)
                self.assertEqual(len(curl_log.read_text(encoding="utf-8").splitlines()), cold_calls)
                self.assertEqual((d2 / "deps" / "libfoo.rlib").read_bytes(), (src / "deps" / "libfoo.rlib").read_bytes())
                gh2_text = gh_out2.read_text(encoding="utf-8")
                self.assertIn("cache-hit=true", gh2_text)
                self.assertIn("cache-matched-key=k-prism-1", gh2_text)
            finally:
                proc.terminate()
                try:
                    proc.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    proc.kill()


if __name__ == "__main__":
    unittest.main()
