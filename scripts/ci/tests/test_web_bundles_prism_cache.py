#!/usr/bin/env python3
"""Hermetic + live-binary tests for web_bundles_prism_cache.py and ensure-web-bundles.sh."""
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

import web_bundles_prism_cache as wbpc  # noqa: E402

ENSURE_SH = CI_DIR / "ensure-web-bundles.sh"


class _ThreadingUnixHTTPServer(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
    daemon_threads = True
    allow_reuse_address = True


class _FakePrismd:
    def __init__(self, sock_path: Path, *, fail_status: int | None = None) -> None:
        self.sock_path = sock_path
        self.fail_status = fail_status
        self.store: dict[str, bytes] = {}
        self.get_calls: list[str] = []
        self.put_calls: list[tuple[str, int]] = []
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
                    parent.get_calls.append(key)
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
                    parent.put_calls.append((key, len(raw)))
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
    """Create a faithful Python stub of prism-artifact store/has/materialize for hermetic tests."""
    path.write_text(
        """#!/usr/bin/env python3
import hashlib, json, os, shutil, sys
from pathlib import Path

def dir_digest(root: Path):
    h = hashlib.sha256()
    files = 0
    total = 0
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

store = Path(opt("--store"))
if cmd == "store":
    target = Path(opt("--target"))
    key = opt("--key")
    gen = opt("--gen")
    content_digest, files, logical = dir_digest(target)
    manifest_hash = hashlib.sha256(f"manifest:{key}:{content_digest}".encode("utf-8")).hexdigest()
    snap = store / "manifests" / manifest_hash
    deduped = logical if snap.exists() else 0
    new_bytes = 0 if snap.exists() else logical
    if not snap.exists():
        snap.parent.mkdir(parents=True, exist_ok=True)
        shutil.copytree(target, snap)
    (store / "keys").mkdir(parents=True, exist_ok=True)
    meta = {
        "manifest_hash": manifest_hash,
        "content_digest": content_digest,
        "key": key,
        "generation_id": gen,
        "files": files,
        "logical_bytes": logical,
        "new_stored_bytes": new_bytes,
        "deduped_existing_bytes": deduped,
    }
    (store / "keys" / f"{key}.json").write_text(json.dumps(meta))
    (store / "manifests" / f"{manifest_hash}.json").write_text(json.dumps(meta))
    print(json.dumps(meta))
    sys.exit(0)

if cmd == "has":
    m = opt("--manifest")
    k = opt("--key")
    meta_path = (store / "manifests" / f"{m}.json") if m else (store / "keys" / f"{k}.json")
    if not meta_path.is_file():
        print(json.dumps({"present": False}))
        sys.exit(1)
    meta = json.loads(meta_path.read_text())
    snap = store / "manifests" / meta["manifest_hash"]
    if not snap.is_dir():
        print(json.dumps({"present": False}))
        sys.exit(1)
    meta["present"] = True
    print(json.dumps(meta))
    sys.exit(0)

if cmd == "materialize":
    m = opt("--manifest")
    k = opt("--key")
    dest = Path(opt("--dest"))
    meta_path = (store / "manifests" / f"{m}.json") if m else (store / "keys" / f"{k}.json")
    if not meta_path.is_file():
        sys.exit(1)
    meta = json.loads(meta_path.read_text())
    snap = store / "manifests" / meta["manifest_hash"]
    if not snap.is_dir():
        sys.exit(1)
    shutil.copytree(snap, dest, dirs_exist_ok=True)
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


def _setup_ensure_sandbox(base: Path) -> tuple[Path, Path, Path, Path, Path]:
    repo = base / "repo"
    (repo / "scripts" / "ci").mkdir(parents=True)
    (repo / "webviews").mkdir(parents=True)
    shutil.copy2(ENSURE_SH, repo / "scripts" / "ci" / "ensure-web-bundles.sh")
    shutil.copy2(CI_DIR / "web_bundles_prism_cache.py", repo / "scripts" / "ci" / "web_bundles_prism_cache.py")
    (repo / "scripts" / "webviews_bun_version.py").write_text("print('1.4.4')\n", encoding="utf-8")
    (repo / "webviews" / "package.json").write_text('{"devEngines":{"runtime":{"name":"bun","version":"1.4.4"}}}\n', encoding="utf-8")
    (repo / ".node-version").write_text("24.22.1\n", encoding="utf-8")

    bin_dir = base / "bin"
    bin_dir.mkdir()
    (bin_dir / "bun").write_text("#!/bin/sh\necho 1.4.4\n", encoding="utf-8")
    (bin_dir / "node").write_text("#!/bin/sh\necho v24.22.1\n", encoding="utf-8")
    (bin_dir / "bun").chmod(0o755)
    (bin_dir / "node").chmod(0o755)

    build_stub = base / "build-web-bundles.sh"
    build_stub.write_text(
        """#!/usr/bin/env bash
echo "$*" >> "$CALLS"
case "$1" in
  --verify) [ -f "$STATE/installed" ] ;;
  --out-root)
    mkdir -p "$2/Packages/agent-pane" "$2/Packages/pages"
    echo "pane-v1" > "$2/Packages/agent-pane/index.html"
    echo "pages-v1" > "$2/Packages/pages/index.html"
    ;;
  --from)
    [ -f "$2/Packages/agent-pane/index.html" ] && [ -f "$2/Packages/pages/index.html" ] && touch "$STATE/installed"
    ;;
esac
""",
        encoding="utf-8",
    )
    build_stub.chmod(0o755)

    cache_dir = base / "cache"
    store_dir = base / "prism-store"
    return repo, bin_dir, build_stub, cache_dir, store_dir


class WebBundlesPrismCacheTests(unittest.TestCase):
    def test_store_and_restore_roundtrip_with_fake_prism_and_prismd(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp", prefix="wb-prism-") as td:
            base = Path(td)
            fake_bin = base / "prism-artifact"
            _make_fake_prism_artifact(fake_bin)
            srv = _FakePrismd(base / "prismd.sock")
            self.addCleanup(srv.close)

            src = base / "src"
            (src / "agent-pane").mkdir(parents=True)
            (src / "agent-pane" / "bundle.js").write_text("console.log('hi');\n", encoding="utf-8")
            (src / "pages").mkdir(parents=True)
            (src / "pages" / "index.html").write_text("<html>ok</html>\n", encoding="utf-8")

            env = {
                "PRISM_ARTIFACT_BIN": str(fake_bin),
                "PRISM_DAEMON_SOCKET": str(srv.sock_path),
            }
            store_dir = str(base / "cas")
            stored = wbpc.store_web_bundles(source_key="src-key-1", src_dir=src, store_dir=store_dir, env=env)
            self.assertTrue(stored["stored"], stored)
            self.assertTrue(stored["ac_written"], stored)
            self.assertEqual(len(srv.put_calls), 1)

            dest = base / "restored"
            restored = wbpc.restore_web_bundles(source_key="src-key-1", dest_dir=dest, store_dir=store_dir, env=env)
            self.assertTrue(restored["hit"], restored)
            self.assertEqual(restored["source"], "prismd_ac+cas")
            self.assertEqual(restored["content_digest"], stored["content_digest"])
            self.assertEqual((dest / "agent-pane" / "bundle.js").read_text(encoding="utf-8"), "console.log('hi');\n")
            self.assertEqual((dest / "pages" / "index.html").read_text(encoding="utf-8"), "<html>ok</html>\n")

            # Tampered AC receipt (mismatched content_digest) MUST be rejected!
            ac_key = f"{wbpc.PRISM_AC_SCOPE}/{wbpc.ac_digest_for_source('src-key-1')}"
            bad_receipt = json.loads(srv.store[ac_key].decode("utf-8"))
            bad_receipt["content_digest"] = "0" * 64
            srv.store[ac_key] = json.dumps(bad_receipt).encode("utf-8")
            dest_bad = base / "restored-bad"
            rejected = wbpc.restore_web_bundles(source_key="src-key-1", dest_dir=dest_bad, store_dir=store_dir, env=env)
            self.assertFalse(rejected["hit"])
            self.assertEqual(rejected["reason"], "ac_digest_mismatch")
            self.assertFalse(dest_bad.exists())

    def test_ensure_web_bundles_e2e_miss_then_prism_hit_and_opt_outs(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp", prefix="wb-ensure-") as td:
            base = Path(td)
            repo, bin_dir, build_stub, cache_dir, store_dir = _setup_ensure_sandbox(base)
            fake_bin = base / "prism-artifact"
            _make_fake_prism_artifact(fake_bin)
            srv = _FakePrismd(base / "prismd.sock")
            self.addCleanup(srv.close)

            def run_ensure(extra_env: dict[str, str], state_dir: Path, calls_file: Path) -> subprocess.CompletedProcess[str]:
                state_dir.mkdir(parents=True, exist_ok=True)
                calls_file.write_text("", encoding="utf-8")
                env = {
                    "PATH": f"{bin_dir}:{os.environ.get('PATH', '/usr/bin:/bin')}",
                    "HOME": str(base / "home"),
                    "CALLS": str(calls_file),
                    "STATE": str(state_dir),
                    "CMUX_WEB_BUNDLES_BUILD": str(build_stub),
                    "CMUX_WEB_BUNDLES_KEY": "k-prism-e2e",
                    "CMUX_CI_CACHE_DIR": str(cache_dir),
                    "CMUX_WEB_BUNDLES_PRISM_STORE": str(store_dir),
                    "PRISM_ARTIFACT_BIN": str(fake_bin),
                    "PRISM_DAEMON_SOCKET": str(srv.sock_path),
                }
                env.update(extra_env)
                return subprocess.run(
                    ["bash", str(repo / "scripts" / "ci" / "ensure-web-bundles.sh")],
                    cwd=str(repo),
                    env=env,
                    capture_output=True,
                    text=True,
                    timeout=30,
                    check=False,
                )

            # 1. Cold miss: builds once, stores in Prism CAS + prismd L1 AC.
            calls1 = base / "calls1"
            r1 = run_ensure({}, base / "state1", calls1)
            self.assertEqual(r1.returncode, 0, r1.stdout + r1.stderr)
            self.assertIn("--out-root", calls1.read_text(encoding="utf-8"))
            self.assertEqual(len(srv.put_calls), 1)

            # 2. Wipe node-local web-bundles dir (simulating fresh slot / eviction), keep Prism CAS store!
            shutil.rmtree(cache_dir / "web-bundles")
            calls2 = base / "calls2"
            r2 = run_ensure({}, base / "state2", calls2)
            self.assertEqual(r2.returncode, 0, r2.stdout + r2.stderr)
            self.assertNotIn("--out-root", calls2.read_text(encoding="utf-8"), "Prism CAS hit must skip build!")
            self.assertIn("--from", calls2.read_text(encoding="utf-8"))
            self.assertIn("restored from Prism CAS", r2.stdout)

            # 3. Rule #0 / disable opt-outs skip Prism cache and fall back to normal build.
            for label, opt_env in (
                ("no_prism_cache", {"CMUX_WEB_BUNDLES_NO_PRISM_CACHE": "1"}),
                ("prismd_disable", {"CMUX_PRISMD_DISABLE": "1"}),
                ("prism_daemon_0", {"CMUX_PRISM_DAEMON": "0"}),
                ("empty_bin", {"PRISM_ARTIFACT_BIN": ""}),
            ):
                shutil.rmtree(cache_dir / "web-bundles", ignore_errors=True)
                calls_opt = base / f"calls_{label}"
                ro = run_ensure(opt_env, base / f"state_{label}", calls_opt)
                self.assertEqual(ro.returncode, 0, f"{label}: {ro.stdout}\n{ro.stderr}")
                self.assertIn("--out-root", calls_opt.read_text(encoding="utf-8"), f"{label} must rebuild")

            # 4. HTTP 500 from prismd fails open cleanly (still restores via local CAS or rebuilds!).
            bad_srv = _FakePrismd(base / "bad.sock", fail_status=500)
            self.addCleanup(bad_srv.close)
            shutil.rmtree(cache_dir / "web-bundles", ignore_errors=True)
            calls_500 = base / "calls_500"
            r500 = run_ensure({"PRISM_DAEMON_SOCKET": str(bad_srv.sock_path)}, base / "state_500", calls_500)
            self.assertEqual(r500.returncode, 0, r500.stdout + r500.stderr)

            # 5. Broken prism-artifact binary fails open cleanly and rebuilds.
            broken_bin = base / "broken-prism-artifact"
            broken_bin.write_text("#!/bin/sh\necho boom >&2\nexit 17\n", encoding="utf-8")
            broken_bin.chmod(0o755)
            shutil.rmtree(cache_dir / "web-bundles", ignore_errors=True)
            calls_broken = base / "calls_broken"
            rb = run_ensure({"PRISM_ARTIFACT_BIN": str(broken_bin)}, base / "state_broken", calls_broken)
            self.assertEqual(rb.returncode, 0, rb.stdout + rb.stderr)
            self.assertIn("--out-root", calls_broken.read_text(encoding="utf-8"))

    def test_real_prism_artifact_and_prismd_end_to_end_when_installed(self) -> None:
        real_art = Path("/opt/cmux/prism/prism-artifact")
        real_prismd = Path("/opt/cmux/prism/prismd")
        if not (real_art.is_file() and os.access(real_art, os.X_OK) and real_prismd.is_file() and os.access(real_prismd, os.X_OK)):
            self.skipTest("real /opt/cmux/prism binaries not installed on this host")

        with tempfile.TemporaryDirectory(dir="/tmp", prefix="wb-real-prism-") as td:
            base = Path(td)
            cas_dir = base / "cas"
            ac_dir = base / "ac"
            cas_dir.mkdir()
            ac_dir.mkdir()
            sock = base / "prismd.sock"
            proc = subprocess.Popen(
                [
                    str(real_prismd),
                    "serve",
                    str(cas_dir),
                    "--read-only",
                    "--socket",
                    str(sock),
                    "--ac-cache-dir",
                    str(ac_dir),
                    "--ac-cache-mb",
                    "16",
                ],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            self.addCleanup(lambda: (proc.terminate(), proc.wait(timeout=5)))
            for _ in range(50):
                if sock.exists() and wbpc.probe_socket(str(sock)):
                    break
                time.sleep(0.05)
            self.assertTrue(wbpc.probe_socket(str(sock)), "real prismd failed to bind socket")

            env = {
                "PRISM_ARTIFACT_BIN": str(real_art),
                "PRISM_DAEMON_SOCKET": str(sock),
            }
            src1 = base / "v1"
            (src1 / "agent-pane").mkdir(parents=True)
            shared_payload = "export const VENDOR = '" + ("A" * 4096) + "';\n"
            (src1 / "agent-pane" / "vendor.js").write_text(shared_payload, encoding="utf-8")
            (src1 / "agent-pane" / "app.js").write_text("console.log('v1');\n", encoding="utf-8")

            s1 = wbpc.store_web_bundles(source_key="real-key-v1", src_dir=src1, store_dir=str(cas_dir), env=env)
            self.assertTrue(s1["stored"], s1)
            self.assertTrue(s1["ac_written"], s1)
            self.assertEqual(s1["files"], 2)

            # Second commit shares vendor.js -> real prism-artifact deduplicates it!
            src2 = base / "v2"
            (src2 / "agent-pane").mkdir(parents=True)
            (src2 / "agent-pane" / "vendor.js").write_text(shared_payload, encoding="utf-8")
            (src2 / "agent-pane" / "app.js").write_text("console.log('v2');\n", encoding="utf-8")
            s2 = wbpc.store_web_bundles(source_key="real-key-v2", src_dir=src2, store_dir=str(cas_dir), env=env)
            self.assertTrue(s2["stored"], s2)
            self.assertGreater(s2["deduped_existing_bytes"], 4000, f"expected vendor.js dedup: {s2}")

            dest = base / "restored-v1"
            r1 = wbpc.restore_web_bundles(source_key="real-key-v1", dest_dir=dest, store_dir=str(cas_dir), env=env)
            self.assertTrue(r1["hit"], r1)
            self.assertEqual(r1["source"], "prismd_ac+cas")
            self.assertEqual(r1["content_digest"], s1["content_digest"])
            self.assertEqual((dest / "agent-pane" / "app.js").read_text(encoding="utf-8"), "console.log('v1');\n")
            self.assertEqual((dest / "agent-pane" / "vendor.js").read_text(encoding="utf-8"), shared_payload)


def _run_one_parallel_case(item):
    cls_name, method_name = item
    case = globals()[cls_name](method_name)
    result = unittest.TestResult()
    case.run(result)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _maybe_run_parallel() -> None:
    import concurrent.futures as _cf
    import multiprocessing as _mp
    import os as _os
    import sys as _sys
    import threading as _th
    import time as _time

    if (
        len(_sys.argv) != 1
        or _os.environ.get("CMUX_TEST_WEB_BUNDLES_PRISM_CACHE_SERIAL") == "1"
        or _th.active_count() != 1
        or _mp.current_process().daemon
        or not hasattr(_os, "fork")
    ):
        return
    loader = unittest.defaultTestLoader
    classes = []
    work = []
    for name, obj in list(globals().items()):
        if isinstance(obj, type) and issubclass(obj, unittest.TestCase) and obj is not unittest.TestCase:
            if obj.__module__ != __name__:
                continue
            methods = loader.getTestCaseNames(obj)
            if methods:
                classes.append(obj)
                for method in methods:
                    work.append((name, method))
    workers = min(_os.cpu_count() or 1, 8, len(work))
    if workers <= 1 or len(work) < 2:
        return
    started = _time.monotonic()
    setup_classes = []
    total_run = 0
    all_failures = []
    all_errors = []
    total_skipped = total_xfail = total_xpass = 0
    try:
        for cls in classes:
            cls.setUpClass()
            setup_classes.append(cls)
        ctx = _mp.get_context("fork")
        with _cf.ProcessPoolExecutor(max_workers=workers, mp_context=ctx) as pool:
            for ran, fails, errs, sk, xf, xp in pool.map(_run_one_parallel_case, work):
                total_run += ran
                all_failures.extend(fails)
                all_errors.extend(errs)
                total_skipped += sk
                total_xfail += xf
                total_xpass += xp
    finally:
        for cls in reversed(setup_classes):
            try:
                cls.tearDownClass()
            finally:
                cls.doClassCleanups()
    elapsed = _time.monotonic() - started
    out = _sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\nERROR: " + desc + "\n" + "-" * 70 + "\n")
        out.write(err + ("" if err.endswith("\n") else "\n"))
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\nFAIL: " + desc + "\n" + "-" * 70 + "\n")
        out.write(err + ("" if err.endswith("\n") else "\n"))
    out.write("-" * 70 + "\n")
    out.write(f"Ran {total_run} test{'' if total_run == 1 else 's'} in {elapsed:.3f}s\n\n")
    infos = []
    ok = not all_failures and not all_errors and not total_xpass
    out.write("OK" if ok else "FAILED")
    if all_failures:
        infos.append(f"failures={len(all_failures)}")
    if all_errors:
        infos.append(f"errors={len(all_errors)}")
    if total_skipped:
        infos.append(f"skipped={total_skipped}")
    if total_xfail:
        infos.append(f"expected failures={total_xfail}")
    if total_xpass:
        infos.append(f"unexpected successes={total_xpass}")
    if infos:
        out.write(f" ({', '.join(infos)})")
    out.write("\n")
    out.flush()
    _sys.exit(0 if ok else 1)


if __name__ == "__main__":
    _maybe_run_parallel()
    unittest.main()
