#!/usr/bin/env python3
"""Hermetic + real-binary tests for app_ffi_prism_cache.py and app_ffi_linux.py."""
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

import app_ffi_prism_cache as afpc  # noqa: E402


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


def _make_fake_repo(base: Path) -> Path:
    repo = base / "repo"
    for rel in (
        "scripts/ci",
        "scripts/cmux-next",
        "Packages/macOS/CmuxNext",
        "cmux-tui/crates/cmux-app-ffi/src",
        "cmux-tui/crates/cmux-app-ffi/include",
        "cmux-tui/crates/cmux-dep-a/src",
        "cmux-tui/crates/cmux-unrelated/src",
    ):
        (repo / rel).mkdir(parents=True)

    shutil.copy2(CI_DIR / "app_ffi_linux.py", repo / "scripts/ci/app_ffi_linux.py")
    shutil.copy2(CI_DIR / "app_ffi_prism_cache.py", repo / "scripts/ci/app_ffi_prism_cache.py")
    (repo / "scripts/cmux-next/build-app-ffi.sh").write_text(
        '#!/usr/bin/env bash\nheaders_in=(\n  "$crates/cmux-app-ffi/include/ffi.h:CCmuxFFI"\n)\n',
        encoding="utf-8",
    )
    (repo / "cmux-tui/Cargo.toml").write_text(
        '[workspace]\nmembers = ["crates/*"]\n[workspace.dependencies]\ncmux-dep-a = { path = "crates/cmux-dep-a" }\n',
        encoding="utf-8",
    )
    (repo / "cmux-tui/Cargo.lock").write_text("# lock v1\n", encoding="utf-8")
    (repo / "cmux-tui/rust-toolchain.toml").write_text('[toolchain]\nchannel = "1.86.0"\n', encoding="utf-8")
    (repo / "cmux-tui/crates/cmux-app-ffi/Cargo.toml").write_text(
        '[package]\nname = "cmux-app-ffi"\n[dependencies]\ncmux-dep-a = { workspace = true }\n',
        encoding="utf-8",
    )
    (repo / "cmux-tui/crates/cmux-app-ffi/src/lib.rs").write_text("pub extern \"C\" fn f() -> i32 { 1 }\n", encoding="utf-8")
    (repo / "cmux-tui/crates/cmux-app-ffi/include/ffi.h").write_text("int f(void);\n", encoding="utf-8")
    (repo / "cmux-tui/crates/cmux-dep-a/Cargo.toml").write_text('[package]\nname = "cmux-dep-a"\n', encoding="utf-8")
    (repo / "cmux-tui/crates/cmux-dep-a/src/lib.rs").write_text("pub const V: i32 = 1;\n", encoding="utf-8")
    (repo / "cmux-tui/crates/cmux-unrelated/Cargo.toml").write_text('[package]\nname = "cmux-unrelated"\n', encoding="utf-8")
    (repo / "cmux-tui/crates/cmux-unrelated/src/lib.rs").write_text("pub const U: i32 = 1;\n", encoding="utf-8")
    return repo


class AppFfiPrismCacheTests(unittest.TestCase):
    def test_closure_key_isolates_unrelated_crates_and_tracks_transitive_deps(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp", prefix="affi-key-") as td:
            repo = _make_fake_repo(Path(td))
            crate = repo / "cmux-tui/crates/cmux-app-ffi"
            libs = ("gcc_s", "util", "rt", "pthread", "m", "dl", "c")

            k1 = afpc.compute_input_key(repo_root=repo, crate_dir=crate, native_libs=libs, env={}, rustc_version="rustc 1.86.0")
            self.assertIsNotNone(k1)

            # Editing an unrelated crate MUST keep the exact same key!
            (repo / "cmux-tui/crates/cmux-unrelated/src/lib.rs").write_text("pub const U: i32 = 999;\n", encoding="utf-8")
            k2 = afpc.compute_input_key(repo_root=repo, crate_dir=crate, native_libs=libs, env={}, rustc_version="rustc 1.86.0")
            self.assertEqual(k2, k1)

            # Editing a transitive path dependency MUST invalidate the key!
            (repo / "cmux-tui/crates/cmux-dep-a/src/lib.rs").write_text("pub const V: i32 = 2;\n", encoding="utf-8")
            k3 = afpc.compute_input_key(repo_root=repo, crate_dir=crate, native_libs=libs, env={}, rustc_version="rustc 1.86.0")
            self.assertNotEqual(k3, k1)

    def test_e2e_build_miss_hit_early_cutoff_and_fail_open(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp", prefix="affi-e2e-") as td:
            base = Path(td)
            repo = _make_fake_repo(base)
            fake_art = base / "prism-artifact"
            _make_fake_prism_artifact(fake_art)
            srv = _FakePrismd(base / "prismd.sock")
            self.addCleanup(srv.close)

            calls = base / "cargo.calls"
            calls.write_text("", encoding="utf-8")
            fake_bin = base / "bin"
            fake_bin.mkdir()
            (fake_bin / "rustc").write_text("#!/bin/sh\necho 'rustc 1.86.0 (test)'\n", encoding="utf-8")
            (fake_bin / "rustc").chmod(0o755)
            fake_cargo = fake_bin / "cargo"
            fake_cargo.write_text(
                """#!/usr/bin/env bash
echo "$*" >> "$CARGO_CALLS"
mkdir -p "$CARGO_TARGET_DIR/release"
printf '%s' "${FAKE_LIB_BYTES:-libcmux-v1}" > "$CARGO_TARGET_DIR/release/libcmux_app_ffi.a"
echo "note: native-static-libs: -lgcc_s -lutil -lrt -lpthread -lm -ldl -lc" >&2
""",
                encoding="utf-8",
            )
            fake_cargo.chmod(0o755)

            out_dir = base / "out"
            store_dir = base / "cas"

            def run_build(extra_env: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
                env = {
                    "PATH": f"{fake_bin}:{os.environ.get('PATH', '/usr/bin:/bin')}",
                    "HOME": str(base / "home"),
                    "CARGO": str(fake_cargo),
                    "CARGO_CALLS": str(calls),
                    "CMUX_APP_FFI_LINUX_OUT": str(out_dir),
                    "CMUX_APP_FFI_PRISM_STORE": str(store_dir),
                    "PRISM_ARTIFACT_BIN": str(fake_art),
                    "PRISM_DAEMON_SOCKET": str(srv.sock_path),
                }
                if extra_env:
                    env.update(extra_env)
                return subprocess.run(
                    [sys.executable, "-I", str(repo / "scripts/ci/app_ffi_linux.py"), "build"],
                    cwd=str(repo),
                    env=env,
                    capture_output=True,
                    text=True,
                    check=False,
                )

            # 1. Cold build runs cargo once, installs lib, stores in Prism CAS + prismd L1 AC.
            r1 = run_build()
            self.assertEqual(r1.returncode, 0, r1.stderr)
            self.assertEqual(r1.stdout.strip(), str((out_dir / "lib").resolve()))
            self.assertEqual(len(calls.read_text().splitlines()), 1)
            self.assertEqual(len(srv.put_calls), 1)
            lib_file = out_dir / "lib/libcmux_app_ffi.a"
            os.utime(lib_file, (1_700_000_000, 1_700_000_000))
            st1 = lib_file.stat()

            # 2. Warm rebuild on same tree -> Prism CAS hit + early cutoff preserves inode & mtime!
            r2 = run_build()
            self.assertEqual(r2.returncode, 0, r2.stderr)
            self.assertEqual(len(calls.read_text().splitlines()), 1, "Prism hit must skip cargo!")
            self.assertIn("early_cutoff=true", r2.stderr)
            st2 = lib_file.stat()
            self.assertEqual(st2.st_ino, st1.st_ino)
            self.assertEqual(st2.st_mtime_ns, st1.st_mtime_ns)

            # 3. Source comment edit invalidates input key -> cargo runs, emits identical bytes -> early cutoff STILL preserves mtime!
            (repo / "cmux-tui/crates/cmux-app-ffi/src/lib.rs").write_text("// comment\npub extern \"C\" fn f() -> i32 { 1 }\n", encoding="utf-8")
            r3 = run_build()
            self.assertEqual(r3.returncode, 0, r3.stderr)
            self.assertEqual(len(calls.read_text().splitlines()), 2)
            self.assertIn("early cutoff", r3.stderr)
            st3 = lib_file.stat()
            self.assertEqual(st3.st_ino, st1.st_ino)
            self.assertEqual(st3.st_mtime_ns, st1.st_mtime_ns)

            # 4. Fresh output directory (simulating clean runner) hits Prism CAS with ZERO cargo invocation!
            fresh_out = base / "fresh-out"
            r4 = run_build({"CMUX_APP_FFI_LINUX_OUT": str(fresh_out)})
            self.assertEqual(r4.returncode, 0, r4.stderr)
            self.assertEqual(len(calls.read_text().splitlines()), 2, "fresh out dir must restore from Prism CAS without cargo!")
            self.assertEqual((fresh_out / "lib/libcmux_app_ffi.a").read_bytes(), b"libcmux-v1")

            # 5. Tampered AC receipt rejected -> fails open and rebuilds via cargo!
            for k in list(srv.store.keys()):
                bad = json.loads(srv.store[k].decode("utf-8"))
                bad["content_digest"] = "0" * 64
                srv.store[k] = json.dumps(bad).encode("utf-8")
            tamper_out = base / "tamper-out"
            r5 = run_build({"CMUX_APP_FFI_LINUX_OUT": str(tamper_out), "FAKE_LIB_BYTES": "libcmux-v2"})
            self.assertEqual(r5.returncode, 0, r5.stderr)
            self.assertEqual(len(calls.read_text().splitlines()), 3)
            self.assertEqual((tamper_out / "lib/libcmux_app_ffi.a").read_bytes(), b"libcmux-v2")

            # 6. Opt-out & HTTP 500 fail open cleanly.
            bad_srv = _FakePrismd(base / "bad.sock", fail_status=500)
            self.addCleanup(bad_srv.close)
            r6 = run_build({"CMUX_APP_FFI_NO_PRISM_CACHE": "1", "CMUX_APP_FFI_LINUX_OUT": str(base / "opt-out")})
            self.assertEqual(r6.returncode, 0, r6.stderr)
            self.assertEqual(len(calls.read_text().splitlines()), 4)
            r7 = run_build({"PRISM_DAEMON_SOCKET": str(bad_srv.sock_path), "CMUX_APP_FFI_LINUX_OUT": str(base / "err-out")})
            self.assertEqual(r7.returncode, 0, r7.stderr)

    def test_real_prism_artifact_and_prismd_end_to_end_when_installed(self) -> None:
        real_art = Path("/opt/cmux/prism/prism-artifact")
        real_prismd = Path("/opt/cmux/prism/prismd")
        if not (real_art.is_file() and os.access(real_art, os.X_OK) and real_prismd.is_file() and os.access(real_prismd, os.X_OK)):
            self.skipTest("real /opt/cmux/prism binaries not installed on this host")

        with tempfile.TemporaryDirectory(dir="/tmp", prefix="affi-real-") as td:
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
                if sock.exists() and afpc.probe_socket(str(sock)):
                    break
                time.sleep(0.05)

            built = base / "libcmux_app_ffi.a"
            built.write_bytes(b"!<arch>\n" + os.urandom(2 * 1024 * 1024))
            env = {"PRISM_ARTIFACT_BIN": str(real_art), "PRISM_DAEMON_SOCKET": str(sock)}
            libs = ("gcc_s", "util", "rt", "pthread", "m", "dl", "c")

            st = afpc.store_app_ffi(input_key="a" * 64, built_lib=built, native_libs=libs, store_dir=str(cas), env=env)
            self.assertTrue(st["stored"] and st["ac_written"], st)

            out_lib_dir = base / "out-lib"
            r1 = afpc.restore_app_ffi(input_key="a" * 64, lib_dir=out_lib_dir, allowed_native_libs=libs, store_dir=str(cas), env=env)
            self.assertTrue(r1["hit"] and not r1["early_cutoff"], r1)
            self.assertEqual(r1["source"], "prismd_ac+cas")
            self.assertEqual(afpc.sha256_file(out_lib_dir / "libcmux_app_ffi.a"), st["lib_sha256"])

            # Second restore into same dir triggers early cutoff!
            r2 = afpc.restore_app_ffi(input_key="a" * 64, lib_dir=out_lib_dir, allowed_native_libs=libs, store_dir=str(cas), env=env)
            self.assertTrue(r2["hit"] and r2["early_cutoff"], r2)


if __name__ == "__main__":
    unittest.main()
