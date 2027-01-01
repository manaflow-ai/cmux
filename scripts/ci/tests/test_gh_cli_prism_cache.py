#!/usr/bin/env python3
"""Unit + end-to-end integration tests for gh_cli_prism_cache and ensure-gh.sh."""
from __future__ import annotations

import hashlib
import http.server
import json
import os
from pathlib import Path
import shutil
import socketserver
import subprocess
import sys
import tarfile
import tempfile
import threading
import unittest

CI_DIR = Path(__file__).resolve().parents[1]
if str(CI_DIR) not in sys.path:
    sys.path.insert(0, str(CI_DIR))

import gh_cli_prism_cache as cache  # noqa: E402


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


def _make_fake_prism_artifact(bin_path: Path) -> None:
    bin_path.write_text(
        """#!/usr/bin/env python3
import hashlib, json, os, shutil, sys
from pathlib import Path

cmd = sys.argv[1]
args = {}
i = 2
while i < len(sys.argv):
    if sys.argv[i].startswith("--"):
        args[sys.argv[i][2:]] = sys.argv[i + 1]
        i += 2
    else:
        i += 1
store = Path(args["store"])
if cmd == "store":
    target = Path(args["target"])
    h = hashlib.sha256()
    for p in sorted(target.rglob("*")):
        if p.is_file() and not p.is_symlink():
            h.update(p.relative_to(target).as_posix().encode())
            h.update(p.read_bytes())
    mh = h.hexdigest()
    snap = store / "snaps" / mh
    if snap.exists():
        shutil.rmtree(snap)
    snap.parent.mkdir(parents=True, exist_ok=True)
    shutil.copytree(target, snap)
    print(json.dumps({"manifest_hash": mh, "content_digest": mh}))
elif cmd == "materialize":
    snap = store / "snaps" / args["manifest"]
    dest = Path(args["dest"])
    if not snap.is_dir():
        sys.exit(2)
    shutil.copytree(snap, dest)
    print(json.dumps({"manifest_hash": args["manifest"], "bytes_restored": 512}))
""",
        encoding="utf-8",
    )
    bin_path.chmod(0o755)


class GhCliPrismCacheTests(unittest.TestCase):
    def test_yield_if_set_and_disable_flags(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            sock = Path(td) / "prismd.sock"
            srv = _FakePrismACServer(str(sock))
            t = threading.Thread(target=srv.serve_forever, daemon=True, kwargs={"poll_interval": 0.01})
            t.start()
            try:
                self.assertEqual(cache.resolve_prismd_socket({"PRISM_DAEMON_SOCKET": ""}), "")
                self.assertEqual(cache.resolve_prismd_socket({"PRISM_DAEMON_SOCKET": str(sock)}), str(sock))
                self.assertEqual(
                    cache.resolve_prismd_socket({"PRISM_DAEMON_SOCKET": str(sock), "CMUX_GH_CLI_NO_PRISM_CACHE": "1"}),
                    "",
                )
                self.assertEqual(
                    cache.resolve_prismd_socket({"PRISM_DAEMON_SOCKET": str(sock), "CMUX_PRISMD_DISABLE": "1"}),
                    "",
                )
                self.assertEqual(cache.resolve_prism_artifact_bin({"PRISM_ARTIFACT_BIN": ""}), "")
            finally:
                srv.shutdown()
                srv.server_close()

    def test_store_restore_early_cutoff_and_archive_sha_isolation(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            sock = tmp / "prismd.sock"
            fake_bin = tmp / "prism-artifact"
            _make_fake_prism_artifact(fake_bin)
            srv = _FakePrismACServer(str(sock))
            t = threading.Thread(target=srv.serve_forever, daemon=True, kwargs={"poll_interval": 0.01})
            t.start()
            try:
                env = {
                    "PRISM_DAEMON_SOCKET": str(sock),
                    "PRISM_ARTIFACT_BIN": str(fake_bin),
                    "PRISM_ARTIFACT_STORE": str(tmp / "cas-store"),
                }
                src_bin = tmp / "src-bin"
                src_bin.mkdir()
                gh_file = src_bin / "gh"
                gh_file.write_text("#!/bin/sh\necho 'gh version 2.105.0'\n", encoding="utf-8")
                gh_file.chmod(0o755)
                sha_good = "a" * 64
                sha_other = "b" * 64

                # Cold store
                st1 = cache.store_gh_cli(
                    version="2.105.0",
                    asset="gh_2.105.0_linux_amd64.tar.gz",
                    archive_sha256=sha_good,
                    bin_dir=src_bin,
                    os_name="linux",
                    arch="x86_64",
                    env=env,
                )
                self.assertTrue(st1["stored"], st1)
                self.assertFalse(st1["early_cutoff"])
                self.assertEqual(srv.puts, 1)

                # Store early cutoff (zero extra PUT)
                st2 = cache.store_gh_cli(
                    version="2.105.0",
                    asset="gh_2.105.0_linux_amd64.tar.gz",
                    archive_sha256=sha_good,
                    bin_dir=src_bin,
                    os_name="linux",
                    arch="x86_64",
                    env=env,
                )
                self.assertTrue(st2["stored"])
                self.assertTrue(st2["early_cutoff"])
                self.assertEqual(srv.puts, 1)

                # Warm CAS restore into clean dir
                dst_bin = tmp / "dst-bin"
                hit1 = cache.restore_gh_cli(
                    version="2.105.0",
                    asset="gh_2.105.0_linux_amd64.tar.gz",
                    archive_sha256=sha_good,
                    bin_dir=dst_bin,
                    os_name="linux",
                    arch="x86_64",
                    env=env,
                )
                self.assertTrue(hit1["hit"], hit1)
                self.assertFalse(hit1["early_cutoff"])
                self.assertEqual(hit1["source"], "prism-cas")
                self.assertTrue(os.access(dst_bin / "gh", os.X_OK))

                # Second restore into same dir hits Buck2 early cutoff
                hit2 = cache.restore_gh_cli(
                    version="2.105.0",
                    asset="gh_2.105.0_linux_amd64.tar.gz",
                    archive_sha256=sha_good,
                    bin_dir=dst_bin,
                    os_name="linux",
                    arch="x86_64",
                    env=env,
                )
                self.assertTrue(hit2["hit"])
                self.assertTrue(hit2["early_cutoff"])
                self.assertEqual(hit2["source"], "prism-l1-ac")

                # Different archive_sha256 misses cleanly (no stale collision)
                miss = cache.restore_gh_cli(
                    version="2.105.0",
                    asset="gh_2.105.0_linux_amd64.tar.gz",
                    archive_sha256=sha_other,
                    bin_dir=tmp / "other-bin",
                    os_name="linux",
                    arch="x86_64",
                    env=env,
                )
                self.assertFalse(miss["hit"])
            finally:
                srv.shutdown()
                srv.server_close()

    def test_ensure_gh_shell_script_end_to_end_prism_hit(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            sock = tmp / "prismd.sock"
            fake_bin = tmp / "prism-artifact"
            _make_fake_prism_artifact(fake_bin)
            srv = _FakePrismACServer(str(sock))
            t = threading.Thread(target=srv.serve_forever, daemon=True, kwargs={"poll_interval": 0.01})
            t.start()
            try:
                # Build a minimal pinned gh tarball matching ensure-gh.sh's Linux x86_64 layout.
                ver = "2.105.0"
                stem = f"gh_{ver}_linux_amd64"
                tar_root = tmp / "tar-src" / stem / "bin"
                tar_root.mkdir(parents=True)
                gh_src = tar_root / "gh"
                gh_src.write_text("#!/bin/sh\necho 'gh version 2.105.0'\n", encoding="utf-8")
                gh_src.chmod(0o755)
                tgz = tmp / f"{stem}.tar.gz"
                with tarfile.open(tgz, "w:gz") as tf:
                    tf.add(tmp / "tar-src" / stem, arcname=stem)
                tgz_sha = hashlib.sha256(tgz.read_bytes()).hexdigest()

                # Fake curl that copies local tgz and logs every call; isolate PATH so no real `gh` is found.
                stubs = tmp / "stubs"
                stubs.mkdir()
                curl_log = tmp / "curl.log"
                (stubs / "curl").write_text(
                    f"""#!/bin/sh
set -eu
out=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    *) shift ;;
  esac
done
echo "curl" >> "{curl_log}"
cp "{tgz}" "$out"
""",
                    encoding="utf-8",
                )
                (stubs / "curl").chmod(0o755)
                # Copy/symlink essential utilities except gh
                for tool in ("uname", "rm", "mkdir", "mv", "cp", "tar", "gzip", "sha256sum", "cut", "dirname", "bash", "python3", "cat"):
                    found = shutil.which(tool)
                    if found:
                        os.symlink(found, stubs / tool)

                script = CI_DIR / "nightly-steps" / "ensure-gh.sh"
                gh_path1 = tmp / "gp1"
                gh_path1.write_text("", encoding="utf-8")
                rt1 = tmp / "rt1"
                rt1.mkdir()
                base_env = {
                    "PATH": str(stubs),
                    "GH_PIN_URL": "https://example.invalid/gh.tar.gz",
                    "GH_PIN_SHA256": tgz_sha,
                    "PRISM_DAEMON_SOCKET": str(sock),
                    "PRISM_ARTIFACT_BIN": str(fake_bin),
                    "PRISM_ARTIFACT_STORE": str(tmp / "cas-store"),
                }

                # First run: downloads via curl, verifies sha256, stores into Prism CAS
                p1 = subprocess.run(
                    ["/bin/bash", str(script)],
                    env={**base_env, "RUNNER_TEMP": str(rt1), "GITHUB_PATH": str(gh_path1)},
                    capture_output=True,
                    text=True,
                    check=False,
                )
                self.assertEqual(p1.returncode, 0, p1.stderr + p1.stdout)
                self.assertEqual(len(curl_log.read_text(encoding="utf-8").splitlines()), 1)

                # Second run in clean RUNNER_TEMP: restores from Prism CAS with ZERO curl calls
                rt2 = tmp / "rt2"
                rt2.mkdir()
                gh_path2 = tmp / "gp2"
                gh_path2.write_text("", encoding="utf-8")
                p2 = subprocess.run(
                    ["/bin/bash", str(script)],
                    env={**base_env, "RUNNER_TEMP": str(rt2), "GITHUB_PATH": str(gh_path2)},
                    capture_output=True,
                    text=True,
                    check=False,
                )
                self.assertEqual(p2.returncode, 0, p2.stderr + p2.stdout)
                self.assertIn("from Prism CAS", p2.stdout)
                self.assertEqual(len(curl_log.read_text(encoding="utf-8").splitlines()), 1)
                self.assertTrue((rt2 / f"pinned-gh-{ver}" / "bin" / "gh").is_file())
                self.assertIn(f"pinned-gh-{ver}/bin", gh_path2.read_text(encoding="utf-8"))
            finally:
                srv.shutdown()
                srv.server_close()


if __name__ == "__main__":
    unittest.main()
