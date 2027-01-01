#!/usr/bin/env python3
"""Hermetic + real-binary tests for acpmux_tree_prism_cache.py and acpmux-tree-cache.sh."""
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

import acpmux_tree_prism_cache as atpc  # noqa: E402

SCRIPT = CI_DIR / "acpmux-tree-cache.sh"
OWN_KEY = "a" * 40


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


class AcpmuxTreePrismCacheTests(unittest.TestCase):
    def _setup_sandbox(self, base: Path) -> tuple[Path, Path, Path, Path]:
        repo = base / "repo"
        (repo / "scripts/ci").mkdir(parents=True)
        (repo / "scripts/cmux-next").mkdir(parents=True)
        shutil.copy2(SCRIPT, repo / "scripts/ci/acpmux-tree-cache.sh")
        shutil.copy2(CI_DIR / "acpmux_tree_prism_cache.py", repo / "scripts/ci/acpmux_tree_prism_cache.py")
        (repo / "scripts/cmux-next/pin-cmux-tui.sh").write_text(
            f'#!/usr/bin/env bash\necho "${{OWN_KEY_OVERRIDE:-{OWN_KEY}}}"\n',
            encoding="utf-8",
        )
        (repo / "scripts/cmux-next/pin-cmux-tui.sh").chmod(0o755)
        r2_log = base / "r2.calls"
        r2_log.write_text("", encoding="utf-8")
        (repo / "scripts/ci/r2-cache.sh").write_text(
            """#!/usr/bin/env bash
set -euo pipefail
echo "$1 $3" >> "$R2_LOG"
mode="$1" dir="$2" key="$3"
if [[ "$mode" == save ]]; then
  [[ -n "${AWS_ACCESS_KEY_ID:-}" ]] || exit 0
  rm -rf "$BUCKET/$key"; mkdir -p "$BUCKET"; cp -R "$dir" "$BUCKET/$key"
else
  [[ -d "$BUCKET/$key" ]] || exit 0
  mkdir -p "$dir"; cp -R "$BUCKET/$key/." "$dir/"
fi
""",
            encoding="utf-8",
        )
        (repo / "scripts/ci/r2-cache.sh").chmod(0o755)

        bin_dir = base / "bin"
        bin_dir.mkdir()
        (bin_dir / "lipo").write_text("#!/usr/bin/env bash\n[[ \"$1\" == -archs ]] && { echo arm64; exit 0; }\nexit 1\n", encoding="utf-8")
        (bin_dir / "lipo").chmod(0o755)
        # Linux compatibility: provide shasum if absent.
        if not shutil.which("shasum"):
            (bin_dir / "shasum").write_text('#!/usr/bin/env bash\nshift 2\nsha256sum "$@"\n', encoding="utf-8")
            (bin_dir / "shasum").chmod(0o755)

        git_env = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
        for args in (["init", "-q"], ["-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "c"]):
            subprocess.run(["git", "-c", "core.hooksPath=/dev/null", *args], cwd=repo, env=git_env, check=True)
        return repo, bin_dir, base / "bucket", r2_log

    def test_save_restore_prism_skips_r2_early_cutoff_and_fail_open(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp", prefix="at-prism-") as td:
            base = Path(td)
            repo, bin_dir, bucket, r2_log = self._setup_sandbox(base)
            fake_art = base / "prism-artifact"
            _make_fake_prism_artifact(fake_art)
            srv = _FakePrismd(base / "prismd.sock")
            self.addCleanup(srv.close)
            store = base / "cas"

            def run_sh(mode: str, target: Path, **extra: str) -> subprocess.CompletedProcess[str]:
                env = {
                    "PATH": f"{bin_dir}:{os.environ.get('PATH', '/usr/bin:/bin')}",
                    "HOME": str(base / "home"),
                    "BUCKET": str(bucket),
                    "R2_LOG": str(r2_log),
                    "RUNNER_TEMP": str(base),
                    "CMUX_NEXT_ACPMUX_ARCHS": "arm64",
                    "CMUX_ACPMUX_TREE_HOST_CACHE": "",
                    "CMUX_ACPMUX_TREE_PRISM_STORE": str(store),
                    "PRISM_ARTIFACT_BIN": str(fake_art),
                    "PRISM_DAEMON_SOCKET": str(srv.sock_path),
                    "GIT_CONFIG_GLOBAL": os.devnull,
                    "GIT_CONFIG_NOSYSTEM": "1",
                    **extra,
                }
                return subprocess.run(
                    ["bash", str(repo / "scripts/ci/acpmux-tree-cache.sh"), mode, str(target)],
                    cwd=str(repo),
                    env=env,
                    capture_output=True,
                    text=True,
                    check=False,
                )

            built = base / "built/acpmux"
            built.parent.mkdir()
            built.write_bytes(b"\xcf\xfa\xed\xfe acpmux-v1")
            built.chmod(0o755)

            # 1. Save without R2 credentials still populates Prism CAS + prismd L1 AC!
            s1 = run_sh("save", built)
            self.assertEqual(s1.returncode, 0, s1.stderr)
            self.assertEqual(len(srv.put_calls), 1)
            self.assertFalse(bucket.exists())

            # 2. Restore with empty bucket & empty host cache hits Prism CAS and skips R2 completely!
            r2_log.write_text("", encoding="utf-8")
            out = base / "out/acpmux"
            r1 = run_sh("restore", out)
            self.assertEqual(r1.returncode, 0, r1.stderr)
            self.assertEqual(out.read_bytes(), built.read_bytes())
            self.assertEqual(r2_log.read_text().strip(), "", "Prism CAS hit must not touch R2!")
            self.assertIn("restored acpmux-v1-", r1.stderr)

            # 3. Output-digest early cutoff preserves inode & mtime when out already matches!
            os.utime(out, (1_700_000_000, 1_700_000_000))
            st1 = out.stat()
            r2 = run_sh("restore", out)
            self.assertEqual(r2.returncode, 0, r2.stderr)
            self.assertIn("early-cutoff", r2.stderr)
            st2 = out.stat()
            self.assertEqual(st2.st_ino, st1.st_ino)
            self.assertEqual(st2.st_mtime_ns, st1.st_mtime_ns)

            # 4. R2 hit warms Prism CAS automatically for subsequent restores!
            key2 = "b" * 40
            s2 = run_sh("save", built, OWN_KEY_OVERRIDE=key2, AWS_ACCESS_KEY_ID="k", CMUX_ACPMUX_TREE_NO_PRISM_CACHE="1")
            self.assertEqual(s2.returncode, 0, s2.stderr)
            r2_log.write_text("", encoding="utf-8")
            out2 = base / "out2/acpmux"
            r_r2 = run_sh("restore", out2, OWN_KEY_OVERRIDE=key2)
            self.assertEqual(r_r2.returncode, 0, r_r2.stderr)
            self.assertIn("restore ", r2_log.read_text())
            # Wipe bucket -> second restore MUST hit warmed Prism CAS without R2!
            shutil.rmtree(bucket)
            r2_log.write_text("", encoding="utf-8")
            out3 = base / "out3/acpmux"
            r_warm = run_sh("restore", out3, OWN_KEY_OVERRIDE=key2)
            self.assertEqual(r_warm.returncode, 0, r_warm.stderr)
            self.assertEqual(r2_log.read_text().strip(), "")
            self.assertEqual(out3.read_bytes(), built.read_bytes())

            # 5. Tampered AC receipt rejected -> fails open (falls through to R2 miss = exit 1).
            for k in list(srv.store.keys()):
                bad = json.loads(srv.store[k].decode("utf-8"))
                bad["content_digest"] = "0" * 64
                srv.store[k] = json.dumps(bad).encode("utf-8")
            r_bad = run_sh("restore", base / "out-bad/acpmux")
            self.assertEqual(r_bad.returncode, 1)

            # 6. Opt-out & HTTP 500 fail open cleanly.
            bad_srv = _FakePrismd(base / "bad.sock", fail_status=500)
            self.addCleanup(bad_srv.close)
            r_500 = run_sh("restore", base / "out-500/acpmux", PRISM_DAEMON_SOCKET=str(bad_srv.sock_path))
            self.assertEqual(r_500.returncode, 0, r_500.stderr)
            r_opt = run_sh("restore", base / "out-opt/acpmux", CMUX_ACPMUX_TREE_NO_PRISM_CACHE="1")
            self.assertEqual(r_opt.returncode, 1)

    def test_real_prism_artifact_and_prismd_end_to_end_when_installed(self) -> None:
        real_art = Path("/opt/cmux/prism/prism-artifact")
        real_prismd = Path("/opt/cmux/prism/prismd")
        if not (real_art.is_file() and os.access(real_art, os.X_OK) and real_prismd.is_file() and os.access(real_prismd, os.X_OK)):
            self.skipTest("real /opt/cmux/prism binaries not installed on this host")

        with tempfile.TemporaryDirectory(dir="/tmp", prefix="at-real-") as td:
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
                if sock.exists() and atpc.probe_socket(str(sock)):
                    break
                time.sleep(0.05)

            entry = base / "entry"
            entry.mkdir()
            payload = b"\xcf\xfa\xed\xfe" + os.urandom(4 * 1024 * 1024)
            (entry / "acpmux").write_bytes(payload)
            (entry / "acpmux").chmod(0o755)
            (entry / "acpmux.sha256").write_text(atpc.sha256_file(entry / "acpmux") + "\n", encoding="utf-8")
            (entry / "tree-key").write_text(OWN_KEY + "\n", encoding="utf-8")

            env = {"PRISM_ARTIFACT_BIN": str(real_art), "PRISM_DAEMON_SOCKET": str(sock)}
            name = f"acpmux-v1-{OWN_KEY}-arm64"
            st = atpc.store_entry(entry_name=name, src_dir=entry, store_dir=str(cas), env=env)
            self.assertTrue(st["stored"] and st["ac_written"], st)

            dest = base / "restored"
            rt = atpc.restore_entry(entry_name=name, dest_dir=dest, store_dir=str(cas), env=env)
            self.assertTrue(rt["hit"], rt)
            self.assertEqual(rt["source"], "prismd_ac+cas")
            self.assertEqual((dest / "acpmux").read_bytes(), payload)


if __name__ == "__main__":
    unittest.main()
