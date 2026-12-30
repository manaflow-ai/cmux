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


    def test_app_ffi_and_cmux_tui_keys_dirty_invalidation_early_cutoff_and_build_script(self) -> None:
        real_art = Path("/opt/cmux/prism/prism-artifact")
        real_prismd = Path("/opt/cmux/prism/prismd")
        if not (real_art.is_file() and real_prismd.is_file()):
            self.skipTest("real prism-artifact/prismd not installed on host")

        def run_cli(args: list[str], env: dict[str, str]) -> dict:
            p = subprocess.run(
                [sys.executable, "-I", str(HYDRATE_PY), *args, "--json"],
                env=env,
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(p.returncode, 0, f"cmd={args} rc={p.returncode}\n{p.stdout}\n{p.stderr}")
            return json.loads(p.stdout)

        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            repo = base / "repo"
            (repo / "scripts" / "dev").mkdir(parents=True)
            (repo / "scripts" / "cmux-next").mkdir(parents=True)
            (repo / "cmux-tui" / "crates" / "cmux-app-ffi" / "src").mkdir(parents=True)

            shutil.copy2(HYDRATE_PY, repo / "scripts" / "dev" / "prism-hydrate-artifacts.py")
            shutil.copy2(REPO_ROOT / "scripts" / "cmux-next" / "build-app-ffi.sh", repo / "scripts" / "cmux-next" / "build-app-ffi.sh")
            os.chmod(repo / "scripts" / "cmux-next" / "build-app-ffi.sh", 0o755)
            (repo / "cmux-tui" / "Cargo.toml").write_text("[workspace]\nmembers = [\"crates/cmux-app-ffi\"]\n", encoding="utf-8")
            (repo / "cmux-tui" / "Cargo.lock").write_text("# lock v1\n", encoding="utf-8")
            (repo / "cmux-tui" / "rust-toolchain.toml").write_text("[toolchain]\nchannel = \"1.91.0\"\n", encoding="utf-8")
            (repo / "cmux-tui" / "crates" / "cmux-app-ffi" / "Cargo.toml").write_text("[package]\nname = \"cmux-app-ffi\"\n", encoding="utf-8")
            (repo / "cmux-tui" / "crates" / "cmux-app-ffi" / "src" / "lib.rs").write_text("pub extern \"C\" fn cmux_v1() {}\n", encoding="utf-8")
            (repo / "scripts" / "cmux-next" / "cmux-tui.pin").write_text("v1\n", encoding="utf-8")

            subprocess.run(["git", "-C", str(repo), "init", "-q"], check=True)
            subprocess.run(["git", "-C", str(repo), "config", "user.name", "test"], check=True)
            subprocess.run(["git", "-C", str(repo), "config", "user.email", "test@example.invalid"], check=True)
            subprocess.run(["git", "-C", str(repo), "add", "."], check=True)
            subprocess.run(["git", "-C", str(repo), "commit", "-q", "-m", "init"], check=True)

            # 1. Boot real prismd + real prism-artifact CAS
            cas_dir = base / "cas"
            ac_dir = base / "ac"
            cas_dir.mkdir(); ac_dir.mkdir()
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

            env = {
                **os.environ,
                "PRISM_ARTIFACT_BIN": str(real_art),
                "PRISM_DAEMON_SOCKET": str(sock),
                "CMUX_PRISM_ARTIFACT_STORE": str(cas_dir),
            }

            # 2. Clean keys vs dirty Rust edit invalidation
            st_ffi_clean = run_cli(["status", "--artifact", "app-ffi", "--repo", str(repo)], env)
            st_tui_clean = run_cli(["status", "--artifact", "cmux-tui", "--repo", str(repo)], env)
            self.assertTrue(st_ffi_clean["source_key"])
            self.assertTrue(st_tui_clean["source_key"])

            (repo / "cmux-tui" / "crates" / "cmux-app-ffi" / "src" / "lib.rs").write_text(
                "pub extern \"C\" fn cmux_v2() {}\n", encoding="utf-8"
            )
            st_ffi_dirty = run_cli(["status", "--artifact", "app-ffi", "--repo", str(repo)], env)
            st_tui_dirty = run_cli(["status", "--artifact", "cmux-tui", "--repo", str(repo)], env)
            self.assertNotEqual(st_ffi_clean["source_key"], st_ffi_dirty["source_key"])
            self.assertNotEqual(st_tui_clean["source_key"], st_tui_dirty["source_key"])
            subprocess.run(["git", "-C", str(repo), "checkout", "--", "."], check=True)
            st_ffi_restored = run_cli(["status", "--artifact", "app-ffi", "--repo", str(repo)], env)
            self.assertEqual(st_ffi_clean["source_key"], st_ffi_restored["source_key"])

            # 3. Publish app-ffi (verifying cargo/ and slices/ scratch dirs are excluded!)
            ffi_src = base / "ffi-src"
            (ffi_src / "CCmuxAppFFI.xcframework" / "macos-arm64").mkdir(parents=True)
            (ffi_src / "CCmuxAppFFI.xcframework" / "Info.plist").write_text("<plist>ffi</plist>", encoding="utf-8")
            (ffi_src / "CCmuxAppFFI.xcframework" / "macos-arm64" / "libcmux_app_ffi.dylib").write_bytes(b"\xce\xfa\xed\xfe" * 4096)
            (ffi_src / "macos").mkdir(parents=True)
            (ffi_src / "macos" / "libcmux_app_ffi.a").write_bytes(b"!<arch>\n" + b"A" * 4096)
            (ffi_src / "macos" / "libcmux_app_ffi.dylib").write_bytes(b"\xce\xfa\xed\xfe" * 4096)
            (ffi_src / "cargo" / "debug").mkdir(parents=True)
            (ffi_src / "cargo" / "debug" / "huge-scratch.o").write_bytes(b"scratch" * 1024)
            (ffi_src / "slices").mkdir(parents=True)
            (ffi_src / "slices" / "temp.a").write_bytes(b"temp")

            pub_ffi = run_cli(["publish", "--artifact", "app-ffi", "--repo", str(repo), "--src", str(ffi_src)], env)
            self.assertTrue(pub_ffi["stored"], pub_ffi)
            self.assertTrue(pub_ffi["ac_written"], pub_ffi)

            # 4. Hydrate app-ffi into fresh destination -> excludes cargo/ & slices/
            ffi_dest = base / "ffi-dest"
            h1 = run_cli(["hydrate", "--artifact", "app-ffi", "--repo", str(repo), "--dest", str(ffi_dest)], env)
            self.assertTrue(h1["hydrated"], h1)
            self.assertFalse(h1.get("early_cutoff"))
            self.assertTrue((ffi_dest / "CCmuxAppFFI.xcframework" / "Info.plist").is_file())
            self.assertTrue((ffi_dest / "macos" / "libcmux_app_ffi.a").is_file())
            self.assertFalse((ffi_dest / "cargo").exists())
            self.assertFalse((ffi_dest / "slices").exists())

            # 5. Buck2 zero-copy early cutoff preserves inode + mtime on repeat hydrate
            plist_path = ffi_dest / "CCmuxAppFFI.xcframework" / "Info.plist"
            st_before = plist_path.stat()
            h2 = run_cli(["hydrate", "--artifact", "app-ffi", "--repo", str(repo), "--dest", str(ffi_dest)], env)
            st_after = plist_path.stat()
            self.assertTrue(h2["hydrated"], h2)
            self.assertTrue(h2["early_cutoff"], h2)
            self.assertEqual(h2["bytes_restored"], 0)
            self.assertEqual(st_before.st_ino, st_after.st_ino)
            self.assertEqual(st_before.st_mtime_ns, st_after.st_mtime_ns)

            # 6. End-to-end build-app-ffi.sh hydrates from Prism CAS even with NO cargo/xcodebuild on PATH!
            ffi_out = base / "script-out"
            minimal_bin = base / "minimal-bin"
            minimal_bin.mkdir()
            for tool in ("bash", "python3", "git", "uname", "mkdir", "rm", "mv", "cat", "dirname"):
                found = shutil.which(tool)
                if found:
                    os.symlink(found, minimal_bin / tool)
            run_env = {
                "PATH": str(minimal_bin),
                "HOME": str(base),
                "CMUX_APP_FFI_OUT": str(ffi_out),
                "PRISM_ARTIFACT_BIN": str(real_art),
                "PRISM_DAEMON_SOCKET": str(sock),
                "CMUX_PRISM_ARTIFACT_STORE": str(cas_dir),
            }
            p_build = subprocess.run(
                ["bash", str(repo / "scripts" / "cmux-next" / "build-app-ffi.sh")],
                cwd=str(repo),
                env=run_env,
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(p_build.returncode, 0, p_build.stdout + p_build.stderr)
            self.assertIn("hydrated", p_build.stderr)
            self.assertEqual(p_build.stdout.strip(), f"built {ffi_out / 'CCmuxAppFFI.xcframework'}")
            self.assertTrue((ffi_out / "CCmuxAppFFI.xcframework" / "Info.plist").is_file())

            # With CMUX_APP_FFI_NO_PRISM_CACHE=1, build-app-ffi.sh skips CAS and hits missing cargo
            p_disabled = subprocess.run(
                ["bash", str(repo / "scripts" / "cmux-next" / "build-app-ffi.sh")],
                cwd=str(repo),
                env={**run_env, "CMUX_APP_FFI_NO_PRISM_CACHE": "1", "CMUX_APP_FFI_OUT": str(base / "disabled-out")},
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertNotEqual(p_disabled.returncode, 0)
            self.assertIn("cargo is required", p_disabled.stderr)

            # 7. Publish + hydrate + early-cutoff for cmux-tui
            tui_src = base / "tui-src"
            tui_src.mkdir()
            (tui_src / "cmux-tui").write_bytes(b"#!/bin/sh\necho tui\n")
            (tui_src / "cmux-rd").write_bytes(b"#!/bin/sh\necho rd\n")
            pub_tui = run_cli(["publish", "--artifact", "cmux-tui", "--repo", str(repo), "--src", str(tui_src)], env)
            self.assertTrue(pub_tui["stored"], pub_tui)
            self.assertTrue(pub_tui["ac_written"], pub_tui)

            tui_dest = base / "tui-dest"
            ht1 = run_cli(["hydrate", "--artifact", "cmux-tui", "--repo", str(repo), "--dest", str(tui_dest)], env)
            self.assertTrue(ht1["hydrated"], ht1)
            self.assertEqual((tui_dest / "cmux-tui").read_bytes(), b"#!/bin/sh\necho tui\n")
            ht2 = run_cli(["hydrate", "--artifact", "cmux-tui", "--repo", str(repo), "--dest", str(tui_dest)], env)
            self.assertTrue(ht2["hydrated"] and ht2["early_cutoff"] and ht2["bytes_restored"] == 0, ht2)

    def test_ensure_ghosttykit_and_build_acpmux_prism_cas_and_early_cutoff(self) -> None:
        real_art = Path("/opt/cmux/prism/prism-artifact")
        real_prismd = Path("/opt/cmux/prism/prismd")
        if not (real_art.is_file() and real_prismd.is_file()):
            self.skipTest("real prism-artifact/prismd not installed on host")

        def run_cli(args: list[str], env: dict[str, str]) -> dict:
            p = subprocess.run(
                [sys.executable, "-I", str(HYDRATE_PY), *args, "--json"],
                env=env,
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(p.returncode, 0, f"cmd={args} rc={p.returncode}\n{p.stdout}\n{p.stderr}")
            return json.loads(p.stdout)

        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            cas_dir = base / "cas"
            ac_dir = base / "ac"
            cas_dir.mkdir(); ac_dir.mkdir()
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

            prism_env = {
                "PRISM_ARTIFACT_BIN": str(real_art),
                "PRISM_DAEMON_SOCKET": str(sock),
                "CMUX_PRISM_ARTIFACT_STORE": str(cas_dir),
            }
            cli_env = {**os.environ, **prism_env}

            # --- Part A: GhosttyKit dirty key invalidation + ensure-ghosttykit.sh CAS hydration ---
            repo = base / "repo"
            (repo / "scripts" / "dev").mkdir(parents=True)
            (repo / "scripts" / "cmux-next").mkdir(parents=True)
            (repo / "ghostty" / "include").mkdir(parents=True)
            (repo / "cmux-tui" / "crates" / "acpmux").mkdir(parents=True)

            shutil.copy2(HYDRATE_PY, repo / "scripts" / "dev" / "prism-hydrate-artifacts.py")
            for name in ("ensure-ghosttykit.sh", "ghostty-zig-version.sh", "validate-xcframework-archive.py"):
                shutil.copy2(REPO_ROOT / "scripts" / name, repo / "scripts" / name)
            shutil.copy2(REPO_ROOT / "scripts" / "cmux-next" / "build-acpmux.sh", repo / "scripts" / "cmux-next" / "build-acpmux.sh")
            os.chmod(repo / "scripts" / "ensure-ghosttykit.sh", 0o755)
            os.chmod(repo / "scripts" / "cmux-next" / "build-acpmux.sh", 0o755)

            (repo / "ghostty" / "include" / "ghostty.h").write_text("/* ghostty v1 */\n", encoding="utf-8")
            (repo / "ghostty" / "build.zig.zon").write_text(".minimum_zig_version = \"0.15.2\",\n", encoding="utf-8")
            (repo / "ghostty" / ".gitignore").write_text("/macos/\n", encoding="utf-8")
            (repo / "ghostty.h").write_text("#include \"ghostty/include/ghostty.h\"\n", encoding="utf-8")

            subprocess.run(["git", "-C", str(repo / "ghostty"), "init", "-q"], check=True)
            subprocess.run(["git", "-C", str(repo / "ghostty"), "config", "user.name", "test"], check=True)
            subprocess.run(["git", "-C", str(repo / "ghostty"), "config", "user.email", "test@example.invalid"], check=True)
            subprocess.run(["git", "-C", str(repo / "ghostty"), "add", "."], check=True)
            subprocess.run(["git", "-C", str(repo / "ghostty"), "commit", "-q", "-m", "ghostty init"], check=True)
            ghostty_sha = subprocess.check_output(["git", "-C", str(repo / "ghostty"), "rev-parse", "HEAD"], text=True).strip()

            st_gk_clean = run_cli(["status", "--artifact", "ghosttykit", "--repo", str(repo)], cli_env)
            (repo / "ghostty" / "include" / "ghostty.h").write_text("/* ghostty dirty */\n", encoding="utf-8")
            st_gk_dirty = run_cli(["status", "--artifact", "ghosttykit", "--repo", str(repo)], cli_env)
            self.assertNotEqual(st_gk_clean["source_key"], st_gk_dirty["source_key"])
            self.assertIn("-dirty-", st_gk_dirty["source_key"])
            subprocess.run(["git", "-C", str(repo / "ghostty"), "checkout", "--", "."], check=True)

            # Publish GhosttyKit.xcframework under ensure-ghosttykit.sh key
            ghostty_key = f"{ghostty_sha}-crashsubdir-cmux-crash-sentry-off-noi18n-v2"
            gk_src = base / "gk-src"
            (gk_src / "macos-arm64_x86_64").mkdir(parents=True)
            (gk_src / "Info.plist").write_text("<plist>ghostty</plist>", encoding="utf-8")
            (gk_src / "macos-arm64_x86_64" / "GhosttyKit.h").write_text("/* hdr */\n", encoding="utf-8")
            pub_gk = run_cli(["publish", "--artifact", "ghosttykit", "--repo", str(repo), "--key", ghostty_key, "--src", str(gk_src)], cli_env)
            self.assertTrue(pub_gk["stored"] and pub_gk["ac_written"], pub_gk)

            # Buck2 early cutoff on repeat hydrate
            gk_ec_dest = base / "gk-ec"
            hg1 = run_cli(["hydrate", "--artifact", "ghosttykit", "--repo", str(repo), "--key", ghostty_key, "--dest", str(gk_ec_dest)], cli_env)
            self.assertTrue(hg1["hydrated"] and not hg1.get("early_cutoff"), hg1)
            plist_st1 = (gk_ec_dest / "Info.plist").stat()
            hg2 = run_cli(["hydrate", "--artifact", "ghosttykit", "--repo", str(repo), "--key", ghostty_key, "--dest", str(gk_ec_dest)], cli_env)
            plist_st2 = (gk_ec_dest / "Info.plist").stat()
            self.assertTrue(hg2["hydrated"] and hg2["early_cutoff"] and hg2["bytes_restored"] == 0, hg2)
            self.assertEqual(plist_st1.st_ino, plist_st2.st_ino)
            self.assertEqual(plist_st1.st_mtime_ns, plist_st2.st_mtime_ns)

            # Run ensure-ghosttykit.sh with NO zig and NO curl on PATH -> hydrates from Prism CAS!
            minimal_bin = base / "minimal-bin"
            minimal_bin.mkdir()
            for tool in ("bash", "dirname", "python3", "awk", "git", "mkdir", "rmdir", "cat", "cp", "mv", "rm", "mktemp", "tr", "ln", "sed", "head", "readlink", "chmod", "sha256sum", "uname", "sort", "grep", "wc", "cmp"):
                found = shutil.which(tool)
                if found:
                    os.symlink(found, minimal_bin / tool)

            gk_cache = base / "gk-cache"
            gk_env = {
                "PATH": str(minimal_bin),
                "HOME": str(base),
                "CMUX_GHOSTTYKIT_CACHE_DIR": str(gk_cache),
                "CMUX_GHOSTTYKIT_NO_PREBUILT": "1",
                **prism_env,
            }
            p_gk = subprocess.run(
                ["bash", str(repo / "scripts" / "ensure-ghosttykit.sh")],
                cwd=str(repo),
                env=gk_env,
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(p_gk.returncode, 0, p_gk.stdout + p_gk.stderr)
            self.assertIn("Prism CAS GhosttyKit.xcframework", p_gk.stdout)
            self.assertTrue((repo / "GhosttyKit.xcframework").is_symlink())
            self.assertTrue((repo / "GhosttyKit.xcframework" / "Info.plist").is_file())

            # With CMUX_GHOSTTYKIT_NO_PRISM_CACHE=1 and clean local/cache dirs, falls through to missing zig
            shutil.rmtree(gk_cache)
            shutil.rmtree(repo / "ghostty" / "macos", ignore_errors=True)
            (repo / "GhosttyKit.xcframework").unlink(missing_ok=True)
            p_gk_off = subprocess.run(
                ["bash", str(repo / "scripts" / "ensure-ghosttykit.sh")],
                cwd=str(repo),
                env={**gk_env, "CMUX_GHOSTTYKIT_NO_PRISM_CACHE": "1"},
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertNotEqual(p_gk_off.returncode, 0)

            # --- Part B: build-acpmux.sh Prism CAS hydration with NO cargo on PATH ---
            (repo / "cmux-tui" / "Cargo.toml").write_text("[workspace]\n", encoding="utf-8")
            (repo / "cmux-tui" / "Cargo.lock").write_text("# lock\n", encoding="utf-8")
            (repo / "cmux-tui" / "crates" / "acpmux" / "Cargo.toml").write_text("[package]\nname = \"acpmux\"\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(repo), "init", "-q"], check=True)
            subprocess.run(["git", "-C", str(repo), "config", "user.name", "test"], check=True)
            subprocess.run(["git", "-C", str(repo), "config", "user.email", "test@example.invalid"], check=True)
            subprocess.run(["git", "-C", str(repo), "add", "cmux-tui", "scripts"], check=True)
            subprocess.run(["git", "-C", str(repo), "commit", "-q", "-m", "init repo"], check=True)
            repo_sha = subprocess.check_output(["git", "-C", str(repo), "rev-parse", "HEAD"], text=True).strip()

            acpmux_src = base / "acpmux-src"
            acpmux_src.mkdir()
            (acpmux_src / "acpmux").write_bytes(b"#!/bin/sh\necho acpmux-prism-ok\n")
            os.chmod(acpmux_src / "acpmux", 0o755)
            acpmux_key = f"in-tree-{repo_sha}-arm64"
            pub_acp = run_cli(["publish", "--artifact", "acpmux", "--repo", str(repo), "--key", acpmux_key, "--src", str(acpmux_src)], cli_env)
            self.assertTrue(pub_acp["stored"] and pub_acp["ac_written"], pub_acp)

            acp_cache = base / "acp-cache"
            acp_env = {
                "PATH": str(minimal_bin),
                "HOME": str(base),
                "CMUX_NEXT_ACPMUX_CACHE": str(acp_cache),
                "CMUX_NEXT_ACPMUX_ARCHS": "arm64",
                **prism_env,
            }
            p_acp = subprocess.run(
                ["bash", str(repo / "scripts" / "cmux-next" / "build-acpmux.sh"), "--cached-only", "--print-path"],
                cwd=str(repo),
                env=acp_env,
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(p_acp.returncode, 0, p_acp.stdout + p_acp.stderr)
            self.assertIn("acpmux from prism-cas", p_acp.stderr)
            hydrated_bin = Path(p_acp.stdout.strip())
            self.assertTrue(hydrated_bin.is_file() and os.access(hydrated_bin, os.X_OK))
            self.assertIn("source=prism-cas", Path(f"{hydrated_bin}.ref").read_text(encoding="utf-8"))

            # With CMUX_ACPMUX_NO_PRISM_CACHE=1 and fresh cache, --cached-only misses cleanly
            p_acp_off = subprocess.run(
                ["bash", str(repo / "scripts" / "cmux-next" / "build-acpmux.sh"), "--cached-only", "--print-path"],
                cwd=str(repo),
                env={**acp_env, "CMUX_NEXT_ACPMUX_CACHE": str(base / "acp-cache-off"), "CMUX_ACPMUX_NO_PRISM_CACHE": "1"},
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertNotEqual(p_acp_off.returncode, 0)

    def test_parallel_multi_artifact_hydrate_and_status_summary(self) -> None:
        real_art = Path("/opt/cmux/prism/prism-artifact")
        real_prismd = Path("/opt/cmux/prism/prismd")
        if not (real_art.is_file() and real_prismd.is_file()):
            self.skipTest("real prism-artifact/prismd not installed on host")

        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            repo = base / "repo"
            (repo / "scripts" / "cmux-next").mkdir(parents=True)
            (repo / "ghostty" / "include").mkdir(parents=True)
            (repo / "cmux-tui" / "crates" / "cmux-app-ffi" / "src").mkdir(parents=True)
            (repo / "scripts" / "cmux-tui-client-pin.txt").write_text("pin-v1\n", encoding="utf-8")
            (repo / "scripts" / "cmux-next" / "cmux-tui.pin").write_text("tui-v1\n", encoding="utf-8")
            (repo / "cmux-tui" / "Cargo.toml").write_text("[workspace]\n", encoding="utf-8")
            (repo / "cmux-tui" / "Cargo.lock").write_text("# lock-v1\n", encoding="utf-8")
            (repo / "cmux-tui" / "crates" / "cmux-app-ffi" / "Cargo.toml").write_text("[package]\nname=\"cmux-app-ffi\"\n", encoding="utf-8")
            (repo / "cmux-tui" / "crates" / "cmux-app-ffi" / "src" / "lib.rs").write_text("pub extern \"C\" fn f() {}\n", encoding="utf-8")
            (repo / "ghostty" / "include" / "ghostty.h").write_text("/* h */\n", encoding="utf-8")

            subprocess.run(["git", "-C", str(repo / "ghostty"), "init", "-q"], check=True)
            subprocess.run(["git", "-C", str(repo / "ghostty"), "config", "user.name", "test"], check=True)
            subprocess.run(["git", "-C", str(repo / "ghostty"), "config", "user.email", "t@e.invalid"], check=True)
            subprocess.run(["git", "-C", str(repo / "ghostty"), "add", "."], check=True)
            subprocess.run(["git", "-C", str(repo / "ghostty"), "commit", "-q", "-m", "g"], check=True)

            cas_dir = base / "cas"
            ac_dir = base / "ac"
            cas_dir.mkdir(); ac_dir.mkdir()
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

            env = {
                **os.environ,
                "PRISM_ARTIFACT_BIN": str(real_art),
                "PRISM_DAEMON_SOCKET": str(sock),
                "CMUX_PRISM_ARTIFACT_STORE": str(cas_dir),
            }

            gk_src = base / "gk"
            gk_src.mkdir()
            (gk_src / "Info.plist").write_text("<plist>gk</plist>", encoding="utf-8")
            acp_src = base / "acp"
            acp_src.mkdir()
            (acp_src / "acpmux").write_bytes(b"#!/bin/sh\necho acp\n")
            tui_src = base / "tui"
            tui_src.mkdir()
            (tui_src / "cmux-tui").write_bytes(b"#!/bin/sh\necho tui\n")
            ffi_src = base / "ffi"
            (ffi_src / "CCmuxAppFFI.xcframework").mkdir(parents=True)
            (ffi_src / "CCmuxAppFFI.xcframework" / "Info.plist").write_text("<plist>ffi</plist>", encoding="utf-8")
            (ffi_src / "macos").mkdir(parents=True)
            (ffi_src / "macos" / "libcmux_app_ffi.a").write_bytes(b"A" * 1024)
            (ffi_src / "macos" / "libcmux_app_ffi.dylib").write_bytes(b"D" * 1024)

            for art, sdir in (("ghosttykit", gk_src), ("acpmux", acp_src), ("app-ffi", ffi_src), ("cmux-tui", tui_src)):
                r = subprocess.run(
                    [sys.executable, "-I", str(HYDRATE_PY), "publish", "--artifact", art, "--repo", str(repo), "--src", str(sdir), "--json"],
                    env=env, capture_output=True, text=True, check=False,
                )
                self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
                self.assertTrue(json.loads(r.stdout)["stored"])

            st_p = subprocess.run(
                [sys.executable, "-I", str(HYDRATE_PY), "status", "--artifact", "ghosttykit,acpmux,app-ffi,cmux-tui", "--repo", str(repo), "--jobs", "4"],
                env=env, capture_output=True, text=True, check=False,
            )
            self.assertEqual(st_p.returncode, 0, st_p.stdout + st_p.stderr)
            self.assertIn("Summary: 4/4 warm in Prism CAS (100%)", st_p.stdout)

            hy1 = subprocess.run(
                [sys.executable, "-I", str(HYDRATE_PY), "hydrate", "--artifact", "ghosttykit,acpmux,app-ffi,cmux-tui", "--repo", str(repo), "--jobs", "4", "--strict"],
                env=env, capture_output=True, text=True, check=False,
            )
            self.assertEqual(hy1.returncode, 0, hy1.stdout + hy1.stderr)
            self.assertIn("Summary: 4/4 hydrated (100%), early_cutoff=0", hy1.stdout)

            hy2 = subprocess.run(
                [sys.executable, "-I", str(HYDRATE_PY), "hydrate", "--artifact", "ghosttykit,acpmux,app-ffi,cmux-tui", "--repo", str(repo), "--jobs", "4", "--strict"],
                env=env, capture_output=True, text=True, check=False,
            )
            self.assertEqual(hy2.returncode, 0, hy2.stdout + hy2.stderr)
            self.assertIn("Summary: 4/4 hydrated (100%), early_cutoff=4, restored=0 B", hy2.stdout)

    def test_build_cmux_tui_client_hydrates_from_prism_cas_without_cargo(self) -> None:
        real_art = Path("/opt/cmux/prism/prism-artifact")
        real_prismd = Path("/opt/cmux/prism/prismd")
        if not (real_art.is_file() and real_prismd.is_file()):
            self.skipTest("real prism-artifact/prismd not installed on host")

        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            repo = base / "repo"
            (repo / "scripts" / "dev").mkdir(parents=True)
            (repo / "scripts" / "cmux-next").mkdir(parents=True)
            (repo / "cmux-tui").mkdir(parents=True)

            shutil.copy2(HYDRATE_PY, repo / "scripts" / "dev" / "prism-hydrate-artifacts.py")
            shutil.copy2(REPO_ROOT / "scripts" / "cmux-next" / "build-cmux-tui-client.sh", repo / "scripts" / "cmux-next" / "build-cmux-tui-client.sh")
            os.chmod(repo / "scripts" / "cmux-next" / "build-cmux-tui-client.sh", 0o755)

            tree_key = "a" * 40
            fake_pin = repo / "scripts" / "cmux-next" / "pin-cmux-tui.sh"
            fake_pin.write_text(
                f"""#!/usr/bin/env bash
set -euo pipefail
case "${{1:-}}" in
  key) echo "{tree_key}" ;;
  local-build) [[ -x "${{2:-}}" && -x "$(dirname "${{2:-}}")/cmux-tui-host" ]] ;;
  *) exit 2 ;;
esac
""",
                encoding="utf-8",
            )
            os.chmod(fake_pin, 0o755)

            subprocess.run(["git", "-C", str(repo), "init", "-q"], check=True)
            subprocess.run(["git", "-C", str(repo), "config", "user.name", "t"], check=True)
            subprocess.run(["git", "-C", str(repo), "config", "user.email", "t@e.invalid"], check=True)
            subprocess.run(["git", "-C", str(repo), "add", "."], check=True)
            subprocess.run(["git", "-C", str(repo), "commit", "-q", "-m", "init"], check=True)

            cas_dir = base / "cas"
            ac_dir = base / "ac"
            cas_dir.mkdir(); ac_dir.mkdir()
            sock = base / "prismd.sock"
            proc = subprocess.Popen(
                [str(real_prismd), "serve", str(cas_dir), "--read-only", "--socket", str(sock), "--ac-cache-dir", str(ac_dir), "--ac-cache-mb", "16"],
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            )
            self.addCleanup(lambda: (proc.terminate(), proc.wait(timeout=5)))
            for _ in range(50):
                if sock.exists(): break
                time.sleep(0.05)

            # Match build-cmux-tui-client.sh profile_key for clean native env
            import hashlib
            profile_key = hashlib.sha256(json.dumps({"overrides": {}, "schema": 2}, sort_keys=True).encode()).hexdigest()
            client_key = f"client-{tree_key}-{profile_key}"

            src_dir = base / "client-src"
            src_dir.mkdir()
            (src_dir / "cmux-tui").write_bytes(b"#!/bin/sh\necho cmux-tui-prism-ok\n")
            (src_dir / "cmux-tui-host").write_bytes(b"#!/bin/sh\necho cmux-tui-host-prism-ok\n")
            os.chmod(src_dir / "cmux-tui", 0o755)
            os.chmod(src_dir / "cmux-tui-host", 0o755)

            prism_env = {
                "PRISM_ARTIFACT_BIN": str(real_art),
                "PRISM_DAEMON_SOCKET": str(sock),
                "CMUX_PRISM_ARTIFACT_STORE": str(cas_dir),
            }
            pub = subprocess.run(
                [sys.executable, "-I", str(HYDRATE_PY), "publish", "--artifact", "cmux-tui", "--repo", str(repo), "--key", client_key, "--src", str(src_dir), "--json"],
                env={**os.environ, **prism_env}, capture_output=True, text=True, check=False,
            )
            self.assertEqual(pub.returncode, 0, pub.stdout + pub.stderr)
            self.assertTrue(json.loads(pub.stdout)["stored"])

            # Run build-cmux-tui-client.sh on a dev Mac env (NO CI, NO cargo!) -> hydrates from Prism CAS!
            minimal_bin = base / "minimal-bin"
            minimal_bin.mkdir()
            for tool in ("bash", "dirname", "python3", "git", "grep", "rm", "mkdir", "mv", "cat"):
                found = shutil.which(tool)
                if found:
                    os.symlink(found, minimal_bin / tool)
            run_env = {"PATH": str(minimal_bin), "HOME": str(base), **prism_env}
            r = subprocess.run(
                ["bash", str(repo / "scripts" / "cmux-next" / "build-cmux-tui-client.sh"), "--print-path"],
                cwd=str(repo), env=run_env, capture_output=True, text=True, check=False,
            )
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertIn("from Prism CAS", r.stderr)
            bin_out = Path(r.stdout.strip())
            self.assertTrue(bin_out.is_file() and os.access(bin_out, os.X_OK))
            self.assertTrue((bin_out.parent / "cmux-tui-host").is_file())

            # With CMUX_TUI_CLIENT_NO_PRISM_CACHE=1 and clean out dir, build_allowed refuses cleanly
            shutil.rmtree(bin_out.parent)
            r_off = subprocess.run(
                ["bash", str(repo / "scripts" / "cmux-next" / "build-cmux-tui-client.sh"), "--print-path"],
                cwd=str(repo), env={**run_env, "CMUX_TUI_CLIENT_NO_PRISM_CACHE": "1"}, capture_output=True, text=True, check=False,
            )
            self.assertNotEqual(r_off.returncode, 0)

    def test_screen_sharing_helper_and_optchat_chief_hydrate_without_cargo(self) -> None:
        real_art = Path("/opt/cmux/prism/prism-artifact")
        real_prismd = Path("/opt/cmux/prism/prismd")
        if not (real_art.is_file() and real_prismd.is_file()):
            self.skipTest("real prism-artifact/prismd not installed on host")

        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            repo = base / "repo"
            (repo / "scripts" / "dev").mkdir(parents=True)
            (repo / "scripts" / "cmux-next").mkdir(parents=True)
            (repo / "cmux-tui" / "crates" / "cmux-rd-host" / "src").mkdir(parents=True)
            (repo / "Native" / "OptChat" / "optchat-chief" / "src").mkdir(parents=True)

            shutil.copy2(HYDRATE_PY, repo / "scripts" / "dev" / "prism-hydrate-artifacts.py")
            for rel in ("scripts/cmux-next/build-screen-sharing-helper.sh", "scripts/cmux-next/build-optchat-chief.sh"):
                shutil.copy2(REPO_ROOT / rel, repo / rel)
                os.chmod(repo / rel, 0o755)
            (repo / "cmux-tui" / "crates" / "cmux-rd-host" / "Cargo.toml").write_text("[package]\nname=\"cmux-rd-host\"\n", encoding="utf-8")
            (repo / "cmux-tui" / "crates" / "cmux-rd-host" / "src" / "main.rs").write_text("fn main() {}\n", encoding="utf-8")
            (repo / "Native" / "OptChat" / "optchat-chief" / "Cargo.toml").write_text("[package]\nname=\"optchat-chief\"\n", encoding="utf-8")
            (repo / "Native" / "OptChat" / "optchat-chief" / "Cargo.lock").write_text("# lock\n", encoding="utf-8")
            (repo / "Native" / "OptChat" / "optchat-chief" / "src" / "main.rs").write_text("fn main() {}\n", encoding="utf-8")

            subprocess.run(["git", "-C", str(repo), "init", "-q"], check=True)
            subprocess.run(["git", "-C", str(repo), "config", "user.name", "t"], check=True)
            subprocess.run(["git", "-C", str(repo), "config", "user.email", "t@e.invalid"], check=True)
            subprocess.run(["git", "-C", str(repo), "add", "."], check=True)
            subprocess.run(["git", "-C", str(repo), "commit", "-q", "-m", "init"], check=True)
            commit = subprocess.check_output(["git", "-C", str(repo), "rev-parse", "HEAD"], text=True).strip()

            cas_dir = base / "cas"; ac_dir = base / "ac"
            cas_dir.mkdir(); ac_dir.mkdir()
            sock = base / "prismd.sock"
            proc = subprocess.Popen(
                [str(real_prismd), "serve", str(cas_dir), "--read-only", "--socket", str(sock), "--ac-cache-dir", str(ac_dir), "--ac-cache-mb", "16"],
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            )
            self.addCleanup(lambda: (proc.terminate(), proc.wait(timeout=5)))
            for _ in range(50):
                if sock.exists(): break
                time.sleep(0.05)

            prism_env = {
                "PRISM_ARTIFACT_BIN": str(real_art),
                "PRISM_DAEMON_SOCKET": str(sock),
                "CMUX_PRISM_ARTIFACT_STORE": str(cas_dir),
            }
            cli_env = {**os.environ, **prism_env}

            minimal_bin = base / "minimal-bin"
            minimal_bin.mkdir()
            for tool in ("bash", "dirname", "python3", "git", "awk", "cut", "sha256sum", "shasum", "mktemp", "mkdir", "cp", "mv", "rm", "chmod", "grep", "uname", "cmp"):
                found = shutil.which(tool)
                if found:
                    os.symlink(found, minimal_bin / tool)

            # 1. Screen Sharing helper e2e hydration without cargo
            sh_key = subprocess.check_output(
                ["bash", str(repo / "scripts" / "cmux-next" / "build-screen-sharing-helper.sh"), "--print-key"],
                cwd=str(repo), text=True,
            ).strip()
            sh_src = base / "sh-src"; sh_src.mkdir()
            (sh_src / "cmux-screen-sharing").write_bytes(b"#!/bin/sh\necho rd-ok\n")
            os.chmod(sh_src / "cmux-screen-sharing", 0o755)
            pub_sh = subprocess.run(
                [sys.executable, "-I", str(HYDRATE_PY), "publish", "--artifact", "screen-sharing-helper", "--repo", str(repo), "--key", f"{sh_key}-arm64", "--src", str(sh_src), "--json"],
                env=cli_env, capture_output=True, text=True, check=False,
            )
            self.assertEqual(pub_sh.returncode, 0, pub_sh.stdout + pub_sh.stderr)
            self.assertTrue(json.loads(pub_sh.stdout)["stored"])

            sh_cache = base / "sh-cache"
            r_sh = subprocess.run(
                ["bash", str(repo / "scripts" / "cmux-next" / "build-screen-sharing-helper.sh"), "--cached-only", "--print-path"],
                cwd=str(repo),
                env={"PATH": str(minimal_bin), "HOME": str(base), "CMUX_NEXT_SCREEN_HELPER_ARCHS": "arm64", "CMUX_NEXT_SCREEN_HELPER_CACHE": str(sh_cache), **prism_env},
                capture_output=True, text=True, check=False,
            )
            self.assertEqual(r_sh.returncode, 0, r_sh.stdout + r_sh.stderr)
            self.assertIn("from prism-cas", r_sh.stderr)
            sh_bin = Path(r_sh.stdout.strip())
            self.assertTrue(sh_bin.is_file() and os.access(sh_bin, os.X_OK))
            self.assertIn("source=prism-cas", Path(f"{sh_bin}.ref").read_text(encoding="utf-8"))

            # 2. optchat-chief e2e hydration without cargo
            oc_src = base / "oc-src"; oc_src.mkdir()
            (oc_src / "optchat-chief").write_bytes(b"#!/bin/sh\necho chief-ok\n")
            os.chmod(oc_src / "optchat-chief", 0o755)
            pub_oc = subprocess.run(
                [sys.executable, "-I", str(HYDRATE_PY), "publish", "--artifact", "optchat-chief", "--repo", str(repo), "--key", f"{commit}-default-arm64", "--src", str(oc_src), "--json"],
                env=cli_env, capture_output=True, text=True, check=False,
            )
            self.assertEqual(pub_oc.returncode, 0, pub_oc.stdout + pub_oc.stderr)
            self.assertTrue(json.loads(pub_oc.stdout)["stored"])

            oc_cache = base / "oc-cache"
            r_oc = subprocess.run(
                ["bash", str(repo / "scripts" / "cmux-next" / "build-optchat-chief.sh"), "--cached-only", "--print-path"],
                cwd=str(repo),
                env={"PATH": str(minimal_bin), "HOME": str(base), "CMUX_NEXT_OPTCHAT_CHIEF_ARCHS": "arm64", "CMUX_NEXT_OPTCHAT_CHIEF_CACHE": str(oc_cache), **prism_env},
                capture_output=True, text=True, check=False,
            )
            self.assertEqual(r_oc.returncode, 0, r_oc.stdout + r_oc.stderr)
            self.assertIn("from prism-cas", r_oc.stderr)
            oc_bin = Path(r_oc.stdout.strip())
            self.assertTrue(oc_bin.is_file() and os.access(oc_bin, os.X_OK))
            self.assertIn("source=prism-cas", Path(f"{oc_bin}.ref").read_text(encoding="utf-8"))

if __name__ == "__main__":
    unittest.main()
