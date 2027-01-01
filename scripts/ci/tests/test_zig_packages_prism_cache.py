#!/usr/bin/env python3
"""Hermetic + real-binary tests for zig_packages_prism_cache.py and zig-packages-r2.sh."""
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
import time
import unittest

CI_DIR = Path(__file__).resolve().parents[1]
if str(CI_DIR) not in sys.path:
    sys.path.insert(0, str(CI_DIR))

import zig_packages_prism_cache as zppc  # noqa: E402

SCRIPT = CI_DIR / "zig-packages-r2.sh"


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
    deduped = logical if snap.exists() else 0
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
        "new_stored_bytes": logical - deduped,
        "deduped_existing_bytes": deduped,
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
        "cloned_files": meta["files"],
        "reused_files": 0,
    }))
    sys.exit(0)

sys.exit(2)
""",
        encoding="utf-8",
    )
    path.chmod(0o755)


def _make_tar_gz(path: Path, payload: bytes) -> str:
    src = path.with_suffix(".src")
    src.write_bytes(payload)
    with tarfile.open(path, "w:gz") as tf:
        tf.add(src, arcname="pkg.zig")
    src.unlink()
    return hashlib.sha256(path.read_bytes()).hexdigest()


class ZigPackagesPrismCacheTests(unittest.TestCase):
    def test_r2_hit_warms_prism_cas_and_next_restore_skips_r2(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp", prefix="zig-prism-") as td:
            base = Path(td)
            ci = base / "scripts/ci"
            ci.mkdir(parents=True)
            shutil.copy2(SCRIPT, ci / "zig-packages-r2.sh")
            shutil.copy2(CI_DIR / "zig_packages_prism_cache.py", ci / "zig_packages_prism_cache.py")

            r2_log = base / "r2.log"
            r2_log.write_text("", encoding="utf-8")
            bucket = base / "bucket"
            bucket.mkdir()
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

            pkgs = base / "pkgs"
            pkgs.mkdir()
            sha_a = _make_tar_gz(pkgs / "pkgA-1.tar.gz", b"pkg-a-bytes")
            sha_b = _make_tar_gz(pkgs / "pkgB-1.tar.gz", b"pkg-b-bytes")
            lock = base / "zig-packages.lock"
            lock.write_text(
                f"mirror https://example.invalid/zig/\npkgA-1 {sha_a} ghostty https://example.invalid/a -\npkgB-1 {sha_b} ghostty https://example.invalid/b -\n",
                encoding="utf-8",
            )
            lock_sha = hashlib.sha256(lock.read_bytes()).hexdigest()[:16]
            key = f"zig-packages-v1-{lock_sha}"
            shutil.copytree(pkgs, bucket / key)

            fake_art = base / "prism-artifact"
            _make_fake_prism_artifact(fake_art)
            srv = _FakePrismd(base / "prismd.sock")
            self.addCleanup(srv.close)
            store = base / "cas"

            def run_restore(cache_dir: Path, **extra: str) -> subprocess.CompletedProcess[str]:
                env = {
                    **os.environ,
                    "CMUX_ZIG_LOCK": str(lock),
                    "ZIG_PACKAGES_R2_URL": "https://ci-cache-next.cmux.com",
                    "BUCKET": str(bucket),
                    "R2_LOG": str(r2_log),
                    "CMUX_ZIG_PRISM_STORE": str(store),
                    "PRISM_ARTIFACT_BIN": str(fake_art),
                    "PRISM_DAEMON_SOCKET": str(srv.sock_path),
                    **extra,
                }
                return subprocess.run(
                    ["bash", str(ci / "zig-packages-r2.sh"), "restore", str(cache_dir)],
                    env=env,
                    capture_output=True,
                    text=True,
                    check=False,
                )

            # 1. Cold Prism miss -> restores from R2 and auto-warms Prism CAS + prismd L1 AC!
            c1 = base / "cache1"
            r1 = run_restore(c1)
            self.assertEqual(r1.returncode, 0, r1.stdout + r1.stderr)
            self.assertTrue((c1 / "p/pkgA-1.tar.gz").is_file())
            self.assertTrue((c1 / "p/pkgB-1.tar.gz").is_file())
            self.assertEqual(len(r2_log.read_text().splitlines()), 1)
            self.assertEqual(len(srv.put_calls), 1)

            # 2. Wipe R2 bucket -> second restore into fresh cache hits Prism CAS with ZERO R2 calls!
            shutil.rmtree(bucket)
            r2_log.write_text("", encoding="utf-8")
            c2 = base / "cache2"
            r2 = run_restore(c2)
            self.assertEqual(r2.returncode, 0, r2.stdout + r2.stderr)
            self.assertTrue((c2 / "p/pkgA-1.tar.gz").is_file())
            self.assertTrue((c2 / "p/pkgB-1.tar.gz").is_file())
            self.assertEqual(r2_log.read_text().strip(), "", "Prism CAS hit must skip R2!")
            self.assertIn("restored zig-packages-v1-", r2.stdout)

            # 3. Tampered AC receipt rejected -> fails open cleanly (exits 0 with miss message).
            for k in list(srv.store.keys()):
                bad = json.loads(srv.store[k].decode("utf-8"))
                bad["content_digest"] = "0" * 64
                srv.store[k] = json.dumps(bad).encode("utf-8")
            c3 = base / "cache3"
            r3 = run_restore(c3)
            self.assertEqual(r3.returncode, 0, r3.stdout + r3.stderr)
            self.assertFalse((c3 / "p/pkgA-1.tar.gz").exists())

            # 4. Opt-out & HTTP 500 fail open cleanly.
            bad_srv = _FakePrismd(base / "bad.sock", fail_status=500)
            self.addCleanup(bad_srv.close)
            c4 = base / "cache4"
            r4 = run_restore(c4, PRISM_DAEMON_SOCKET=str(bad_srv.sock_path))
            self.assertEqual(r4.returncode, 0, r4.stdout + r4.stderr)
            self.assertTrue((c4 / "p/pkgA-1.tar.gz").is_file())
            c5 = base / "cache5"
            r5 = run_restore(c5, CMUX_ZIG_NO_PRISM_CACHE="1")
            self.assertEqual(r5.returncode, 0)
            self.assertFalse((c5 / "p/pkgA-1.tar.gz").exists())

    def test_real_prism_artifact_dedup_across_lock_bump_when_installed(self) -> None:
        real_art = Path("/opt/cmux/prism/prism-artifact")
        real_prismd = Path("/opt/cmux/prism/prismd")
        if not (real_art.is_file() and os.access(real_art, os.X_OK) and real_prismd.is_file() and os.access(real_prismd, os.X_OK)):
            self.skipTest("real /opt/cmux/prism binaries not installed on this host")

        with tempfile.TemporaryDirectory(dir="/tmp", prefix="zig-real-") as td:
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
                if sock.exists() and zppc.probe_socket(str(sock)):
                    break
                time.sleep(0.05)

            p1, p2 = base / "lock1-pkgs", base / "lock2-pkgs"
            p1.mkdir(); p2.mkdir()
            shared = os.urandom(512 * 1024)
            _make_tar_gz(p1 / "dep1.tar.gz", shared)
            _make_tar_gz(p1 / "dep2.tar.gz", b"v1-only")
            shutil.copy2(p1 / "dep1.tar.gz", p2 / "dep1.tar.gz")
            _make_tar_gz(p2 / "dep2.tar.gz", b"v2-updated")

            env = {"PRISM_ARTIFACT_BIN": str(real_art), "PRISM_DAEMON_SOCKET": str(sock)}
            s1 = zppc.store_packages(lock_key="zig-packages-v1-aaaa", src_dir=p1, store_dir=str(cas), env=env)
            s2 = zppc.store_packages(lock_key="zig-packages-v1-bbbb", src_dir=p2, store_dir=str(cas), env=env)
            self.assertTrue(s1["stored"] and s1["ac_written"], s1)
            self.assertTrue(s2["stored"] and s2["ac_written"], s2)
            self.assertGreater(s2["deduped_existing_bytes"], 400_000, f"expected dep1 dedup across lock bump: {s2}")

            out = base / "restored"
            rt = zppc.restore_packages(lock_key="zig-packages-v1-bbbb", dest_dir=out, store_dir=str(cas), env=env)
            self.assertTrue(rt["hit"], rt)
            self.assertEqual(rt["source"], "prismd_ac+cas")
            self.assertTrue((out / "dep1.tar.gz").is_file() and (out / "dep2.tar.gz").is_file())


if __name__ == "__main__":
    unittest.main()
