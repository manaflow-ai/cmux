#!/usr/bin/env python3
"""Hermetic + real-binary tests for zig_tarball_prism_cache.py and zig-tarball-r2.sh."""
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
import tempfile
import threading
import time
import unittest

CI_DIR = Path(__file__).resolve().parents[1]
if str(CI_DIR) not in sys.path:
    sys.path.insert(0, str(CI_DIR))

import zig_tarball_prism_cache as ztpc  # noqa: E402

SCRIPT = CI_DIR / "zig-tarball-r2.sh"


class _ThreadingUnixHTTPServer(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
    daemon_threads = True
    allow_reuse_address = True


class _FakePrismd:
    def __init__(self, sock_path: Path, *, fail_status: int | None = None) -> None:
        self.sock_path = sock_path
        self.fail_status = fail_status
        self.store: dict[str, bytes] = {}
        self.put_calls: list[str] = []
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
                with parent._lock:
                    parent.put_calls.append(key)
                    parent.store[key] = raw
                self._send(200, b'{"ok":true}')

        self._server = _ThreadingUnixHTTPServer(str(sock_path), Handler)
        self._thread = threading.Thread(target=self._server.serve_forever, daemon=True, kwargs={"poll_interval": 0.01})
        self._thread.start()

    def close(self) -> None:
        self._server.shutdown()
        self._server.server_close()
        try:
            self.sock_path.unlink(missing_ok=True)
        except OSError:
            pass


def _make_fake_prism_artifact(path: Path) -> None:
    path.write_text(
        """#!/usr/bin/env python3
import hashlib, json, os, shutil, sys
from pathlib import Path

def dir_digest(root: Path):
    h = hashlib.sha256()
    files, total = 0, 0
    for cur, dirs, fnames in os.walk(root):
        dirs.sort()
        for fn in sorted(fnames):
            p = Path(cur) / fn
            rel = p.relative_to(root).as_posix()
            data = p.read_bytes()
            files += 1
            total += len(data)
            h.update(f"{rel}\\0{len(data)}\\0".encode("utf-8"))
            h.update(data)
    return h.hexdigest(), files, total

cmd, args = sys.argv[1], sys.argv[2:]
def opt(name):
    return args[args.index(name) + 1] if name in args else ""

store = Path(opt("--store"))
if cmd == "store":
    target, key, gen = Path(opt("--target")), opt("--key"), opt("--gen")
    cd, files, logical = dir_digest(target)
    mh = hashlib.sha256(f"m:{key}:{cd}".encode("utf-8")).hexdigest()
    snap = store / "manifests" / mh
    if not snap.exists():
        snap.parent.mkdir(parents=True, exist_ok=True)
        shutil.copytree(target, snap)
    (store / "keys").mkdir(parents=True, exist_ok=True)
    meta = {
        "manifest_hash": mh,
        "content_digest": cd,
        "key": key,
        "generation_id": gen,
        "files": files,
        "logical_bytes": logical,
    }
    (store / "keys" / f"{key}.json").write_text(json.dumps(meta))
    (store / "manifests" / f"{mh}.json").write_text(json.dumps(meta))
    print(json.dumps(meta))
    sys.exit(0)

if cmd == "has":
    m, k = opt("--manifest"), opt("--key")
    mp = (store / "manifests" / f"{m}.json") if m else (store / "keys" / f"{k}.json")
    if not mp.is_file():
        print(json.dumps({"present": False}))
        sys.exit(1)
    meta = json.loads(mp.read_text())
    meta["present"] = (store / "manifests" / meta["manifest_hash"]).is_dir()
    print(json.dumps(meta))
    sys.exit(0 if meta["present"] else 1)

if cmd == "materialize":
    m, k, dest = opt("--manifest"), opt("--key"), Path(opt("--dest"))
    mp = (store / "manifests" / f"{m}.json") if m else (store / "keys" / f"{k}.json")
    if not mp.is_file():
        sys.exit(1)
    meta = json.loads(mp.read_text())
    shutil.copytree(store / "manifests" / meta["manifest_hash"], dest, dirs_exist_ok=True)
    print(json.dumps({
        "manifest_hash": meta["manifest_hash"],
        "key": meta["key"],
        "files": meta["files"],
        "bytes_restored": meta["logical_bytes"],
    }))
    sys.exit(0)

sys.exit(2)
""",
        encoding="utf-8",
    )
    path.chmod(0o755)


class ZigTarballPrismCacheTests(unittest.TestCase):
    def test_fetch_r2_warms_prism_cas_next_fetch_skips_r2_and_early_cutoff(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp", prefix="zt-prism-") as td:
            base = Path(td)
            ci = base / "scripts/ci"
            ci.mkdir(parents=True)
            shutil.copy2(SCRIPT, ci / "zig-tarball-r2.sh")
            shutil.copy2(CI_DIR / "zig_tarball_prism_cache.py", ci / "zig_tarball_prism_cache.py")

            name = "zig-aarch64-macos-0.17.0"
            payload = b"fake-zig-tarball-bytes-v1"
            sha = hashlib.sha256(payload).hexdigest()
            (ci / "zig-tarballs.sha256").write_text(f"{sha}  {name}.tar.xz\n", encoding="utf-8")

            key = f"zig-tarball-v2-{name}-{sha[:16]}"
            bucket = base / "bucket" / key
            bucket.mkdir(parents=True)
            (bucket / f"{name}.tar.xz").write_bytes(payload)
            (bucket / f"{name}.tar.xz.minisig").write_text("sig\n", encoding="utf-8")

            r2_log = base / "r2.log"
            r2_log.write_text("", encoding="utf-8")
            (ci / "r2-cache.sh").write_text(
                """#!/usr/bin/env bash
set -euo pipefail
echo "$1 $3" >> "$R2_LOG"
mode="$1" dir="$2" key="$3"
if [[ "$mode" == restore && -d "$BUCKET/$key" ]]; then
  mkdir -p "$dir" && cp -R "$BUCKET/$key/." "$dir/"
fi
""",
                encoding="utf-8",
            )
            (ci / "r2-cache.sh").chmod(0o755)

            fake_art = base / "prism-artifact"
            _make_fake_prism_artifact(fake_art)
            srv = _FakePrismd(base / "prismd.sock")
            self.addCleanup(srv.close)
            store = base / "cas"

            def run_fetch(dest: Path, **extra: str) -> subprocess.CompletedProcess[str]:
                env = {
                    **os.environ,
                    "ZIG_TARBALL_R2_URL": "https://ci-cache-next.cmux.com",
                    "BUCKET": str(base / "bucket"),
                    "R2_LOG": str(r2_log),
                    "CMUX_ZIG_TARBALL_PRISM_STORE": str(store),
                    "PRISM_ARTIFACT_BIN": str(fake_art),
                    "PRISM_DAEMON_SOCKET": str(srv.sock_path),
                    **extra,
                }
                return subprocess.run(
                    ["bash", str(ci / "zig-tarball-r2.sh"), "fetch", name, str(dest)],
                    env=env,
                    capture_output=True,
                    text=True,
                    check=False,
                )

            # 1. Cold fetch hits R2 and auto-warms Prism CAS + prismd L1 AC.
            d1 = base / "out1"
            r1 = run_fetch(d1)
            self.assertEqual(r1.returncode, 0, r1.stdout + r1.stderr)
            self.assertEqual((d1 / f"{name}.tar.xz").read_bytes(), payload)
            self.assertEqual(len(r2_log.read_text().splitlines()), 1)
            self.assertEqual(len(srv.put_calls), 1)

            # 2. Wipe R2 bucket -> second fetch hits Prism CAS without touching R2!
            shutil.rmtree(base / "bucket")
            r2_log.write_text("", encoding="utf-8")
            d2 = base / "out2"
            r2 = run_fetch(d2)
            self.assertEqual(r2.returncode, 0, r2.stdout + r2.stderr)
            self.assertEqual((d2 / f"{name}.tar.xz").read_bytes(), payload)
            self.assertEqual(r2_log.read_text().strip(), "")
            self.assertIn("from Prism CAS", r2.stdout)

            # 3. Zero-copy early cutoff when d2 already has pinned sha256!
            tb = d2 / f"{name}.tar.xz"
            os.utime(tb, (1_700_000_000, 1_700_000_000))
            st1 = tb.stat()
            r3 = run_fetch(d2)
            self.assertEqual(r3.returncode, 0, r3.stdout + r3.stderr)
            self.assertIn("early_cutoff", r3.stdout)
            st2 = tb.stat()
            self.assertEqual(st2.st_ino, st1.st_ino)
            self.assertEqual(st2.st_mtime_ns, st1.st_mtime_ns)

            # 4. Tampered AC receipt rejected -> fails open (miss, exit 0).
            for k in list(srv.store.keys()):
                bad = json.loads(srv.store[k].decode("utf-8"))
                bad["content_digest"] = "0" * 64
                srv.store[k] = json.dumps(bad).encode("utf-8")
            d4 = base / "out4"
            r4 = run_fetch(d4)
            self.assertEqual(r4.returncode, 0)
            self.assertFalse((d4 / f"{name}.tar.xz").exists())

            # 5. Opt-out skips Prism cache cleanly.
            d5 = base / "out5"
            r5 = run_fetch(d5, CMUX_ZIG_TARBALL_NO_PRISM_CACHE="1")
            self.assertEqual(r5.returncode, 0)
            self.assertFalse((d5 / f"{name}.tar.xz").exists())

    def test_real_prism_artifact_and_prismd_end_to_end_when_installed(self) -> None:
        real_art = Path("/opt/cmux/prism/prism-artifact")
        real_prismd = Path("/opt/cmux/prism/prismd")
        if not (real_art.is_file() and os.access(real_art, os.X_OK) and real_prismd.is_file() and os.access(real_prismd, os.X_OK)):
            self.skipTest("real /opt/cmux/prism binaries not installed on this host")

        with tempfile.TemporaryDirectory(dir="/tmp", prefix="zt-real-") as td:
            base = Path(td)
            cas, ac = base / "cas", base / "ac"
            cas.mkdir(); ac.mkdir()
            sock = base / "prismd.sock"
            proc = subprocess.Popen(
                [str(real_prismd), "serve", str(cas), "--read-only", "--socket", str(sock), "--ac-cache-dir", str(ac), "--ac-cache-mb", "16"],
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            )
            self.addCleanup(lambda: (proc.terminate(), proc.wait(timeout=5)))
            for _ in range(50):
                if sock.exists() and ztpc.probe_socket(str(sock)):
                    break
                time.sleep(0.05)

            src = base / "src"
            src.mkdir()
            name = "zig-x86_64-linux-0.17.0"
            data = os.urandom(8 * 1024 * 1024)
            (src / f"{name}.tar.xz").write_bytes(data)
            sha = hashlib.sha256(data).hexdigest()
            env = {"PRISM_ARTIFACT_BIN": str(real_art), "PRISM_DAEMON_SOCKET": str(sock)}
            key = f"zig-tarball-v2-{name}-{sha[:16]}"

            st = ztpc.store_tarball(namespace="Linux-X64", key=key, name=name, pinned_sha256=sha, src_dir=src, store_dir=str(cas), env=env)
            self.assertTrue(st["stored"] and st["ac_written"], st)

            dest = base / "dest"
            r1 = ztpc.restore_tarball(namespace="Linux-X64", key=key, name=name, pinned_sha256=sha, dest_dir=dest, store_dir=str(cas), env=env)
            self.assertTrue(r1["hit"] and not r1["early_cutoff"], r1)
            self.assertEqual(r1["source"], "prismd_ac+cas")
            self.assertEqual((dest / f"{name}.tar.xz").read_bytes(), data)

            r2 = ztpc.restore_tarball(namespace="Linux-X64", key=key, name=name, pinned_sha256=sha, dest_dir=dest, store_dir=str(cas), env=env)
            self.assertTrue(r2["hit"] and r2["early_cutoff"] and r2["bytes_restored"] == 0, r2)


if __name__ == "__main__":
    unittest.main()
