#!/usr/bin/env python3
"""Hermetic + real-binary tests for prism-hydrate-artifacts.{py,sh} and build-web-bundles.sh Prism CAS."""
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

REPO_ROOT = Path(__file__).resolve().parents[1]
DEV_DIR = REPO_ROOT / "scripts" / "dev"
HYDRATE_PY = DEV_DIR / "prism-hydrate-artifacts.py"
HYDRATE_SH = DEV_DIR / "prism-hydrate-artifacts.sh"
SETUP_SH = DEV_DIR / "prism-local-setup.sh"
BUILD_WB_SH = REPO_ROOT / "scripts" / "cmux-next" / "build-web-bundles.sh"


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
        self._thread = threading.Thread(target=self._server.serve_forever, daemon=True)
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

cmd = sys.argv[1]
args = sys.argv[2:]
def opt(name):
    return args[args.index(name) + 1] if name in args else ""

if cmd == "store":
    store, target, key, gen = Path(opt("--store")), Path(opt("--target")), opt("--key"), opt("--gen")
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
    store, m, k = Path(opt("--store")), opt("--manifest"), opt("--key")
    mp = (store / "manifests" / f"{m}.json") if m else (store / "keys" / f"{k}.json")
    if not mp.is_file():
        print(json.dumps({"present": False}))
        sys.exit(1)
    meta = json.loads(mp.read_text())
    meta["present"] = (store / "manifests" / meta["manifest_hash"]).is_dir()
    print(json.dumps(meta))
    sys.exit(0 if meta["present"] else 1)

if cmd == "materialize":
    store, m, k, dest = Path(opt("--store")), opt("--manifest"), opt("--key"), Path(opt("--dest"))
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


def _git(repo: Path, *args: str) -> None:
    subprocess.run(
        ["git", "-C", str(repo), *args],
        env={
            **os.environ,
            "GIT_CONFIG_GLOBAL": os.devnull,
            "GIT_CONFIG_NOSYSTEM": "1",
        },
        capture_output=True,
        check=True,
    )


class PrismHydrateArtifactsTests(unittest.TestCase):
    def test_publish_status_hydrate_ghosttykit_and_acpmux_and_fail_open(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp", prefix="prism-hyd-") as td:
            base = Path(td)
            repo = base / "repo"
            (repo / "scripts").mkdir(parents=True)
            (repo / "cmux-tui").mkdir(parents=True)
            (repo / "ghostty" / "macos").mkdir(parents=True)
            (repo / "cmux-tui" / "Cargo.lock").write_text("# lock v1\n", encoding="utf-8")
            (repo / "scripts" / "ghosttykit-checksums.txt").write_text("", encoding="utf-8")

            # Initialize ghostty git repo so ghosttykit key resolves cleanly.
            _git(repo / "ghostty", "init", "-q")
            (repo / "ghostty" / "README").write_text("ghostty\n", encoding="utf-8")
            _git(repo / "ghostty", "add", "-A")
            _git(repo / "ghostty", "-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-qm", "init")

            fake_bin = base / "prism-artifact"
            _make_fake_prism_artifact(fake_bin)
            srv = _FakePrismd(base / "prismd.sock")
            self.addCleanup(srv.close)
            store = base / "cas"

            env = {
                **os.environ,
                "PRISM_ARTIFACT_BIN": str(fake_bin),
                "PRISM_DAEMON_SOCKET": str(srv.sock_path),
                "CMUX_PRISM_ARTIFACT_STORE": str(store),
            }

            # 1. GhosttyKit publish -> status -> hydrate into checkout
            gk_src = base / "gk-built"
            (gk_src / "macos-arm64").mkdir(parents=True)
            (gk_src / "Info.plist").write_text("<plist/>\n", encoding="utf-8")
            (gk_src / "macos-arm64" / "libghostty.a").write_text("archive-bytes", encoding="utf-8")

            p_pub = subprocess.run(
                [sys.executable, "-I", str(HYDRATE_PY), "publish", "--repo", str(repo), "--artifact", "ghosttykit", "--src", str(gk_src), "--json"],
                env=env, capture_output=True, text=True, check=False,
            )
            self.assertEqual(p_pub.returncode, 0, p_pub.stdout + p_pub.stderr)
            pub_data = json.loads(p_pub.stdout)
            self.assertTrue(pub_data["stored"], pub_data)
            self.assertTrue(pub_data["ac_written"], pub_data)

            p_st = subprocess.run(
                [sys.executable, "-I", str(HYDRATE_PY), "status", "--repo", str(repo), "--artifact", "ghosttykit", "--json"],
                env=env, capture_output=True, text=True, check=False,
            )
            self.assertEqual(p_st.returncode, 0, p_st.stdout + p_st.stderr)
            st_data = json.loads(p_st.stdout)
            self.assertTrue(st_data["ac_hit"] and st_data["cas_hit"], st_data)

            p_hyd = subprocess.run(
                [sys.executable, "-I", str(HYDRATE_PY), "hydrate", "--repo", str(repo), "--artifact", "ghosttykit", "--strict", "--json"],
                env=env, capture_output=True, text=True, check=False,
            )
            self.assertEqual(p_hyd.returncode, 0, p_hyd.stdout + p_hyd.stderr)
            hyd_data = json.loads(p_hyd.stdout)
            self.assertTrue(hyd_data["hydrated"], hyd_data)
            self.assertEqual(hyd_data["source"], "prismd_ac+cas")
            self.assertTrue((repo / "ghostty" / "macos" / "GhosttyKit.xcframework" / "Info.plist").is_file())

            # 2. acpmux publish -> hydrate into .build/hydrated/acpmux
            acp_src = base / "acpmux-built"
            acp_src.mkdir()
            (acp_src / "acpmux").write_text("#!/bin/sh\necho acpmux-warm\n", encoding="utf-8")
            (acp_src / "acpmux").chmod(0o755)
            p_apub = subprocess.run(
                [sys.executable, "-I", str(HYDRATE_PY), "publish", "--repo", str(repo), "--artifact", "acpmux", "--src", str(acp_src), "--json"],
                env=env, capture_output=True, text=True, check=False,
            )
            self.assertEqual(p_apub.returncode, 0, p_apub.stdout + p_apub.stderr)
            self.assertTrue(json.loads(p_apub.stdout)["stored"])

            p_ahyd = subprocess.run(
                [sys.executable, "-I", str(HYDRATE_PY), "hydrate", "--repo", str(repo), "--artifact", "acpmux", "--strict", "--json"],
                env=env, capture_output=True, text=True, check=False,
            )
            self.assertEqual(p_ahyd.returncode, 0, p_ahyd.stdout + p_ahyd.stderr)
            self.assertTrue(json.loads(p_ahyd.stdout)["hydrated"])
            self.assertTrue((repo / ".build" / "hydrated" / "acpmux" / "acpmux").is_file())

            # 3. Fail-open when disabled or prism-artifact absent (non-strict exits 0, strict exits 1).
            off_env = {**env, "CMUX_PRISMD_DISABLE": "1"}
            p_off = subprocess.run(
                [sys.executable, "-I", str(HYDRATE_PY), "hydrate", "--repo", str(repo), "--artifact", "acpmux", "--json"],
                env=off_env, capture_output=True, text=True, check=False,
            )
            self.assertEqual(p_off.returncode, 0)
            self.assertFalse(json.loads(p_off.stdout)["hydrated"])
            self.assertEqual(json.loads(p_off.stdout)["reason"], "disabled")

            # 4. ac-run fail-open fallback when prism-artifact is explicitly disabled via PRISM_ARTIFACT_BIN="".
            p_ac = subprocess.run(
                [sys.executable, "-I", str(HYDRATE_PY), "ac-run", "--scope", "dev-test", "--", "sh", "-c", "echo fallback-ok"],
                env={**env, "PRISM_ARTIFACT_BIN": ""},
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(p_ac.returncode, 0, p_ac.stderr)
            self.assertIn("fallback-ok", p_ac.stdout)

            # 5. prism-local-setup.sh hydrate delegates cleanly to prism-hydrate-artifacts.sh.
            p_setup = subprocess.run(
                ["bash", str(SETUP_SH), "hydrate", "status", "--repo", str(repo), "--artifact", "acpmux", "--json"],
                env=env, capture_output=True, text=True, check=False,
            )
            self.assertEqual(p_setup.returncode, 0, p_setup.stdout + p_setup.stderr)
            self.assertTrue(json.loads(p_setup.stdout)["cas_hit"])

    def test_build_web_bundles_restores_from_prism_cas_skipping_bundlers(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp", prefix="prism-bwb-") as td:
            base = Path(td)
            repo = base / "repo"
            for d in ("scripts/cmux-next/lib", "scripts/lib", "scripts/dev", "webviews/scripts/pages", "Native/OptChat/optchat-chief/inspector"):
                (repo / d).mkdir(parents=True)

            shutil.copy2(BUILD_WB_SH, repo / "scripts/cmux-next/build-web-bundles.sh")
            shutil.copy2(REPO_ROOT / "scripts/cmux-next/web-bundle-key.py", repo / "scripts/cmux-next/web-bundle-key.py")
            shutil.copy2(REPO_ROOT / "scripts/webviews_bun_version.py", repo / "scripts/webviews_bun_version.py")
            shutil.copy2(REPO_ROOT / "scripts/lib/bun-options.sh", repo / "scripts/lib/bun-options.sh")
            shutil.copy2(HYDRATE_PY, repo / "scripts/dev/prism-hydrate-artifacts.py")
            shutil.copy2(REPO_ROOT / "webviews/package.json", repo / "webviews/package.json")
            (repo / ".node-version").write_text("24.22.1\n", encoding="utf-8")
            (repo / "webviews/src.txt").write_text("v1\n", encoding="utf-8")
            (repo / "webviews/scripts/pages/gen-strings.mjs").write_text("process.exit(0);\n", encoding="utf-8")
            (repo / "Native/OptChat/optchat-chief/inspector/index.html").write_text("<html>insp</html>\n", encoding="utf-8")

            bin_dir = base / "bin"
            bin_dir.mkdir()
            calls = base / "calls.log"
            calls.write_text("", encoding="utf-8")
            (bin_dir / "bun").write_text(
                '#!/bin/sh\nif [ "${1:-}" = "--version" ]; then echo 1.4.4; exit 0; fi\necho "bun $*" >> "$TEST_CALL_LOG"\nmkdir -p node_modules\nexit 0\n',
                encoding="utf-8",
            )
            (bin_dir / "node").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            (bin_dir / "bun").chmod(0o755)
            (bin_dir / "node").chmod(0o755)
            (repo / "scripts/check-webviews-bun-version.sh").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            (repo / "scripts/check-webviews-bun-version.sh").chmod(0o755)
            (repo / "scripts/cmux-next/lib/webviews-install.sh").write_text(
                'webviews_install() { echo "webviews_install" >> "$TEST_CALL_LOG"; mkdir -p "${1:-.}/node_modules"; }\n',
                encoding="utf-8",
            )
            for script_rel, tag in (
                ("scripts/cmux-next/build-agent-pane-web.sh", "agent-pane"),
                ("scripts/cmux-next/build-pages-web.sh", "pages"),
                ("scripts/cmux-next/build-agent-activity-web.sh", "agent-activity"),
                ("scripts/build-webviews-app.sh", "webviews-app"),
            ):
                p = repo / script_rel
                p.write_text(
                    f'#!/bin/sh\necho "{tag}" >> "$TEST_CALL_LOG"\n'
                    'while [ $# -gt 0 ]; do [ "$1" = "--out" ] && out="$2" && shift; shift; done\n'
                    f'mkdir -p "$out"\necho "{tag}-ok" > "$out/index.html"\n',
                    encoding="utf-8",
                )
                p.chmod(0o755)
            insp_stub = repo / "scripts/cmux-next/build-optchat-inspector-web.sh"
            insp_stub.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            insp_stub.chmod(0o755)

            _git(repo, "init", "-q")
            _git(repo, "add", "-A")
            _git(repo, "-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-qm", "init")

            fake_art = base / "prism-artifact"
            _make_fake_prism_artifact(fake_art)
            srv = _FakePrismd(base / "prismd.sock")
            self.addCleanup(srv.close)

            local_cache = base / "local-cache"
            prism_store = base / "prism-store"
            env = {
                **os.environ,
                "PATH": f"{bin_dir}:{os.environ.get('PATH', '/usr/bin:/bin')}",
                "TEST_CALL_LOG": str(calls),
                "CMUX_WEB_BUNDLES_CACHE_DIR": str(local_cache),
                "CMUX_PRISM_ARTIFACT_STORE": str(prism_store),
                "PRISM_ARTIFACT_BIN": str(fake_art),
                "PRISM_DAEMON_SOCKET": str(srv.sock_path),
            }

            # 1. Cold build populates local cache AND publishes to Prism CAS + prismd L1 AC.
            r1 = subprocess.run(["sh", str(repo / "scripts/cmux-next/build-web-bundles.sh")], cwd=str(repo), env=env, capture_output=True, text=True, check=False)
            self.assertEqual(r1.returncode, 0, r1.stdout + r1.stderr)
            self.assertIn("agent-pane", calls.read_text(encoding="utf-8"))
            self.assertEqual(len(srv.put_calls), 1)

            # 2. Wipe local cache AND in-tree outputs + stamp (simulating fresh dev worktree!).
            shutil.rmtree(local_cache)
            (repo / ".web-bundles.key").unlink()
            for rel in (
                "Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/Resources/agent-pane",
                "Packages/macOS/CmuxNext/Sources/CmuxNextPages/Resources/pages",
                "Packages/macOS/CmuxNext/Sources/CmuxNextAgentActivity/Resources/agent-activity",
                "Resources/markdown-viewer/webviews-app",
            ):
                shutil.rmtree(repo / rel, ignore_errors=True)
            calls.write_text("", encoding="utf-8")

            # 3. Run build-web-bundles.sh again -> MUST hydrate from Prism CAS with ZERO bundler runs!
            r2 = subprocess.run(["sh", str(repo / "scripts/cmux-next/build-web-bundles.sh")], cwd=str(repo), env=env, capture_output=True, text=True, check=False)
            self.assertEqual(r2.returncode, 0, r2.stdout + r2.stderr)
            self.assertEqual(calls.read_text(encoding="utf-8").strip(), "", "Prism CAS restore must skip bun install and all 4 bundlers!")
            self.assertIn("restored from Prism CAS", r2.stdout)
            self.assertTrue((repo / "Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/Resources/agent-pane/index.html").is_file())

    def test_real_prism_artifact_ac_run_and_hydration_when_installed(self) -> None:
        real_art = Path("/opt/cmux/prism/prism-artifact")
        real_prismd = Path("/opt/cmux/prism/prismd")
        if not (real_art.is_file() and os.access(real_art, os.X_OK) and real_prismd.is_file() and os.access(real_prismd, os.X_OK)):
            self.skipTest("real /opt/cmux/prism binaries not installed on this host")

        with tempfile.TemporaryDirectory(dir="/tmp", prefix="prism-hyd-real-") as td:
            base = Path(td)
            cas_dir, ac_dir, inp = base / "cas", base / "ac", base / "inputs"
            cas_dir.mkdir(); ac_dir.mkdir(); inp.mkdir()
            (inp / "src.txt").write_text("hello-real-ac-run\n", encoding="utf-8")
            sock = base / "prismd.sock"
            proc = subprocess.Popen(
                [str(real_prismd), "serve", str(cas_dir), "--read-only", "--socket", str(sock), "--ac-cache-dir", str(ac_dir), "--ac-cache-mb", "16"],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            self.addCleanup(lambda: (proc.terminate(), proc.wait(timeout=5)))
            for _ in range(50):
                if sock.exists():
                    break
                time.sleep(0.05)

            out_file = base / "artifact.out"
            env = {
                **os.environ,
                "PRISM_ARTIFACT_BIN": str(real_art),
                "PRISM_DAEMON_SOCKET": str(sock),
                "CMUX_PRISM_ARTIFACT_STORE": str(cas_dir),
            }
            # Cold ac-run
            c1 = subprocess.run(
                [
                    sys.executable, "-I", str(HYDRATE_PY), "ac-run",
                    "--scope", "dev-hydrate-proof",
                    "--input-dir", str(inp),
                    "--output", str(out_file),
                    "--json",
                    "--", "sh", "-c", f"cat {inp}/src.txt > {out_file}",
                ],
                env=env, capture_output=True, text=True, check=False,
            )
            self.assertEqual(c1.returncode, 0, c1.stdout + c1.stderr)
            d1 = json.loads(c1.stdout)
            self.assertEqual(d1["hit"], "miss")
            self.assertTrue(d1["output_digest"])
            out_file.unlink()

            # Warm ac-run (identical command + inputs -> cache hit & restores output!)
            c2 = subprocess.run(
                [
                    sys.executable, "-I", str(HYDRATE_PY), "ac-run",
                    "--scope", "dev-hydrate-proof",
                    "--input-dir", str(inp),
                    "--output", str(out_file),
                    "--json",
                    "--", "sh", "-c", f"cat {inp}/src.txt > {out_file}",
                ],
                env=env, capture_output=True, text=True, check=False,
            )
            self.assertEqual(c2.returncode, 0, c2.stdout + c2.stderr)
            d2 = json.loads(c2.stdout)
            self.assertNotEqual(d2["hit"], "miss", d2)
            self.assertEqual(d2["output_digest"], d1["output_digest"])
            self.assertEqual(out_file.read_text(encoding="utf-8"), "hello-real-ac-run\n")


if __name__ == "__main__":
    unittest.main()
