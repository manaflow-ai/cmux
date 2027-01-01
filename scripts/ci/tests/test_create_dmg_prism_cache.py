#!/usr/bin/env python3
"""Unit + live prism-artifact/prismd integration tests for create_dmg_prism_cache."""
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
import unittest

CI_DIR = Path(__file__).resolve().parents[1]
if str(CI_DIR) not in sys.path:
    sys.path.insert(0, str(CI_DIR))

import create_dmg_prism_cache as cache  # noqa: E402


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
    for dp, dns, fns in os.walk(target, followlinks=False):
        dns.sort(); fns.sort()
        for fn in fns:
            fp = Path(dp) / fn
            if fp.is_symlink():
                continue
            h.update(fp.relative_to(target).as_posix().encode())
            h.update(fp.read_bytes())
    mh = h.hexdigest()
    snap = store / "snaps" / mh
    if snap.exists():
        shutil.rmtree(snap)
    snap.parent.mkdir(parents=True, exist_ok=True)
    # Mirror real prism-artifact behavior: copy regular files, skip symlinks.
    for dp, dns, fns in os.walk(target, followlinks=False):
        for fn in fns:
            fp = Path(dp) / fn
            if fp.is_symlink():
                continue
            dst = snap / fp.relative_to(target)
            dst.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(fp, dst)
    print(json.dumps({"manifest_hash": mh, "content_digest": mh}))
elif cmd == "materialize":
    snap = store / "snaps" / args["manifest"]
    dest = Path(args["dest"])
    if not snap.is_dir():
        sys.exit(2)
    shutil.copytree(snap, dest)
    print(json.dumps({"manifest_hash": args["manifest"], "bytes_restored": 1234}))
""",
        encoding="utf-8",
    )
    bin_path.chmod(0o755)


def _make_create_dmg_lib(lib_dir: Path, version: str = "7.2.0") -> None:
    pkg = lib_dir / "node_modules" / "create-dmg"
    pkg.mkdir(parents=True, exist_ok=True)
    (pkg / "cli.js").write_text("#!/usr/bin/env node\nconsole.log('create-dmg-ok');\n", encoding="utf-8")
    (pkg / "cli.js").chmod(0o755)
    (pkg / "package.json").write_text(json.dumps({"name": "create-dmg", "version": version}), encoding="utf-8")
    addon = pkg / "node_modules" / "fs-xattr" / "build" / "Release"
    addon.mkdir(parents=True, exist_ok=True)
    (addon / "xattr.node").write_bytes(b"\x7fELFnative-addon" * 256)
    bin_dir = lib_dir / "node_modules" / ".bin"
    bin_dir.mkdir(parents=True, exist_ok=True)
    os.symlink("../create-dmg/cli.js", bin_dir / "create-dmg")


class CreateDmgPrismCacheTests(unittest.TestCase):
    def test_yield_if_set_disable_and_inactive_guard(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            sock = Path(td) / "prismd.sock"
            srv = _FakePrismACServer(str(sock))
            t = threading.Thread(target=srv.serve_forever, daemon=True, kwargs={"poll_interval": 0.01})
            t.start()
            try:
                self.assertEqual(cache.resolve_prismd_socket({"PRISM_DAEMON_SOCKET": ""}), "")
                self.assertEqual(cache.resolve_prismd_socket({"PRISM_DAEMON_SOCKET": str(sock)}), str(sock))
                self.assertEqual(
                    cache.resolve_prismd_socket({"PRISM_DAEMON_SOCKET": str(sock), "CMUX_CREATE_DMG_NO_PRISM_CACHE": "1"}),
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

    def test_store_restore_symlinks_and_early_cutoff(self) -> None:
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
                src_lib = tmp / "src-lib"
                _make_create_dmg_lib(src_lib)

                # Miss before store
                dest_lib = tmp / "dest-lib"
                miss = cache.restore_create_dmg(version="7.2.0", node_abi="127", dest_lib=dest_lib, os_name="darwin", arch="arm64", env=env)
                self.assertFalse(miss["hit"])
                self.assertEqual(miss["reason"], "ac_miss")

                # Cold store
                st1 = cache.store_create_dmg(version="7.2.0", node_abi="127", src_lib=src_lib, os_name="darwin", arch="arm64", env=env)
                self.assertTrue(st1["stored"], st1)
                self.assertFalse(st1["early_cutoff"])
                self.assertEqual(srv.puts, 1)

                # Second store hits Buck2 output-digest early cutoff (zero extra PUT)
                st2 = cache.store_create_dmg(version="7.2.0", node_abi="127", src_lib=src_lib, os_name="darwin", arch="arm64", env=env)
                self.assertTrue(st2["stored"])
                self.assertTrue(st2["early_cutoff"])
                self.assertEqual(srv.puts, 1)

                # Warm CAS restore into fresh dest_lib (including relative symlink)
                hit1 = cache.restore_create_dmg(version="7.2.0", node_abi="127", dest_lib=dest_lib, os_name="darwin", arch="arm64", env=env)
                self.assertTrue(hit1["hit"], hit1)
                self.assertFalse(hit1["early_cutoff"])
                self.assertEqual(hit1["source"], "prism-cas")
                self.assertTrue((dest_lib / "node_modules" / "create-dmg" / "cli.js").is_file())
                sym = dest_lib / "node_modules" / ".bin" / "create-dmg"
                self.assertTrue(sym.is_symlink())
                self.assertEqual(os.readlink(sym), "../create-dmg/cli.js")

                # Repeated restore into same dest_lib hits Buck2 early cutoff
                hit2 = cache.restore_create_dmg(version="7.2.0", node_abi="127", dest_lib=dest_lib, os_name="darwin", arch="arm64", env=env)
                self.assertTrue(hit2["hit"])
                self.assertTrue(hit2["early_cutoff"])
                self.assertEqual(hit2["source"], "prism-l1-ac")

                # Different node ABI misses cleanly
                abi_miss = cache.restore_create_dmg(version="7.2.0", node_abi="131", dest_lib=tmp / "abi131", os_name="darwin", arch="arm64", env=env)
                self.assertFalse(abi_miss["hit"])
            finally:
                srv.shutdown()
                srv.server_close()

    def test_rejects_stub_without_package_json_and_unsafe_symlinks(self) -> None:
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
                # Stub tree without package.json is rejected (protects against test stubs)
                stub = tmp / "stub-lib"
                (stub / "node_modules" / "create-dmg").mkdir(parents=True)
                (stub / "node_modules" / "create-dmg" / "cli.js").write_text("console.log('ok')\n", encoding="utf-8")
                r1 = cache.store_create_dmg(version="7.2.0", node_abi="127", src_lib=stub, env=env)
                self.assertFalse(r1["stored"])
                self.assertEqual(r1["reason"], "invalid_tree")

                # Escaping symlink is refused fail-closed
                bad = tmp / "bad-lib"
                _make_create_dmg_lib(bad)
                os.symlink("/etc/passwd", bad / "node_modules" / "escape")
                r2 = cache.store_create_dmg(version="7.2.0", node_abi="127", src_lib=bad, env=env)
                self.assertFalse(r2["stored"])
                self.assertEqual(r2["reason"], "unsafe_symlinks")
            finally:
                srv.shutdown()
                srv.server_close()

    def test_shell_script_end_to_end_with_prism_hit(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            sock = tmp / "prismd.sock"
            fake_bin = tmp / "prism-artifact"
            _make_fake_prism_artifact(fake_bin)
            srv = _FakePrismACServer(str(sock))
            t = threading.Thread(target=srv.serve_forever, daemon=True, kwargs={"poll_interval": 0.01})
            t.start()
            try:
                stubs = tmp / "stubs"
                stubs.mkdir()
                npm_log = tmp / "npm.log"
                (stubs / "node").write_text("#!/bin/sh\necho 127\n", encoding="utf-8")
                (stubs / "node").chmod(0o755)
                (stubs / "npm").write_text(
                    f"""#!/bin/sh
set -eu
if [ "${{1:-}}" = config ]; then echo null; exit 0; fi
echo "$*" >> "{npm_log}"
mkdir -p "$npm_config_prefix/lib/node_modules/create-dmg"
echo "console.log('ok')" > "$npm_config_prefix/lib/node_modules/create-dmg/cli.js"
echo '{{"name":"create-dmg","version":"7.2.0"}}' > "$npm_config_prefix/lib/node_modules/create-dmg/package.json"
""",
                    encoding="utf-8",
                )
                (stubs / "npm").chmod(0o755)
                gh_path = tmp / "gh_path"
                gh_path.write_text("", encoding="utf-8")

                script = CI_DIR / "nightly-steps" / "install-create-dmg.sh"
                base_env = {
                    "PATH": f"{stubs}:{os.environ.get('PATH', '')}",
                    "CREATE_DMG_VERSION": "7.2.0",
                    "GITHUB_PATH": str(gh_path),
                    "CMUX_DISABLE_RESIDENT_RELEASE_HELPERS": "1",
                    "PRISM_DAEMON_SOCKET": str(sock),
                    "PRISM_ARTIFACT_BIN": str(fake_bin),
                    "PRISM_ARTIFACT_STORE": str(tmp / "cas-store"),
                }

                # First run: cold npm install + populates Prism CAS
                rt1 = tmp / "rt1"
                rt1.mkdir()
                env1 = {**base_env, "RUNNER_TEMP": str(rt1), "CMUX_CREATE_DMG_CACHE_DIR": str(tmp / "cache1")}
                p1 = subprocess.run(["bash", str(script)], env=env1, capture_output=True, text=True, check=False)
                self.assertEqual(p1.returncode, 0, p1.stderr + p1.stdout)
                self.assertEqual(len(npm_log.read_text(encoding="utf-8").splitlines()), 1)

                # Second run: empty local cache dir, restores from Prism CAS with ZERO npm call
                rt2 = tmp / "rt2"
                rt2.mkdir()
                env2 = {**base_env, "RUNNER_TEMP": str(rt2), "CMUX_CREATE_DMG_CACHE_DIR": str(tmp / "cache2-empty")}
                p2 = subprocess.run(["bash", str(script)], env=env2, capture_output=True, text=True, check=False)
                self.assertEqual(p2.returncode, 0, p2.stderr + p2.stdout)
                self.assertIn("restored from Prism CAS", p2.stdout)
                self.assertEqual(len(npm_log.read_text(encoding="utf-8").splitlines()), 1)
                self.assertTrue((rt2 / "npm-global" / "lib" / "node_modules" / "create-dmg" / "cli.js").is_file())
            finally:
                srv.shutdown()
                srv.server_close()


if __name__ == "__main__":
    unittest.main()
