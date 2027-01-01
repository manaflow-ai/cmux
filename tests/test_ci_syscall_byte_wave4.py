#!/usr/bin/env python3
"""Unit and bit-exactness tests for Syscall & Byte-Level Performance Wave 4."""
from __future__ import annotations

import argparse
import gzip
import hashlib
import http.server
import importlib.util
import json
import os
import socket
import subprocess
import sys
import tempfile
import threading
import unittest
import urllib.request
from pathlib import Path
from unittest import mock

import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind (Local Network prompt): tools/test_python_http_server_no_lookup.py

ROOT = Path(__file__).resolve().parents[1]
CI = ROOT / "scripts" / "ci"
if str(CI) not in sys.path:
    sys.path.insert(0, str(CI))

import asc_developer_id_app  # noqa: E402
import deadline_http  # noqa: E402
import gh_http  # noqa: E402
import git_bundle_list  # noqa: E402
import nightly_next_retry_guard  # noqa: E402
import nightly_version  # noqa: E402
import owned_spm_scratch  # noqa: E402
import screen_sharing_helper_release  # noqa: E402
import swiftpm_build_metrics  # noqa: E402
import workflow_liveness_audit  # noqa: E402


def _load_file(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


linux_archive = _load_file("linux_archive_wave4", CI / "linux-archive.py")
notify_indexnow = _load_file("notify_indexnow_wave4", CI / "notify-indexnow.py")
swift_suite_outcomes = _load_file("swift_suite_outcomes_wave4", CI / "package-test-lane" / "swift_suite_outcomes.py")


class _KeepAliveServer:
    def __init__(self, handler_fn):
        self.stats = {"accepts": 0, "requests": 0, "lock": threading.Lock()}
        stats = self.stats

        class Server(http.server.ThreadingHTTPServer):
            def get_request(self):
                conn, addr = super().get_request()
                try:
                    conn.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                except OSError:
                    pass
                with stats["lock"]:
                    stats["accepts"] += 1
                return conn, addr

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, fmt, *args):
                return

            def _handle(self):
                with stats["lock"]:
                    stats["requests"] += 1
                clen = int(self.headers.get("Content-Length", "0") or 0)
                req_body = self.rfile.read(clen) if clen > 0 else b""
                status, headers, body = handler_fn(self.command, self.path, dict(self.headers), req_body)
                self.send_response(status)
                has_cl = any(k.lower() == "content-length" for k in headers)
                for k, v in headers.items():
                    self.send_header(k, v)
                if not has_cl:
                    self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                if self.command != "HEAD" and body:
                    self.wfile.write(body)

            do_GET = _handle
            do_HEAD = _handle
            do_POST = _handle

        self.server = Server(("127.0.0.1", 0), Handler)
        self.thread = threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True)
        self.thread.start()
        self.url = f"http://127.0.0.1:{self.server.server_address[1]}"

    def stop(self):
        self.server.shutdown()
        self.server.server_close()


class KeepAliveMigrationTests(unittest.TestCase):
    def test_gh_http_reuses_single_keepalive_socket_and_honors_patch(self):
        def handler(method, path, headers, body):
            return 200, {"Content-Type": "application/json"}, b'{"ok":true}'

        srv = _KeepAliveServer(handler)
        self.addCleanup(srv.stop)
        gh_http._HTTP_POOL.close()
        self.addCleanup(gh_http._HTTP_POOL.close)

        for i in range(6):
            status, body, _ = gh_http.request(f"{srv.url}/repos/o/r/pulls/{i}")
            self.assertEqual((status, body), (200, b'{"ok":true}'))
        self.assertEqual(srv.stats["requests"], 6)
        self.assertEqual(srv.stats["accepts"], 1)

        with mock.patch.object(deadline_http, "request", return_value=(200, b"patched", deadline_http.Headers({}))):
            status, body, _ = gh_http.request(f"{srv.url}/patched")
            self.assertEqual((status, body), (200, b"patched"))

    def test_git_bundle_list_and_migrated_readers_reuse_keepalive_socket(self):
        gz_payload = gzip.compress(json.dumps({"records": [], "more": False}).encode("utf-8"))

        def handler(method, path, headers, body):
            if path == "/list":
                return 200, {}, b"bundle-list"
            if path == "/base":
                return 200, {}, b"0123456789abcdef"
            if path == "/missing":
                return 404, {}, b"not found"
            if path == "/feed.xml":
                return 200, {}, b"<rss></rss>"
            if path.startswith("/v1/github/timing/records"):
                return 200, {"Content-Encoding": "gzip"}, gz_payload
            if path.startswith("/v1/jobs/history"):
                return 200, {"Content-Type": "application/json"}, b'{"jobs":[],"has_more":false}'
            return 200, {}, b"ok"

        srv = _KeepAliveServer(handler)
        self.addCleanup(srv.stop)
        for mod in (git_bundle_list, asc_developer_id_app, nightly_next_retry_guard,
                    workflow_liveness_audit, notify_indexnow, swift_suite_outcomes):
            mod._HTTP_POOL.close()
            self.addCleanup(mod._HTTP_POOL.close)
        nightly_version._http_pool().close()
        self.addCleanup(lambda: nightly_version._http_pool().close())
        screen_sharing_helper_release._http_pool().close()
        self.addCleanup(lambda: screen_sharing_helper_release._http_pool().close())

        self.assertEqual(git_bundle_list.http_get(f"{srv.url}/list"), b"bundle-list")
        self.assertEqual(git_bundle_list.http_get(f"{srv.url}/base", byte_range=8), b"01234567")
        self.assertIsNone(git_bundle_list.http_get(f"{srv.url}/missing"))

        self.assertEqual(nightly_version.fetch(f"{srv.url}/feed.xml"), b"<rss></rss>")
        self.assertEqual(nightly_version.fetch(f"{srv.url}/feed.xml"), b"<rss></rss>")
        self.assertEqual(notify_indexnow.request(f"{srv.url}/list"), (200, b"bundle-list"))
        self.assertIsNone(swift_suite_outcomes.prior_failure(srv.url, {"ref": "a" * 40, "context": "b" * 64, "key": "c" * 64}, 1000.0))

        # file:// URLs with raise_errors=True (e.g. protocol_skew_check tests) return 200 cleanly.
        with tempfile.TemporaryDirectory() as tmp:
            f = Path(tmp) / "sample.xml"
            f.write_text("<rss/>", encoding="utf-8")
            pool = deadline_http.ConnectionPool(max_per_host=2)
            self.addCleanup(pool.close)
            status, body, _ = pool.request(f.as_uri(), 5.0, follow_redirects=True, raise_errors=True)
            self.assertEqual((status, body), (200, b"<rss/>"))

        # Fresh-socket RemoteDisconnected raises immediately (1 request, not 2) so callers own retry count.
        drops = {"n": 0}
        done = threading.Event()
        sock_srv = socket.socket()
        sock_srv.bind(("127.0.0.1", 0))
        sock_srv.listen()
        sock_srv.settimeout(0.05)
        port = sock_srv.getsockname()[1]

        def drop_immediately():
            while not done.is_set():
                try:
                    c, _ = sock_srv.accept()
                except OSError:
                    continue
                with c:
                    c.recv(4096)
                    drops["n"] += 1

        t = threading.Thread(target=drop_immediately, daemon=True)
        t.start()
        self.addCleanup(lambda: (done.set(), t.join(2), sock_srv.close()))
        fresh_pool = deadline_http.ConnectionPool(max_per_host=2)
        self.addCleanup(fresh_pool.close)
        with self.assertRaises(OSError):
            fresh_pool.request(f"http://127.0.0.1:{port}/drop", 5.0, follow_redirects=True, raise_errors=True)
        self.assertEqual(drops["n"], 1)

        with mock.patch.object(asc_developer_id_app, "API_BASE", srv.url):
            asc = asc_developer_id_app.http_client("tok")
            self.assertEqual(asc("GET", "/v1/jobs/history")[0], 200)
            self.assertEqual(asc("GET", "/v1/jobs/history")[0], 200)
        with mock.patch.dict(os.environ, {"CMUX_NIGHTLY_NEXT_PRECHECK_RESULTS": srv.url}):
            self.assertFalse(nightly_next_retry_guard.compile_check_failed("o/r", "a" * 40))

        with mock.patch.object(workflow_liveness_audit, "CONTROLLER", srv.url):
            self.assertEqual(dict(workflow_liveness_audit.fetch_titles(100, 200)), {})


class SyscallAndScandirWave4Tests(unittest.TestCase):
    def setUp(self):
        env_p = mock.patch.dict(os.environ, {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"})
        env_p.start()
        self.addCleanup(env_p.stop)

    def test_owned_spm_scratch_scandir_tree_bytes_job_worker_pid_and_mirror(self):
        # job_worker_pid: real call succeeds cleanly and monkeypatched run_bounded fallback still works
        got = owned_spm_scratch.job_worker_pid(os.getpid())
        self.assertIsInstance(got, int)
        table = {"100": "50 python3", "50": "10 /opt/runner/Runner.Worker"}
        def fake_run(cmd, **kwargs):
            return subprocess.CompletedProcess(cmd, 0, stdout=table[cmd[-1]] + "\n", stderr="")
        with mock.patch.object(owned_spm_scratch, "run_bounded", fake_run):
            self.assertEqual(owned_spm_scratch.job_worker_pid(100), 50)

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            # tree_bytes + entries + sweep_trash
            scratch = root / "scratch"
            (scratch / "keep1" / "sub").mkdir(parents=True)
            (scratch / "keep1" / "sub" / "a.bin").write_bytes(b"x" * 100)
            (scratch / "keep1" / "b.bin").write_bytes(b"y" * 250)
            (scratch / ".trash-old").mkdir()
            (scratch / ".trash-old" / "junk").write_bytes(b"z")
            self.assertEqual(owned_spm_scratch.tree_bytes(scratch / "keep1"), 350)
            self.assertEqual(owned_spm_scratch.entries(scratch), [scratch / "keep1"])
            owned_spm_scratch.sweep_trash(scratch)
            self.assertFalse((scratch / ".trash-old").exists())

            # mirror: copy, keep unchanged, remove stale, preserve Package .build
            ws = root / "ws"
            ws.mkdir()
            def git(*args):
                return subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "-C", str(ws), *args], check=True, text=True, capture_output=True)
            git("init", "-q")
            git("config", "user.email", "t@example.com")
            git("config", "user.name", "T")
            (ws / "Pkg").mkdir()
            (ws / "Pkg" / "Package.swift").write_text("// pkg\n", encoding="utf-8")
            (ws / "Pkg" / "main.swift").write_text("print(1)\n", encoding="utf-8")
            git("add", ".")
            git("commit", "-q", "-m", "init")

            src = root / "src"
            res1 = owned_spm_scratch.mirror(ws, src)
            self.assertGreater(res1["copied"], 0)
            (src / "Pkg" / ".build").mkdir()
            (src / "Pkg" / ".build" / "build.db").write_bytes(b"keep-me")
            (src / "stale.txt").write_text("bye\n", encoding="utf-8")
            res2 = owned_spm_scratch.mirror(ws, src)
            self.assertEqual(res2["copied"], 0)
            self.assertGreater(res2["kept"], 0)
            self.assertEqual(res2["removed"], 1)
            self.assertTrue((src / "Pkg" / ".build" / "build.db").is_file())
            self.assertFalse((src / "stale.txt").exists())

    def test_swiftpm_build_metrics_scandir_and_batched_rev_parse(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            def git(*args):
                return subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "-C", str(repo), *args], check=True, text=True, capture_output=True)
            git("init", "-q")
            git("config", "user.email", "t@example.com")
            git("config", "user.name", "T")
            pkg = repo / "Packages" / "Demo"
            pkg.mkdir(parents=True)
            (pkg / "Package.swift").write_text('let p = Package(name: "DemoMod")\n', encoding="utf-8")
            (pkg / "A.swift").write_text("let a = 1\n", encoding="utf-8")
            git("add", ".")
            git("commit", "-q", "-m", "init")
            # Modify one file to exercise working-bytes _sha256_file path
            (pkg / "A.swift").write_text("let a = 2\n", encoding="utf-8")

            ident = swiftpm_build_metrics.source_identity(repo)
            self.assertEqual(ident["revision"], git("rev-parse", "HEAD").stdout.strip())
            self.assertEqual(ident["tree"], git("rev-parse", "HEAD^{tree}").stdout.strip())
            self.assertEqual(ident["input_count"], 2)
            self.assertTrue(swiftpm_build_metrics.declared_owner(repo, ['"DemoMod.Foo.bar", referenced from:']))
            self.assertFalse(swiftpm_build_metrics.declared_owner(repo, ['"OtherMod.Foo.bar", referenced from:']))

            # clear_whole_build
            mod_build = pkg / ".build" / "arm64-apple-macosx" / "debug" / "DemoMod.build"
            mod_build.mkdir(parents=True)
            (mod_build / "A.swift.o").write_bytes(b"obj")
            (mod_build / "A.swiftdeps").write_bytes(b"deps")
            (mod_build / "output-file-map.json").write_text("{}", encoding="utf-8")
            (pkg / ".build" / "build.db").write_bytes(b"db")
            cleared = swiftpm_build_metrics.clear_whole_build(pkg)
            self.assertEqual(cleared, ["arm64-apple-macosx/debug/DemoMod.build", "build.db"])
            self.assertFalse((mod_build / "A.swift.o").exists())
            self.assertTrue((mod_build / "output-file-map.json").exists())

    def test_git_bundle_list_present_batch_check_and_linux_archive_sha256_mtimes(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            repo = root / "repo"
            repo.mkdir()
            def git(*args):
                return subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "-C", str(repo), *args], check=True, text=True, capture_output=True)
            git("init", "-q")
            git("config", "user.email", "t@example.com")
            git("config", "user.name", "T")
            shas = []
            for i in range(4):
                (repo / f"f{i}.txt").write_text(f"{i}\n", encoding="utf-8")
                git("add", ".")
                git("commit", "-q", "-m", f"c{i}")
                shas.append(git("rev-parse", "HEAD").stdout.strip())
            missing = "0" * 40
            self.assertEqual(git_bundle_list.present(repo, [shas[0], missing, shas[2], shas[3]]), [shas[0], shas[2], shas[3]])

            # linux-archive sha256 + set_mtimes
            blob = root / "bin.dat"
            data = os.urandom(512 * 1024 + 7)
            blob.write_bytes(data)
            self.assertEqual(linux_archive.sha256(blob), hashlib.sha256(data).hexdigest())

            appdir = root / "AppDir"
            (appdir / "usr" / "bin").mkdir(parents=True)
            (appdir / "usr" / "bin" / "cmux").write_bytes(b"elf")
            linux_archive.set_mtimes(str(appdir), 1700000000)
            self.assertEqual(int((appdir / "usr" / "bin" / "cmux").stat().st_mtime), 1700000000)

    def test_linux_archive_parallel_packages_fetch_and_apt_repo(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            bins_dir = root / "bins"
            bins_dir.mkdir()
            targets_map = {}
            for target, (deb_arch, _) in linux_archive.TARGETS.items():
                entries = {}
                for bname in ("cmux-tui", "cmux-tui-hook"):
                    fname = f"{bname}-{deb_arch}"
                    body = f"{bname}:{target}".encode()
                    (bins_dir / fname).write_bytes(body)
                    entries[bname] = {
                        "url": f"https://files.cmux.com/cmux-tui/abcdef123456/{fname}",
                        "sha256": hashlib.sha256(body).hexdigest(),
                        "size": len(body),
                    }
                targets_map[target] = entries
                targets_map[target.replace("-musl", "-gnu")] = dict(entries)
            release = {
                "purpose": linux_archive.LINUX_RELEASE,
                "version": "1.2.3+20261229120000.abcdef123456",
                "sequence": "20261229120000",
                "channel": "nightly",
                "committed_at": 1700000000,
                "targets": targets_map,
            }

            # 1. checked_binaries hashes in parallel
            hash_barrier = threading.Barrier(2, timeout=5)
            orig_sha256 = linux_archive.sha256

            def _barrier_sha(path):
                hash_barrier.wait()
                return orig_sha256(path)

            with mock.patch.object(linux_archive, "sha256", side_effect=_barrier_sha):
                found = linux_archive.checked_binaries(release, "x86_64-unknown-linux-musl", str(bins_dir))
            self.assertEqual([n for n, _ in found], ["cmux-tui", "cmux-tui-hook"])

            # 2. packages builds all 4 (target x packager) concurrently
            payload_path = root / "payload.json"
            payload_path.write_text(json.dumps(release), encoding="utf-8")
            work_dir = root / "work"
            out_path = root / "out.json"
            pkg_barrier = threading.Barrier(4, timeout=5)

            def _fake_nfpm(argv, capture_output=True, text=True):
                pkg_barrier.wait()
                packager = argv[argv.index("--packager") + 1]
                target_dir = Path(argv[argv.index("--target") + 1])
                cfg = json.loads(Path(argv[argv.index("--config") + 1]).read_text(encoding="utf-8"))
                out_file = target_dir / f"cmux-{cfg['arch']}.{packager}"
                out_file.write_bytes(f"pkg:{cfg['arch']}:{packager}".encode())
                return subprocess.CompletedProcess(argv, 0, "", "")

            ns = type("Args", (), {
                "payload": str(payload_path),
                "binaries_dir": str(bins_dir),
                "nfpm": "nfpm",
                "work": str(work_dir),
                "out": str(out_path),
            })()
            with mock.patch.object(linux_archive.subprocess, "run", side_effect=_fake_nfpm):
                linux_archive.packages(ns)
            out_rel = json.loads(out_path.read_text(encoding="utf-8"))
            for target in linux_archive.TARGETS:
                for packager in linux_archive.PACKAGES:
                    self.assertIn(packager, out_rel["targets"][target])
                    self.assertEqual(
                        out_rel["targets"][target][packager],
                        out_rel["targets"][target.replace("-musl", "-gnu")][packager],
                    )

            # 3. fetch_packages downloads all 4 packages concurrently
            deb_dir = root / "debs"
            rpm_dir = root / "rpms"
            fetch_barrier = threading.Barrier(4, timeout=5)
            built_by_name = {p.name: p.read_bytes() for p in work_dir.iterdir() if p.is_file()}

            def _fake_curl(argv, check=True):
                fetch_barrier.wait()
                out_file = Path(argv[argv.index("-o") + 1])
                out_file.write_bytes(built_by_name[out_file.name])
                return subprocess.CompletedProcess(argv, 0)

            fetch_ns = type("Args", (), {
                "release": str(out_path),
                "keys": "keys.json",
                "deb_dir": str(deb_dir),
                "rpm_dir": str(rpm_dir),
            })()
            with mock.patch.object(linux_archive, "verified_release", return_value=out_rel), \
                 mock.patch.object(linux_archive.subprocess, "run", side_effect=_fake_curl):
                linux_archive.fetch_packages(fetch_ns)
            self.assertEqual(len(list(deb_dir.glob("*.deb"))), 2)
            self.assertEqual(len(list(rpm_dir.glob("*.rpm"))), 2)

            # 4. apt_repo stages .debs concurrently
            apt_out = root / "apt"
            apt_barrier = threading.Barrier(2, timeout=5)

            def _fake_dpkg(argv, capture_output=True, text=True):
                apt_barrier.wait()
                arch = "amd64" if "amd64" in argv[-1] else "arm64"
                return subprocess.CompletedProcess(argv, 0, f"Package: cmux\nArchitecture: {arch}\n", "")

            apt_ns = type("Args", (), {
                "debs": str(deb_dir),
                "channel": "nightly",
                "out": str(apt_out),
                "key_id": "KEYID",
                "valid_days": 7,
                "now": "1700000000",
            })()
            with mock.patch.object(linux_archive.subprocess, "run", side_effect=_fake_dpkg), \
                 mock.patch.object(linux_archive, "gpg_sign"):
                linux_archive.apt_repo(apt_ns)
            self.assertTrue((apt_out / "dists" / "nightly" / "Release").is_file())
            self.assertTrue((apt_out / "dists" / "nightly" / "main" / "binary-amd64" / "Packages").is_file())
            self.assertTrue((apt_out / "dists" / "nightly" / "main" / "binary-arm64" / "Packages").is_file())

    def test_swiftpm_build_metrics_parallel_setup_and_registry_extract(self):
        import test_execution_registry as ter  # noqa: PLC0415

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            repo = root / "repo"
            repo.mkdir()
            git = lambda *a: subprocess.run(
                ["git", "-c", "core.hooksPath=/dev/null", "-C", str(repo), *a],
                check=True, text=True, capture_output=True,
            )
            git("init", "-q")
            git("config", "user.name", "T")
            git("config", "user.email", "t@example.com")
            (repo / "Packages" / "A").mkdir(parents=True)
            (repo / "Packages" / "A" / "f1.swift").write_text("let a = 1\n", encoding="utf-8")
            (repo / "Packages" / "A" / "f2.swift").write_text("let b = 2\n", encoding="utf-8")
            (repo / "scripts").mkdir()
            (repo / "scripts" / "run.sh").write_text("#!/bin/sh\necho hi\n", encoding="utf-8")
            (repo / "scripts" / "run.sh").chmod(0o755)
            git("add", "-A")
            git("commit", "-q", "-m", "init")
            # Make both Swift files dirty so source_identity hashes them in parallel
            (repo / "Packages" / "A" / "f1.swift").write_text("let a = 10\n", encoding="utf-8")
            (repo / "Packages" / "A" / "f2.swift").write_text("let b = 20\n", encoding="utf-8")

            # 1. source_identity hashes dirty working files concurrently
            hash_barrier = threading.Barrier(2, timeout=5)
            orig_sha = swiftpm_build_metrics._sha256_file
            with mock.patch.object(swiftpm_build_metrics, "_sha256_file", side_effect=lambda p: (hash_barrier.wait(), orig_sha(p))[1]):
                ident = swiftpm_build_metrics.source_identity(repo)
            self.assertEqual(ident["input_count"], 3)

            # 2. run_build overlaps toolchain probes + source_identity concurrently
            setup_barrier = threading.Barrier(5, timeout=5)
            def _fake_cmd(*args):
                if args[:2] == ("git", "rev-parse"):
                    return str(repo)
                setup_barrier.wait()
                return "stub"

            out_dir = root / "out"
            old_cwd = os.getcwd()
            try:
                os.chdir(repo)
                with mock.patch.object(swiftpm_build_metrics, "command_output", side_effect=_fake_cmd), \
                     mock.patch.object(swiftpm_build_metrics, "source_identity", side_effect=lambda r: (setup_barrier.wait(), {"working_inputs_sha256": "x"})[1]):
                    rc = swiftpm_build_metrics.run_build("swift-test", out_dir, [sys.executable, "-c", "print('Build complete!')"])
            finally:
                os.chdir(old_cwd)
            self.assertEqual(rc, 0)
            self.assertTrue((out_dir / "swift-test.json").is_file())

            # 3. test_execution_registry.extract_tree_at preserves modes and rejects traversal
            ext = root / "extracted"
            ext.mkdir()
            ter.extract_tree_at(repo, "HEAD", ["Packages", "scripts"], ext)
            self.assertEqual((ext / "Packages" / "A" / "f1.swift").read_text(encoding="utf-8"), "let a = 1\n")
            self.assertTrue(os.access(ext / "scripts" / "run.sh", os.X_OK))

    def test_web_test_failure_census_and_ghostty_helper_reuse_parallel_and_redirect(self):
        import datetime as dt
        import web_test_failure_census as census_mod
        import nightly_ghostty_helper_reuse as ghostty_mod

        # 1. web_test_failure_census.fetch_bytes follows 302 redirects without forwarding Authorization.
        blob_auths: list[str | None] = []

        def blob_handler(method, path, headers, body):
            lowered = {k.lower(): v for k, v in headers.items()}
            blob_auths.append(lowered.get("authorization"))
            return 200, {}, b"PK-zip-bytes"

        blob_srv = _KeepAliveServer(blob_handler)
        self.addCleanup(blob_srv.stop)

        def api_handler(method, path, headers, body):
            if path == "/repos/o/r/actions/artifacts/1/zip":
                return 302, {"Location": f"{blob_srv.url}/signed-blob"}, b""
            return 404, {}, b""

        api_srv = _KeepAliveServer(api_handler)
        self.addCleanup(api_srv.stop)

        gh = census_mod.GitHub("o/r", "secret-tok", api=api_srv.url)
        self.assertEqual(census_mod.fetch_bytes(gh, "repos/o/r/actions/artifacts/1/zip"), b"PK-zip-bytes")
        self.assertEqual(blob_auths, [None])

        # 2. from_junit parallelizes shard artifact listing + junit downloads; from_logs parallelizes jobs + logs.
        shard_barrier = threading.Barrier(census_mod.SHARDS, timeout=5.0)
        junit_barrier = threading.Barrier(2, timeout=5.0)
        jobs_barrier = threading.Barrier(2, timeout=5.0)
        log_barrier = threading.Barrier(2, timeout=5.0)
        xml = '<testsuites><testsuite name="a.test.ts"><testcase name="t1"><failure>boom</failure></testcase></testsuite></testsuites>'

        class FakeSrc:
            def __init__(self):
                self.gh = gh

            def artifacts(self, name, since):
                if name.endswith("attempt1"):
                    shard_barrier.wait()
                    if name.startswith("web-test-junit-shard1-") or name.startswith("web-test-junit-shard2-"):
                        return [{"id": 10 if "shard1" in name else 20, "expired": False,
                                 "created_at": "2026-12-20T00:00:00Z",
                                 "workflow_run": {"id": 100, "head_sha": "a" * 40, "head_branch": "main"}}]
                return []

            def junit(self, artifact):
                junit_barrier.wait()
                return xml

            def runs(self, since, max_runs, branch=None):
                if branch == "main":
                    return [
                        {"id": 201, "head_sha": "a" * 40, "head_branch": "main"},
                        {"id": 202, "head_sha": "b" * 40, "head_branch": "main"},
                    ]
                return []

            def jobs(self, run):
                jobs_barrier.wait()
                return [{"id": run["id"] * 10, "name": "web / Web tests (1/4)", "conclusion": "failure",
                         "run_attempt": 1, "started_at": "2026-12-20T00:00:00Z", "html_url": "https://ex"}]

            def log(self, job_id):
                log_barrier.wait()
                return "2026-12-20T00:00:00Z (fail) suite > case [1ms]\n"

        since = dt.datetime(2026, 12, 1, tzinfo=dt.timezone.utc)
        failures, count = census_mod.from_junit(FakeSrc(), since, None, None)
        self.assertEqual(count, 2)
        self.assertEqual(len(failures), 2)
        log_failures, cov, jobs_map = census_mod.from_logs(FakeSrc(), since, 10, 0, None, None)
        self.assertEqual(cov["runs_inspected"], 2)
        self.assertEqual(len(jobs_map), 2)
        self.assertIsInstance(log_failures, list)

        # 3. nightly_ghostty_helper_reuse overlaps input_key + candidates and run + jobs page 1.
        find_barrier = threading.Barrier(2, timeout=5.0)
        load_barrier = threading.Barrier(2, timeout=5.0)
        with mock.patch.object(ghostty_mod, "input_key", side_effect=lambda *a: (find_barrier.wait(), "k1")[1]), \
                mock.patch.object(ghostty_mod, "candidates", side_effect=lambda *a: (find_barrier.wait(), [])[1]):
            key, art, sha = ghostty_mod.find("o/r", "a" * 40, "tok", lambda _: True)
        self.assertEqual((key, art, sha), ("k1", None, ""))

        def fake_api_json(path, token):
            load_barrier.wait()
            if "/jobs?" in path:
                return {"total_count": 1, "jobs": [{"id": 1, "name": "j"}]}
            return {"path": ghostty_mod.TRUSTED_WORKFLOW_PATH, "event": "push", "head_branch": "main",
                    "repository": {"full_name": "o/r"}, "head_repository": {"full_name": "o/r"}}

        with mock.patch.object(ghostty_mod.download, "api_json", side_effect=fake_api_json):
            got_jobs = ghostty_mod._load_trusted_run_jobs("o/r", 500, "tok")
        self.assertEqual(got_jobs, [{"id": 1, "name": "j"}])

    def test_feed_watch_and_ios_internal_notes_parallel_and_redirect(self) -> None:
        import datetime as dt
        import http.server
        import subprocess
        import threading

        feed_mod = _load_file("nightly_next_feed_watch_w140", CI / "nightly_next_feed_watch.py")
        notes_mod = _load_file("ios_internal_notes_w140", CI / "ios_internal_notes.py")

        # 1. fetch_feed() follows 302 redirects through the pooled ConnectionPool.
        xml_body = b"<rss><channel><item><pubDate>Tue, 29 Dec 2026 12:00:00 +0000</pubDate></item></channel></rss>"

        class RedirectHandler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, fmt, *args):
                return

            def do_GET(self):
                if self.path == "/feed.xml":
                    self.send_response(302)
                    self.send_header("Location", "/target.xml")
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return
                self.send_response(200)
                self.send_header("Content-Length", str(len(xml_body)))
                self.end_headers()
                self.wfile.write(xml_body)

        srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), RedirectHandler)
        t = threading.Thread(target=srv.serve_forever, daemon=True, kwargs={"poll_interval": 0.01})
        t.start()
        try:
            got_xml = feed_mod.fetch_feed(f"http://127.0.0.1:{srv.server_port}/feed.xml")
            self.assertIn("29 Dec 2026", got_xml)
        finally:
            srv.shutdown()
            srv.server_close()

        # 2. starvation_dispatch parallelizes active_workflows and workflow_runs parallelizes pages 2..N.
        wf_barrier = threading.Barrier(2, timeout=5.0)
        page_barrier = threading.Barrier(2, timeout=5.0)

        class FakeFeedGh(feed_mod.GitHub):
            def __init__(self):
                super().__init__("o/r", "tok", dry_run=True)
                self.dispatched = []

            def ref_sha(self, branch):
                return "b" * 40

            def call(self, method, path, body=None):
                import urllib.parse
                pg = urllib.parse.parse_qs(urllib.parse.urlsplit(path).query).get("page", [""])[0]
                if pg == "1":
                    return {"total_count": 250, "workflow_runs": [{"id": i, "status": "completed"} for i in range(100)]}
                page_barrier.wait()
                if pg == "2":
                    return {"total_count": 250, "workflow_runs": [{"id": 100 + i, "status": "completed"} for i in range(100)]}
                return {"total_count": 250, "workflow_runs": [{"id": 200 + i, "status": "completed"} for i in range(50)]}

            def dispatch(self, workflow, ref, inputs=None):
                self.dispatched.append((workflow, ref, inputs))

        gh_pages = FakeFeedGh()
        all_runs = gh_pages.workflow_runs("nightly.yml", "main")
        self.assertEqual(len(all_runs), 250)

        class ParallelStarveGh:
            def __init__(self):
                self.dispatched = []

            def ref_sha(self, branch):
                return "b" * 40

            def workflow_runs(self, workflow, branch):
                wf_barrier.wait()
                return []

            def dispatch(self, workflow, ref, inputs=None):
                self.dispatched.append((workflow, ref, inputs))

        now = dt.datetime(2026, 12, 29, 12, 0, tzinfo=dt.timezone.utc)
        sgh = ParallelStarveGh()
        res = feed_mod.starvation_dispatch(
            sgh, now, feed=now - dt.timedelta(minutes=30), published_sha="a" * 40,
            branch="feat-cmux-next", workflow="nightly-next-tick.yml", ref="main",
            active_workflows=[("wf1.yml", "main"), ("wf2.yml", "main")],
        )
        self.assertIn("dispatched", res)
        self.assertEqual(len(sgh.dispatched), 1)

        # 3. ios_internal_notes parallelizes builder_runs(), _batched(), and preserves 502 split fallback.
        builder_barrier = threading.Barrier(len(notes_mod.BUILD_WORKFLOWS), timeout=5.0)
        batch_barrier = threading.Barrier(2, timeout=5.0)

        def fake_gh(args, stdin=None):
            builder_barrier.wait()
            wf = args[0]
            if "ios-internal-nightly.yml" in wf:
                return {"workflow_runs": [{"id": 1, "display_title": "build " + "a" * 40, "conclusion": "success", "created_at": "2026-12-29T01:00:00Z"}]}
            return {"workflow_runs": [{"id": 2, "head_sha": "b" * 40, "conclusion": "success", "created_at": "2026-12-28T01:00:00Z"}]}

        with mock.patch.object(notes_mod, "_gh", side_effect=fake_gh):
            bruns = notes_mod.builder_runs()
        self.assertEqual([r["id"] for r in bruns], [1, 2])

        def fake_read(batch):
            if len(batch) == 2:
                batch_barrier.wait()
                if 2 in batch:
                    raise subprocess.CalledProcessError(1, "gh")
            if batch == [2]:
                raise subprocess.CalledProcessError(1, "gh")
            return {x: x * 10 for x in batch}

        got_batched = notes_mod._batched([1, 2, 3, 4], 2, fake_read)
        self.assertEqual(got_batched, {1: 10, 2: None, 3: 30, 4: 40})

    def test_mac_cloud_pairs_parallel_feeds_resolves_and_cells(self) -> None:
        import io
        import types

        if "git_batch" not in sys.modules:
            sys.modules["git_batch"] = types.ModuleType("git_batch")
        pairs = _load_file("mac_cloud_pairs_w142", CI / "mac_cloud_pairs.py")

        # 1. shipped_window fetches nightly + stable feeds concurrently and preserves order.
        feed_barrier = threading.Barrier(2, timeout=5.0)
        sha1, sha2, sha_head = "1" * 40, "2" * 40, "a" * 40

        def fake_shipped_builds(feed: str, _notes):
            feed_barrier.wait()
            if feed == "https://nightly":
                return [(101, sha1)]
            return [(100, sha2)]

        with mock.patch.object(pairs.skew, "shipped_builds", side_effect=fake_shipped_builds):
            sides, unread = pairs.shipped_window("https://nightly", "https://stable", "https://notes")
        self.assertEqual(unread, [])
        self.assertEqual([s.commit for s in sides], [sha1, sha2])

        # 2. main() overlaps startup, resolves shipped binaries in parallel, and runs cells concurrently.
        startup_barrier = threading.Barrier(2, timeout=5.0)
        resolve_barrier = threading.Barrier(2, timeout=5.0)
        cell_barrier = threading.Barrier(3, timeout=5.0)

        with tempfile.TemporaryDirectory() as td:
            work = Path(td)
            fake_bin = work / "acpmux"
            fake_bin.write_bytes(b"#!/bin/sh\n")
            fake_bin.chmod(0o755)
            out_file = work / "verdict.txt"
            json_file = work / "receipt.json"

            def fake_window(_nf, _sf, _sn):
                startup_barrier.wait()
                return [pairs.Side(f"nightly {sha1[:11]}", sha1), pairs.Side(f"stable {sha2[:11]}", sha2)], []

            def fake_channel(_url, _work):
                startup_barrier.wait()
                return pairs.Side("channel " + "3" * 11, "3" * 40, binary=str(fake_bin))

            def fake_resolve(side, name, _work, url=None, sha256=None):
                if side.binary or side.problem:
                    return side
                if side.commit in (sha1, sha2):
                    resolve_barrier.wait()
                side.binary = str(fake_bin)
                return side

            def fake_run_cell(cell, _work, index):
                cell_barrier.wait()
                cell.ok = True
                cell.link_ms = 10 + index
                cell.remote_build = f"b{index}"
                return cell

            with mock.patch.object(pairs, "shipped_window", side_effect=fake_window), \
                    mock.patch.object(pairs, "channel_side", side_effect=fake_channel), \
                    mock.patch.object(pairs, "resolve", side_effect=fake_resolve), \
                    mock.patch.object(pairs, "run_cell", side_effect=fake_run_cell), \
                    mock.patch("sys.stdout", io.StringIO()):
                rc = pairs.main([
                    "--head", sha_head, "--work", str(work / "run"),
                    "--head-server", str(fake_bin), "--head-client", str(fake_bin),
                    "--out", str(out_file), "--json", str(json_file),
                ])
            self.assertEqual(rc, 0)
            receipt = json.loads(json_file.read_text(encoding="utf-8"))
            self.assertEqual(receipt["rc"], 0)
            self.assertEqual([c["direction"] for c in receipt["cells"]], ["forward", "forward", "reverse"])
            self.assertEqual([c["remote_build"] for c in receipt["cells"]], ["b0", "b1", "b2"])

    def test_pr_media_privacy_and_workflow_start_lint_parallel(self) -> None:
        privacy = _load_file("pr_media_privacy_w144", CI / "pr_media_privacy.py")
        lint = _load_file("workflow_start_lint_w144", CI / "workflow_start_lint.py")

        # 1. pr_media_privacy.check_files scans multiple media files concurrently and preserves order.
        check_barrier = threading.Barrier(2, timeout=5.0)
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            img1 = root / "a.png"
            img2 = root / "b.png"
            bin1 = root / "c.bin"
            img1.write_bytes(b"png")
            img2.write_bytes(b"png")
            bin1.write_bytes(b"bin")

            def parallel_ocr(local: Path) -> list[str]:
                check_barrier.wait()
                return ["cmux@cmux67-Mac-mini ~ %"] if local.name == "b.png" else ["clean"]

            rep = privacy.check_files(
                [("10/a.png", img1), ("10/c.bin", bin1), ("10/b.png", img2)],
                list(privacy.GENERIC_PATTERNS),
                parallel_ocr,
            )
            self.assertTrue(rep["refused"])
            self.assertEqual([f["path"] for f in rep["files"]], ["10/b.png"])
            self.assertEqual(rep["skipped"], ["10/c.bin"])

        # 2. pr_media_privacy.scan runs ocr_lines concurrently across changed files.
        scan_barrier = threading.Barrier(2, timeout=5.0)

        def fake_ocr_lines(_ocr, _repo, _commit, path: str) -> list[str]:
            scan_barrier.wait()
            return ["• /Users/cmux"] if path.endswith("bad.png") else ["ok"]

        with mock.patch.object(privacy, "changed_files", return_value=["10/ok.png", "10/bad.png"]), \
                mock.patch.object(privacy, "ocr_lines", side_effect=fake_ocr_lines), \
                mock.patch.object(privacy, "git", return_value="100644 blob " + "a" * 40 + "\t10/bad.png\0"):
            srep = privacy.scan(
                Path("."), "1" * 40, "2" * 40, "/fake/ocr", list(privacy.GENERIC_PATTERNS),
                False, frozenset({"bot"}), lambda _nums: {10: "bot"},
            )
        self.assertEqual([f["path"] for f in srep["files"]], ["10/bad.png"])

        # 3. workflow_start_lint streams git archive | tar -x cleanly and overlaps head_scope_complete.
        with tempfile.TemporaryDirectory() as td:
            repo = Path(td) / "repo"
            out_dir = Path(td) / "base"
            repo.mkdir()
            env = {
                **os.environ,
                "GIT_CONFIG_GLOBAL": os.devnull,
                "GIT_CONFIG_NOSYSTEM": "1",
                "GIT_AUTHOR_NAME": "t",
                "GIT_AUTHOR_EMAIL": "t@t",
                "GIT_COMMITTER_NAME": "t",
                "GIT_COMMITTER_EMAIL": "t@t",
            }
            subprocess.run(["git", "init", "-q"], cwd=repo, env=env, check=True)
            wf_path = repo / lint.WORKFLOWS / "sample.yml"
            wf_path.parent.mkdir(parents=True, exist_ok=True)
            wf_path.write_text("name: s\non: push\njobs: {}\n", encoding="utf-8")
            subprocess.run(["git", "add", "."], cwd=repo, env=env, check=True)
            subprocess.run(["git", "commit", "-qm", "init"], cwd=repo, env=env, check=True)
            with mock.patch.object(lint, "ROOT", repo):
                self.assertTrue(lint.head_scope_complete())
                self.assertTrue(lint.base_tree("HEAD", out_dir, [f"{lint.WORKFLOWS}sample.yml"]))
            self.assertEqual((out_dir / lint.WORKFLOWS / "sample.yml").read_text(encoding="utf-8"),
                             "name: s\non: push\njobs: {}\n")


class AccessLevelsWave146Tests(unittest.TestCase):
    """Wave 146: access_levels.py base-skip/narrowing, GitTree cleanup, reuse indexes, parallel referencers."""

    @staticmethod
    def _load():
        import importlib.machinery  # noqa: PLC0415
        import importlib.util  # noqa: PLC0415
        import types  # noqa: PLC0415

        fake_rv = types.ModuleType("reexport_visibility")
        fake_rv.WORLD = ("world",)
        fake_rv.module_of = lambda rel, src: ("crate",) if rel.name == "lib.rs" else ("crate", rel.stem)
        fake_rv.expand = lambda s: []
        fake_rv.resolve = lambda segs, here: here
        fake_rv.scope = lambda vis, mod: fake_rv.WORLD if (vis or "").startswith("pub") else mod
        fake_rv.within = lambda a, b: b == fake_rv.WORLD or a == b
        fake_rv.describe = lambda sc: "public" if sc == fake_rv.WORLD else "private"

        real_spec_from_file = importlib.util.spec_from_file_location

        def fake_spec(name, location, *a, **kw):
            if name == "reexport_visibility":
                class _Loader:
                    def create_module(self, spec):
                        return fake_rv

                    def exec_module(self, mod):
                        return None
                return importlib.machinery.ModuleSpec(name, _Loader())
            return real_spec_from_file(name, location, *a, **kw)

        with mock.patch.object(importlib.util, "spec_from_file_location", side_effect=fake_spec):
            spec = real_spec_from_file("access_levels_w146", CI / "access_levels.py")
            assert spec is not None and spec.loader is not None
            mod = importlib.util.module_from_spec(spec)
            sys.modules["access_levels_w146"] = mod
            spec.loader.exec_module(mod)
            return mod

    def _init_repo(self, tmp: str) -> tuple[Path, dict[str, str]]:
        repo = Path(tmp)
        env = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
        subprocess.run(["git", "-C", tmp, "init", "-q"], env=env, check=True)
        return repo, env

    def _commit(self, tmp: str, env: dict[str, str], msg: str) -> str:
        subprocess.run(["git", "-C", tmp, "add", "."], env=env, check=True)
        subprocess.run(
            ["git", "-C", tmp, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", msg],
            env=env, check=True,
        )
        return subprocess.run(
            ["git", "-C", tmp, "rev-parse", "HEAD"], capture_output=True, text=True, env=env, check=True
        ).stdout.strip()

    def test_clean_head_skips_base_analyze_and_reuses_indexes(self) -> None:
        al = self._load()
        with tempfile.TemporaryDirectory() as tmp:
            repo, env = self._init_repo(tmp)
            pkg = repo / "Packages/Demo"
            (pkg / "Sources/ModA").mkdir(parents=True)
            (pkg / "Package.swift").write_text("// swift-tools-version: 6.0\n", encoding="utf-8")
            (pkg / "Sources/ModA/Foo.swift").write_text("public struct Foo { public static let x = 1 }\n", encoding="utf-8")
            base = self._commit(tmp, env, "base")
            (pkg / "Sources/ModA/Foo.swift").write_text("public struct Foo { public static let x = 2 }\n", encoding="utf-8")
            head = self._commit(tmp, env, "head")

            analyze_calls: list[list[str]] = []
            real_analyze = al.analyze

            def spy_analyze(tree, files, swift_only=None, **kw):
                analyze_calls.append(list(files))
                return real_analyze(tree, files, swift_only, **kw)

            args = argparse.Namespace(base=base, head=head, repo=tmp, from_git=True)
            with mock.patch.object(al, "analyze", new=spy_analyze):
                rc = al.check(args)
            self.assertEqual(rc, 0)
            # Clean head: base_tree is never analyzed at all (1 analyze call instead of 2).
            self.assertEqual(len(analyze_calls), 1)

    def test_dirty_head_analyzes_only_finding_files_on_base_and_closes_git_tree(self) -> None:
        al = self._load()
        with tempfile.TemporaryDirectory() as tmp:
            repo, env = self._init_repo(tmp)
            pkg = repo / "Packages/Demo"
            (pkg / "Sources/ModA").mkdir(parents=True)
            (pkg / "Package.swift").write_text("// swift-tools-version: 6.0\n", encoding="utf-8")
            bad = "public struct Outer {\n    @Observable private class Inner {}\n}\n"
            (pkg / "Sources/ModA/Bad.swift").write_text(bad, encoding="utf-8")
            (pkg / "Sources/ModA/Clean.swift").write_text("public struct Clean {}\n", encoding="utf-8")
            base = self._commit(tmp, env, "base")
            (pkg / "Sources/ModA/Bad.swift").write_text(bad + "// comment\n", encoding="utf-8")
            (pkg / "Sources/ModA/Clean.swift").write_text("public struct Clean { public let v = 1 }\n", encoding="utf-8")
            head = self._commit(tmp, env, "head")

            analyze_calls: list[list[str]] = []
            created_batches: list = []
            real_analyze = al.analyze
            real_popen = al.subprocess.Popen

            def spy_analyze(tree, files, swift_only=None, **kw):
                analyze_calls.append(list(files))
                return real_analyze(tree, files, swift_only, **kw)

            def spy_popen(cmd, *a, **kw):
                proc = real_popen(cmd, *a, **kw)
                if "cat-file" in cmd and kw.get("start_new_session"):
                    created_batches.append(proc)
                return proc

            args = argparse.Namespace(base=base, head=head, repo=tmp, from_git=True)
            with mock.patch.object(al, "analyze", new=spy_analyze), \
                 mock.patch.object(al.subprocess, "Popen", new=spy_popen):
                rc = al.check(args)
            self.assertEqual(rc, 0)  # pre-existing on base -> filtered out
            self.assertEqual(len(analyze_calls), 2)
            # Base analyze only checks the file with a head finding, skipping Clean.swift.
            self.assertEqual(analyze_calls[1], ["Packages/Demo/Sources/ModA/Bad.swift"])
            # Lazy GitTree._batch: only head_tree needed cat-file --batch (base_tree read Bad.swift from overlay),
            # and it exited cleanly with rc=0.
            self.assertEqual(len(created_batches), 1)
            self.assertEqual(created_batches[0].poll(), 0)

    def test_referencers_overlap_rust_and_swift_and_declaring_files_chunks_parallel(self) -> None:
        al = self._load()
        with tempfile.TemporaryDirectory() as tmp:
            repo, env = self._init_repo(tmp)
            (repo / "cmux-tui/src").mkdir(parents=True)
            (repo / "cmux-tui/Cargo.toml").write_text('[package]\nname = "demo"\n', encoding="utf-8")
            (repo / "cmux-tui/src/lib.rs").write_text("pub fn foo() {}\n", encoding="utf-8")
            pkg = repo / "Packages/Demo"
            (pkg / "Sources/ModA").mkdir(parents=True)
            (pkg / "Package.swift").write_text("// swift-tools-version: 6.0\n", encoding="utf-8")
            (pkg / "Sources/ModA/Bar.swift").write_text("public struct Bar { public static let v = 1 }\n", encoding="utf-8")
            base = self._commit(tmp, env, "base")
            (repo / "cmux-tui/src/lib.rs").write_text("fn foo() {}\n", encoding="utf-8")
            (pkg / "Sources/ModA/Bar.swift").write_text("internal struct Bar { private static let v = 1 }\n", encoding="utf-8")
            head = self._commit(tmp, env, "head")

            barrier = threading.Barrier(2, timeout=5)

            def fake_refs(r, names, suffix, dirs, revs):
                barrier.wait()
                return []

            args = argparse.Namespace(base=base, head=head, repo=tmp, from_git=False)
            with mock.patch.object(al, "referencers", new=fake_refs):
                rc = al.check(args)
            self.assertEqual(rc, 0)

            # Multi-chunk declaring_files (> 400 names) runs git grep chunks concurrently.
            chunk_barrier = threading.Barrier(2, timeout=5)

            def fake_subproc_run(cmd, **kw):
                chunk_barrier.wait()
                return subprocess.CompletedProcess(cmd, 0, "", "")

            names = {f"Type{i:04d}" for i in range(450)}
            with mock.patch.object(al.subprocess, "run", new=fake_subproc_run):
                al._DECLARING.clear()
                self.assertEqual(al.declaring_files(al.Tree(repo), names), set())

    def test_rust_narrowed_reuses_path_targets_across_files(self) -> None:
        al = self._load()
        with tempfile.TemporaryDirectory() as tmp:
            repo, env = self._init_repo(tmp)
            (repo / "cmux-tui/src").mkdir(parents=True)
            (repo / "cmux-tui/Cargo.toml").write_text('[package]\nname = "demo"\n', encoding="utf-8")
            (repo / "cmux-tui/src/a.rs").write_text("fn a() {}\n", encoding="utf-8")
            (repo / "cmux-tui/src/b.rs").write_text("fn b() {}\n", encoding="utf-8")
            self._commit(tmp, env, "init")

            grep_calls = 0
            real_run = al.subprocess.run

            def spy_run(cmd, **kw):
                nonlocal grep_calls
                if "grep" in cmd:
                    grep_calls += 1
                return real_run(cmd, **kw)

            idx = al.RustIndex(al.Tree(repo))
            with mock.patch.object(al.subprocess, "run", new=spy_run):
                self.assertEqual(idx.narrowed("cmux-tui/src/a.rs", "pub fn a() {}\n"), {"a"})
                self.assertEqual(idx.narrowed("cmux-tui/src/b.rs", "pub fn b() {}\n"), {"b"})
            self.assertEqual(grep_calls, 1)


class TestTouchesDiffAndCompilePreflightWave148Tests(unittest.TestCase):
    """Wave 148: test_touches_diff.py piped archive/scandir/batched diff & compile_preflight.py batch grep/hash."""

    def test_touches_diff_piped_extract_parallel_unsafe_and_batched_diff(self) -> None:
        ttd = _load_file("test_touches_diff_w148", CI / "test_touches_diff.py")
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp) / "repo"
            repo.mkdir()
            env = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
            subprocess.run(["git", "-C", str(repo), "init", "-q", "-b", "main"], env=env, check=True)
            (repo / "web/src").mkdir(parents=True)
            for i in range(20):
                (repo / f"web/src/m{i:02d}.ts").write_text(f"export const v{i} = {i};\n", encoding="utf-8")
            (repo / "web/src/gone.ts").write_text("export const gone = 1;\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(repo), "add", "-A"], env=env, check=True)
            subprocess.run(
                ["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "base"],
                env=env, check=True,
            )
            base = subprocess.run(
                ["git", "-C", str(repo), "rev-parse", "HEAD"], capture_output=True, text=True, env=env, check=True
            ).stdout.strip()
            (repo / "web/src/m00.ts").write_text("export const v0 = 0;\nexport const extra = 1;\n", encoding="utf-8")
            (repo / "web/src/m01.ts").write_text("export const v1 = 99;\n", encoding="utf-8")
            (repo / "web/src/gone.ts").unlink()
            subprocess.run(["git", "-C", str(repo), "add", "-A"], env=env, check=True)
            subprocess.run(
                ["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "head"],
                env=env, check=True,
            )
            head = subprocess.run(
                ["git", "-C", str(repo), "rev-parse", "HEAD"], capture_output=True, text=True, env=env, check=True
            ).stdout.strip()

            out_dir = Path(tmp) / "extract"
            out_dir.mkdir()
            web_root = ttd.extract_web(repo, head, out_dir)
            self.assertFalse((out_dir / "web.tar").exists())
            self.assertTrue((web_root / "src/m00.ts").is_file())
            self.assertEqual(ttd.unsafe_reasons(web_root), [])

            # Inject a macro attribute in one file and verify scandir + parallel scan reports it sorted.
            (web_root / "src/bad.ts").write_text('import x from "./m00" with { type: "macro" };\n', encoding="utf-8")
            self.assertEqual(ttd.unsafe_reasons(web_root), ["src/bad.ts has an import attribute clause"])

            changed, deleted = ttd.changed_and_deleted(repo, base, head)
            self.assertEqual(sorted(changed), ["web/src/m00.ts", "web/src/m01.ts"])
            self.assertEqual(deleted, ["web/src/gone.ts"])

            batched = ttd.changed_lines_many(repo, base, head, ["web/src/m00.ts", "web/src/m01.ts"])
            self.assertEqual(batched["web/src/m00.ts"], {2})
            self.assertEqual(batched["web/src/m01.ts"], {1})

    def test_compile_preflight_batched_unshipped_and_parallel_artifact_manifest(self) -> None:
        import re  # noqa: PLC0415
        import types  # noqa: PLC0415

        cp = _load_file("compile_preflight_w148", CI / "compile_preflight.py")
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp) / "repo"
            repo.mkdir()
            env = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
            subprocess.run(["git", "-C", str(repo), "init", "-q", "-b", "main"], env=env, check=True)
            (repo / "webviews/src").mkdir(parents=True)
            (repo / "webviews/test").mkdir(parents=True)
            (repo / "webviews/src/app.ts").write_text('import "../test/shared";\n', encoding="utf-8")
            (repo / "webviews/test/shared.ts").write_text("export const x = 1;\n", encoding="utf-8")
            (repo / "webviews/test/only1.ts").write_text("export const y = 2;\n", encoding="utf-8")
            (repo / "webviews/test/only2.ts").write_text("export const z = 3;\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(repo), "add", "-A"], env=env, check=True)
            subprocess.run(
                ["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "init"],
                env=env, check=True,
            )

            fake_mod = types.SimpleNamespace(
                SCANNED_SUFFIXES=(".ts", ".tsx"),
                FILE_SUFFIXES=(".ts", ".tsx"),
                INDEX_FILES=("/index.ts",),
                VITE_QUERY=re.compile(r"\?.*$"),
                specifiers=lambda txt: re.findall(r'import\s+["\']([^"\']+)["\']', txt),
                expand_braces=lambda g: [g],
                _glob_regex=lambda g: re.compile("^" + re.escape(g) + "$"),
            )
            grep_calls = 0
            real_git = cp._git

            def spy_git(r, *a):
                nonlocal grep_calls
                if a and a[0] == "grep":
                    grep_calls += 1
                return real_git(r, *a)

            with mock.patch.object(cp, "_git", new=spy_git):
                got = cp.unshipped(repo, fake_mod, [
                    "webviews/test/shared.ts", "webviews/test/only1.ts", "webviews/test/only2.ts",
                ])
            self.assertEqual(got, {"webviews/test/only1.ts", "webviews/test/only2.ts"})
            self.assertEqual(grep_calls, 1)

            # Parallel artifact_manifest hashes multiple files concurrently via Barrier(3).
            art_dir = Path(tmp) / "art"
            art_dir.mkdir()
            for i in range(3):
                (art_dir / f"b{i}.js").write_bytes(f"bundle-{i}".encode("utf-8"))
            barrier = threading.Barrier(3, timeout=5)
            real_hash = cp._sha256_streaming

            def fake_hash(path: str) -> str:
                barrier.wait()
                return real_hash(path)

            with mock.patch.object(cp, "_sha256_streaming", new=fake_hash):
                manifest = cp.artifact_manifest(art_dir, "key-1")
            self.assertEqual(manifest["source_key"], "key-1")
            self.assertEqual(list(manifest["files"].keys()), ["b0.js", "b1.js", "b2.js"])
            self.assertEqual(manifest["files"]["b0.js"], hashlib.sha256(b"bundle-0").hexdigest())


class OwnedBuildStateWave150Tests(unittest.TestCase):
    """Wave 150: owned_build_state.py parallel tree_bytes/sweep, single-pass job log, and prefer() short-circuit."""

    def test_parallel_tree_bytes_limit_sweep_single_job_log_and_prefer_skips_locate(self) -> None:
        obs = _load_file("owned_build_state_w150", CI / "owned_build_state.py")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            # Multi-subdir tree_bytes exact vs limit
            dd = root / "dd"
            for i in range(4):
                d = dd / f"sub{i}"
                d.mkdir(parents=True)
                (d / "a.o").write_bytes(b"x" * 100)
                (d / "b.o").write_bytes(b"y" * 50)
            (dd / "link").symlink_to(dd / "sub0" / "a.o")
            self.assertEqual(obs.tree_bytes(dd), 600)
            self.assertGreater(obs.tree_bytes(dd, limit=200), 200)

            # sweep_discarded removes multiple discards in parallel via Barrier(2)
            store = root / "store"
            store.mkdir()
            (store / ".derived-data.discard-1").mkdir()
            (store / ".derived-data.discard-2").mkdir()
            barrier = threading.Barrier(2, timeout=5)
            real_remove = obs.remove

            def spy_remove(p: Path) -> None:
                barrier.wait()
                real_remove(p)

            with mock.patch.object(obs, "remove", new=spy_remove):
                obs.sweep_discarded(store)
            self.assertEqual(list(store.glob(".derived-data.discard-*")), [])

            # parked_stamps reads job log once for multiple parked slots
            pr_dir = store / obs.PR_BUILDS
            for pr_num in (11, 12):
                s = pr_dir / f"pr-{pr_num}"
                (s / obs.DERIVED).mkdir(parents=True)
                (s / obs.STAMP).write_text(
                    json.dumps({"fingerprint": obs.stamped("fp"), "pr": pr_num}), encoding="utf-8"
                )
            log_file = root / "jobs.jsonl"
            log_file.write_text(json.dumps({"event": "started", "at": 1}) + "\n", encoding="utf-8")
            with mock.patch.dict(os.environ, {"CMUX_JOB_LOG": str(log_file)}):
                stamps = obs.parked_stamps(store)
            self.assertEqual({s["pr"] for s in stamps}, {11, 12})

            # prefer() short-circuits BEFORE seed.locate() when kept_changed <= DOWNLOAD_INPUTS and no app rebuild
            (store / obs.DERIVED).mkdir()
            rec = {"Sources/A.swift": ["h1", 1], "Sources/B.swift": ["h2", 1]}
            cur = {"Sources/A.swift": ["h1_new", 2], "Sources/B.swift": ["h2", 1]}
            (store / obs.DERIVED / obs.RECORD).write_text(json.dumps(rec), encoding="utf-8")
            locate_called = False

            def boom_locate(*_a, **_kw):
                nonlocal locate_called
                locate_called = True
                return ("p-base", 0)

            with mock.patch.object(obs.seed.warm, "record", new=lambda _ws: cur), \
                 mock.patch.object(obs, "kept_seeds", new=lambda _p, _r: []), \
                 mock.patch.object(obs.seed, "locate", new=boom_locate):
                res = obs.prefer(store, root, "p-", "HEAD", max_distance=10)
            self.assertEqual(res["prefer"], "false")
            self.assertIn("too few to pay for a download", res["reason"])
            self.assertFalse(locate_called)


class NodeProductCacheWave152Tests(unittest.TestCase):
    """Wave 152: node_product_cache.py single-pass publish hashing, native pigz/gzip receipt scan, scandir bases."""

    def test_seed_hashes_archive_once_and_reads_receipts_via_native_stream(self) -> None:
        import io  # noqa: PLC0415
        import tarfile  # noqa: PLC0415

        npc = _load_file("node_product_cache_w152", CI / "node_product_cache.py")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            archive = root / "app-host-products.tar.gz"
            contract = {"xcode": "27.2", "sdk": "27B52"}
            rev = "a" * 40
            reuse_doc = json.dumps({"contract": contract, "revision": rev}).encode("utf-8")
            prod_doc = json.dumps({"revision": rev}).encode("utf-8")
            with tarfile.open(archive, "w:gz") as tar:
                for name, payload in ((npc.REUSE_RECEIPT, reuse_doc), (npc.PRODUCT_RECEIPT, prod_doc)):
                    ti = tarfile.TarInfo(name=name)
                    ti.size = len(payload)
                    tar.addfile(ti, io.BytesIO(payload))
            digest = hashlib.sha256(archive.read_bytes()).hexdigest()
            ident = npc.Identity(
                repository="manaflow-ai/cmux",
                producer_run_id=100,
                producer_run_attempt=1,
                artifact_id=200,
                source_revision=rev,
                product_contract=npc._canonical_contract_key(contract),
                provider_digest=digest,
                archive_digest=digest,
            )
            store = npc.Store(root / "store")
            sha_calls = 0
            real_sha = npc._sha256

            def spy_sha(p: Path) -> str:
                nonlocal sha_calls
                sha_calls += 1
                return real_sha(p)

            provider_meta = lambda _id: {
                "id": 200, "expired": False, "digest": f"sha256:{digest}",
                "workflow_run": {"id": 100}, "created_at": "2026-12-30T00:00:00Z",
            }
            with mock.patch.object(npc, "_sha256", new=spy_sha), \
                 mock.patch.object(npc, "_clonefile", return_value=False):
                res = npc.seed(store, ident, archive, provider_metadata=provider_meta)
            self.assertEqual(res["status"], "seeded")
            # Streaming copy hashed while writing -> 0 redundant _sha256(archive) calls!
            self.assertEqual(sha_calls, 0)

            # Corrupt gzip archive fails closed (never publishes).
            bad = root / "bad.tar.gz"
            bad.write_bytes(b"not a gzip stream at all")
            bad_digest = hashlib.sha256(bad.read_bytes()).hexdigest()
            bad_ident = npc.Identity(
                repository="manaflow-ai/cmux", producer_run_id=101, producer_run_attempt=1,
                artifact_id=201, source_revision=rev,
                product_contract=npc._canonical_contract_key(contract),
                provider_digest=bad_digest, archive_digest=bad_digest,
            )
            bad_meta = lambda _id: {
                "id": 201, "expired": False, "digest": f"sha256:{bad_digest}",
                "workflow_run": {"id": 101}, "created_at": "2026-12-30T00:00:00Z",
            }
            res_bad = npc.seed(store, bad_ident, bad, provider_metadata=bad_meta)
            self.assertEqual(res_bad["status"], "cache-error")






class SeedDerivedDataAndResidentHelpersWave154Tests(unittest.TestCase):
    """Wave 154: seed_derived_data.py parallel tree_bytes/prune/adopt & resident_release_helpers.py parallel _hash_tree/preflight/sync."""

    @staticmethod
    def _load(mod_name: str, filename: str):
        spec = importlib.util.spec_from_file_location(mod_name, CI / filename)
        assert spec is not None and spec.loader is not None
        mod = importlib.util.module_from_spec(spec)
        sys.modules[mod_name] = mod
        spec.loader.exec_module(mod)
        return mod

    def test_seed_derived_data_bounded_tree_bytes_parallel_prune_and_overlapped_adopt(self) -> None:
        sdd = self._load("seed_derived_data_w154", "seed_derived_data.py")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            dd = root / "DerivedData"
            for sub in ("Build/Products/Debug", "Build/Intermediates.noindex/A", "Build/Intermediates.noindex/B", "SourcePackages/checkouts"):
                d = dd / sub
                d.mkdir(parents=True)
                for idx in range(4):
                    (d / f"f{idx}.bin").write_bytes(b"x" * 1024)
            (dd / "Logs").mkdir()
            (dd / "Logs/build.log").write_bytes(b"L" * 8192)
            (dd / "Index.noindex").mkdir()
            (dd / "Index.noindex/idx.db").write_bytes(b"I" * 8192)
            (dd / sdd.MANIFEST).write_text("{}", encoding="utf-8")

            # Parallel tree_bytes matches exact sum and honors limit short-circuit.
            expected_kept = 4 * 4 * 1024 + len("{}")
            self.assertEqual(sdd.tree_bytes(dd, skip_top=frozenset(sdd.UNREAD)), expected_kept)
            self.assertGreater(sdd.tree_bytes(dd, limit=2048), 2048)

            # prune() removes Logs & Index.noindex concurrently with tree_bytes() and reports exact kept bytes.
            pruned = sdd.prune(dd)
            self.assertEqual(pruned["save"], "true")
            self.assertEqual(int(pruned["bytes"]), expected_kept)
            self.assertFalse((dd / "Logs").exists())
            self.assertFalse((dd / "Index.noindex").exists())

            # adopt() atomically moves old derived aside and overlaps discard rmtree, stash(), and warm.replay().
            source = root / "src"
            source.mkdir()
            target_dd = root / "active-dd"
            target_dd.mkdir()
            (target_dd / "stale.txt").write_text("old", encoding="utf-8")
            staging = sdd.beside(target_dd, ".seed")
            staging.mkdir()
            (staging / sdd.MANIFEST).write_text("{}", encoding="utf-8")
            (staging / "fresh.txt").write_text("new", encoding="utf-8")
            local_store = root / "seeds"
            local_store.mkdir()

            barrier = threading.Barrier(3, timeout=5.0)
            real_rmtree = sdd.shutil.rmtree

            def spy_rmtree(path, ignore_errors=False):
                if ".discard-" in str(path):
                    barrier.wait()
                return real_rmtree(path, ignore_errors=ignore_errors)

            def spy_stash(derived_path, key):
                self.assertTrue((derived_path / "fresh.txt").is_file())
                barrier.wait()

            def spy_replay(src_path, recorded):
                barrier.wait()
                return (42, 3)

            with mock.patch.dict(os.environ, {"CMUX_SEED_LOCAL_CACHE": str(local_store)}, clear=False), \
                    mock.patch.object(sdd, "cached", return_value=None), \
                    mock.patch.object(sdd, "await_download", return_value="seed-k1"), \
                    mock.patch.object(sdd, "stash", new=spy_stash), \
                    mock.patch.object(sdd.warm, "replay", new=spy_replay), \
                    mock.patch.object(sdd.shutil, "rmtree", new=spy_rmtree), \
                    mock.patch.object(sdd.subprocess, "run", return_value=subprocess.CompletedProcess([], 0)):
                res = sdd.adopt(source, target_dd, "seed-k1", "prefix-")
            self.assertEqual(res["hit"], "true")
            self.assertEqual(res["local"], "true")
            self.assertEqual((res["unchanged_inputs"], res["changed_inputs"]), ("42", "3"))
            self.assertTrue((target_dd / "fresh.txt").is_file())
            self.assertFalse((target_dd / "stale.txt").exists())
            self.assertFalse(any(".discard-" in p.name for p in root.iterdir()))

    def test_resident_release_helpers_parallel_hash_tree_preflight_and_sync(self) -> None:
        import struct

        res_mod = self._load("resident_release_helpers_w154", "resident_release_helpers.py")

        def fat_bin(payload: bytes) -> bytes:
            hdr = b"\xca\xfe\xba\xbe" + struct.pack(">I", 2)
            entries = struct.pack(">IIIII", 0x0100000C, 0, 0, 0, 0) + struct.pack(">IIIII", 0x01000007, 0, 0, 0, 0)
            return hdr + entries + payload

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            # 1. Single-pass parallel _hash_tree hashes cli.js exactly once and matches reference digest.
            lib_dir = root / "create-dmg-lib"
            (lib_dir / "node_modules/create-dmg/sub").mkdir(parents=True)
            cli = lib_dir / "node_modules/create-dmg/cli.js"
            cli.write_text("console.log('cli');\n", encoding="utf-8")
            for idx in range(16):
                (lib_dir / "node_modules/create-dmg/sub" / f"m{idx:02d}.js").write_text(f"export const v={idx};\n", encoding="utf-8")

            hashed_paths: list[str] = []
            hashed_lock = threading.Lock()
            real_hash_file = res_mod._sha256_regular_file

            def spy_hash(path, max_bytes, buf=None):
                with hashed_lock:
                    hashed_paths.append(os.fspath(path))
                return real_hash_file(path, max_bytes, buf)

            with mock.patch.object(res_mod, "_sha256_regular_file", new=spy_hash):
                cli_sha, tree_sha = res_mod._hash_tree(lib_dir)
            self.assertEqual(cli_sha, hashlib.sha256(cli.read_bytes()).hexdigest())
            self.assertEqual(len(hashed_paths), 17)  # 16 modules + cli.js hashed ONCE, not twice
            self.assertEqual(sum(1 for p in hashed_paths if p.endswith("cli.js")), 1)

            store = root / "store"
            res_mod.stage_create_dmg(store, "8.0.0", "127", lib_dir)
            dest_lib = root / "installed/lib"
            resolved = res_mod.resolve_create_dmg("8.0.0", "127", dest_lib, roots=[store])
            self.assertTrue(resolved.hit)
            self.assertEqual(res_mod._hash_tree(dest_lib), (cli_sha, tree_sha))

            # 2. preflight_release_tools overlaps all 6 CLI probes + ghostty_helper verification.
            d_good = hashlib.sha256(b"slot-good").hexdigest()
            g_bin = root / "ghostty.universal"
            g_bin.write_bytes(fat_bin(b"payload-good"))
            res_mod.stage_ghostty_helper(store, d_good, g_bin)

            preflight_barrier = threading.Barrier(7, timeout=5.0)
            real_verify = res_mod._verify_ghostty_slot

            def barrier_probe(cmd, _env):
                preflight_barrier.wait()
                if cmd == ["xcrun", "--find", "notarytool"]:
                    return True, "/usr/bin/notarytool"
                if cmd == ["xcrun", "--find", "stapler"]:
                    return True, "/usr/bin/stapler"
                if cmd[:4] == ["rustup", "target", "list", "--installed"]:
                    return True, "aarch64-apple-darwin\nx86_64-apple-darwin"
                if cmd == ["go", "version"]:
                    return True, "go version go1.26.2 darwin/arm64"
                if cmd[:2] == ["node", "-p"]:
                    return True, "v22.23.4|127"
                if cmd[1:] == ["version"]:
                    return True, "0.16.0"
                return False, "unexpected"

            def barrier_verify(slot_dir, input_digest, want_archs, req_fmt):
                preflight_barrier.wait()
                return real_verify(slot_dir, input_digest, want_archs, req_fmt)

            with mock.patch.object(res_mod, "_verify_ghostty_slot", new=barrier_verify):
                report = res_mod.preflight_release_tools(
                    rust_toolchain="1.95.0",
                    go_version="go1.26.2",
                    node_version="22.23.4",
                    zig_version="0.16.0",
                    create_dmg_version="8.0.0",
                    ghostty_input_digest=d_good,
                    roots=[store],
                    probe=barrier_probe,
                )
            self.assertTrue(report["ready"], report)
            self.assertEqual(
                list(report["checks"].keys()),
                ["notarytool", "stapler", "rust", "go", "node", "zig", "create_dmg", "ghostty_helper"],
            )

            # 3. sync_ghostty_helpers verifies & stages multiple slots concurrently without double-reading source binary.
            d2 = hashlib.sha256(b"slot-two").hexdigest()
            g_bin2 = root / "ghostty2.universal"
            g_bin2.write_bytes(fat_bin(b"payload-two"))
            res_mod.stage_ghostty_helper(store, d2, g_bin2)
            dest_store = root / "dest-store"

            sync_barrier = threading.Barrier(2, timeout=5.0)
            src_reads: list[str] = []
            read_lock = threading.Lock()
            real_read = res_mod.read_regular_file

            def spy_read(path: Path, max_bytes: int) -> bytes:
                if str(path).startswith(str(store)) and path.name == "ghostty":
                    with read_lock:
                        src_reads.append(str(path))
                    sync_barrier.wait()
                return real_read(path, max_bytes)

            with mock.patch.object(res_mod, "read_regular_file", new=spy_read):
                sync_report = res_mod.sync_ghostty_helpers(store, dest_store)
            self.assertEqual(sync_report["synced"], sorted([d_good, d2]))
            self.assertEqual(sync_report["rejected"], {})
            # Each source ghostty binary is read ONCE (not twice via stage_ghostty_helper).
            self.assertEqual(len(src_reads), 2)


class WebSubareasReceiptAndFleetIosWave156Tests(unittest.TestCase):
    """Wave 156: web_subareas.py shared parallel green_keys, react_shard_receipt.py parallel input_tree+handoff, fleet_ios_build.py streaming extract."""

    @staticmethod
    def _load(mod_name: str, filename: str):
        spec = importlib.util.spec_from_file_location(mod_name, CI / filename)
        assert spec is not None and spec.loader is not None
        mod = importlib.util.module_from_spec(spec)
        sys.modules[mod_name] = mod
        spec.loader.exec_module(mod)
        return mod

    def test_web_subareas_green_keys_shares_single_two_way_ls_tree_pass(self) -> None:
        ws = self._load("web_subareas_w156", "web_subareas.py")
        oid_h = b"1" * 40
        oid_p = b"2" * 40
        raw_head = b"100644 blob " + oid_h + b"\twebviews/src/app.tsx\x00100644 blob " + oid_h + b"\tREADME.md\x00"
        raw_parent = b"100644 blob " + oid_p + b"\twebviews/src/app.tsx\x00100644 blob " + oid_p + b"\tREADME.md\x00"
        barrier = threading.Barrier(2, timeout=5.0)
        calls: list[str] = []
        calls_lock = threading.Lock()

        def fake_run(cmd, **kw):
            rev = cmd[-1]
            with calls_lock:
                calls.append(rev)
            barrier.wait()
            return subprocess.CompletedProcess(cmd, 0, stdout=raw_head if rev == "HEAD" else raw_parent, stderr=b"")

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            with mock.patch.object(ws, "web_bundle_input_matcher", return_value=lambda p: p.startswith("webviews/")), \
                    mock.patch.object(ws, "acpmux_build_input", return_value=False), \
                    mock.patch.object(ws.subprocess, "run", new=fake_run):
                both = ws.green_keys(("react", "agent"), root)
            self.assertEqual(sorted(calls), ["HEAD", "HEAD^1"])  # 2 ls-tree calls total for BOTH keys (not 4)
            self.assertEqual(len(both["react"]), 40)
            self.assertEqual(len(both["agent"]), 40)
            self.assertNotEqual(both["react"], both["agent"])

    def test_react_shard_receipt_overlaps_trees_and_handoff_and_caches_matcher(self) -> None:
        rsr = self._load("react_shard_receipt_w156", "react_shard_receipt.py")
        ws = self._load("web_subareas_for_rsr_w156", "web_subareas.py")
        with tempfile.TemporaryDirectory() as tmp:
            handoff = Path(tmp) / "handoff"
            (handoff / "sub").mkdir(parents=True)
            for idx in range(8):
                (handoff / "sub" / f"f{idx}.json").write_text(f'{{"i": {idx}}}\n', encoding="utf-8")

            ls_barrier = threading.Barrier(2, timeout=5.0)
            outer_barrier = threading.Barrier(2, timeout=5.0)
            matcher_calls = 0

            def spy_matcher(_root_str):
                nonlocal matcher_calls
                matcher_calls += 1
                return lambda p: p.startswith("webviews/")

            def fake_run(cmd, **kw):
                if "rev-parse" in cmd:
                    return subprocess.CompletedProcess(cmd, 0, stdout=("a" * 40) + "\n", stderr="")
                if "ls-tree" in cmd:
                    ls_barrier.wait()
                    rev = cmd[-1]
                    oid = "1" * 40 if rev == "HEAD" else "2" * 40
                    out = f"100644 blob {oid}\twebviews/src/a.tsx\x00100644 blob {oid}\tdocs/b.md\x00"
                    return subprocess.CompletedProcess(cmd, 0, stdout=out, stderr="")
                raise AssertionError(cmd)

            real_trees = rsr.trees
            real_hash_handoff = rsr._hash_handoff_files

            def barrier_trees(rev, scoped):
                outer_barrier.wait()
                return real_trees(rev, scoped)

            def barrier_handoff(hdir):
                outer_barrier.wait()
                return real_hash_handoff(hdir)

            with mock.patch.object(rsr, "_load_web_subareas", return_value=ws), \
                    mock.patch.object(ws, "web_bundle_input_matcher", new=spy_matcher), \
                    mock.patch.object(rsr.subprocess, "run", new=fake_run), \
                    mock.patch.object(rsr, "trees", new=barrier_trees), \
                    mock.patch.object(rsr, "_hash_handoff_files", new=barrier_handoff):
                got = rsr.key("1", handoff, "cfg", "HEAD", scoped=True)
            self.assertTrue(got.startswith(f"{rsr.PREFIX}-shard1-"))
            self.assertEqual(matcher_calls, 2)  # once per input_tree(rev), never per entry

    def test_fleet_ios_build_streaming_extract_valid_and_rejects_traversal_atomically(self) -> None:
        import io
        import tarfile

        fib = self._load("fleet_ios_build_w156", "fleet_ios_build.py")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            good_tgz = root / "good.tgz"
            src = root / "src"
            (src / "CmuxMobileLinkFFI.xcframework").mkdir(parents=True)
            (src / "CmuxMobileLinkFFI.xcframework/Info.plist").write_text("<plist/>", encoding="utf-8")
            (src / "CmuxMobileLinkFFI.swift").write_text("public func f() {}\n", encoding="utf-8")
            with tarfile.open(good_tgz, "w:gz") as tar:
                tar.add(src / "CmuxMobileLinkFFI.xcframework", arcname="CmuxMobileLinkFFI.xcframework")
                tar.add(src / "CmuxMobileLinkFFI.swift", arcname="CmuxMobileLinkFFI.swift")

            for disable_pigz in ("0", "1"):
                out_dir = root / f"out-{disable_pigz}"
                with mock.patch.dict(os.environ, {"CMUX_DISABLE_PIGZ": disable_pigz}, clear=False):
                    self.assertTrue(fib.extract(good_tgz, out_dir, "ffi"))
                self.assertEqual((out_dir / "CmuxMobileLinkFFI.swift").read_text(encoding="utf-8"), "public func f() {}\n")
                self.assertFalse(any(p.name.startswith(".fleet-ios-stage-") for p in out_dir.iterdir()))

            # Traversal archive must fail and leave out_dir completely untouched (no partial good file moved).
            bad_tgz = root / "bad.tgz"
            with tarfile.open(bad_tgz, "w:gz") as tar:
                tar.add(src / "CmuxMobileLinkFFI.swift", arcname="CmuxMobileLinkFFI.swift")
                info = tarfile.TarInfo(name="../escape.txt")
                payload = b"nope"
                info.size = len(payload)
                tar.addfile(info, io.BytesIO(payload))
            bad_out = root / "bad-out"
            with mock.patch.dict(os.environ, {"CMUX_DISABLE_PIGZ": "0"}, clear=False):
                with self.assertRaises(ValueError):
                    fib.extract(bad_tgz, bad_out, "ffi")
            self.assertEqual(list(bad_out.iterdir()), [])

            # Subclassed BytesIO overriding read() must still trigger retry on ConnectionResetError.
            good_bytes = good_tgz.read_bytes()
            attempts = [0]

            class _Interrupted(io.BytesIO):
                def read(self, size=-1):
                    raise ConnectionResetError("reset")

            def fake_opener(req, timeout=None):
                if req.full_url == fib.ROUTE:
                    body = json.loads(req.data.decode("utf-8"))
                    op = body["op"]
                    if op == "queue":
                        return io.BytesIO(json.dumps({"queued": 0, "oldest_queued_s": 0}).encode())
                    if op == "submit":
                        return io.BytesIO(json.dumps({"job": "j1", "state": "running"}).encode())
                    return io.BytesIO(json.dumps({"job": "j1", "state": "done", "verdict": "pass", "get_url": "https://example.invalid/out.tgz"}).encode())
                attempts[0] += 1
                if attempts[0] == 1:
                    return _Interrupted(b"")
                return io.BytesIO(good_bytes)

            class _Resp(io.BytesIO):
                status = 200

            def fake_opener_wrap(req, timeout=None):
                raw = fake_opener(req, timeout=timeout)
                if isinstance(raw, _Interrupted):
                    return raw
                r = _Resp(raw.getvalue())
                return r

            retry_out = root / "retry-out"
            rc = fib.run("ffi", retry_out, 60, 60, "tok", opener=fake_opener_wrap, clock=lambda: 0.0, sleep=lambda _: None)
            self.assertEqual(rc, 0)
            self.assertEqual(attempts[0], 2)


class RegistryRecoveryAndTracedInputsWave158Tests(unittest.TestCase):
    """Wave 158: test_execution_registry.py single ls-tree + parallel reads, resolve-notarization-recovery.py streaming pigz + overlap, traced_inputs.py parallel shadow."""

    @staticmethod
    def _load(mod_name: str, filename: str):
        spec = importlib.util.spec_from_file_location(mod_name, CI / filename)
        assert spec is not None and spec.loader is not None
        mod = importlib.util.module_from_spec(spec)
        sys.modules[mod_name] = mod
        spec.loader.exec_module(mod)
        return mod

    def test_test_execution_registry_single_ls_tree_and_parallel_fragment_reads(self) -> None:
        reg = self._load("test_execution_registry_w158", "test_execution_registry.py")
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp) / "repo"
            frag_dir = repo / "tests" / "test-execution.d"
            frag_dir.mkdir(parents=True)
            for idx in range(20):
                (frag_dir / f"test_case_{idx:02d}.toml").write_text(
                    f'[[test]]\npath = "tests/test_case_{idx:02d}.py"\nlane = "direct"\n',
                    encoding="utf-8",
                )
            subprocess.run(["git", "-C", str(repo), "init", "-q"], check=True)
            subprocess.run(["git", "-C", str(repo), "add", "-A"], check=True)
            subprocess.run(
                ["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "init"],
                check=True,
            )

            # Working-tree parallel read preserves exact sorted order.
            sources = reg.registry_sources(repo)
            self.assertEqual([p for p, _ in sources], [f"tests/test-execution.d/test_case_{i:02d}.toml" for i in range(20)])

            # registry_sources_at and extract_tree_at each run `git ls-tree` ONCE (not twice via prefetch_at).
            ls_calls: list[list[str]] = []
            real_run = reg.subprocess.run

            def spy_run(cmd, *a, **kw):
                if "ls-tree" in cmd:
                    ls_calls.append(list(cmd))
                return real_run(cmd, *a, **kw)

            with mock.patch.object(reg.subprocess, "run", new=spy_run):
                at_sources = reg.registry_sources_at(repo, "HEAD")
                self.assertEqual(len(ls_calls), 1)
                self.assertEqual(at_sources, sources)
                ls_calls.clear()
                dest = Path(tmp) / "extracted"
                dest.mkdir()
                reg.extract_tree_at(repo, "HEAD", ["tests/test-execution.d"], dest)
                self.assertEqual(len(ls_calls), 1)
            self.assertTrue((dest / "tests/test-execution.d/test_case_19.toml").is_file())

    def test_resolve_notarization_recovery_streaming_extract_overlap_and_atomic_rejection(self) -> None:
        import shutil
        import tarfile

        rec = self._load("resolve_notarization_recovery_w158", "resolve-notarization-recovery.py")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            app_src = root / "src" / "cmux NIGHTLY.app"
            (app_src / "Contents/MacOS").mkdir(parents=True)
            (app_src / "Contents/MacOS/cmux").write_bytes(b"signed-bin")
            (app_src / "Contents/Current").symlink_to("MacOS/cmux")
            archive = root / "cmux-nightly-notarization-recovery-app.tar.gz"
            with tarfile.open(archive, "w:gz") as tar:
                tar.add(app_src, arcname="cmux NIGHTLY.app")

            for disable_pigz in ("0", "1"):
                out_root = root / f"out-{disable_pigz}"
                out_root.mkdir()
                with mock.patch.dict(os.environ, {"CMUX_DISABLE_PIGZ": disable_pigz}, clear=False):
                    rec.extract_app_archive(out_root, archive, "cmux-nightly-notarization-recovery-app/cmux NIGHTLY.app")
                extracted = out_root / "cmux-nightly-notarization-recovery-app/cmux NIGHTLY.app"
                self.assertEqual((extracted / "Contents/MacOS/cmux").read_bytes(), b"signed-bin")
                self.assertTrue((extracted / "Contents/Current").is_symlink())
                self.assertFalse(any(p.name.startswith(".recovery-app-stage-") for p in extracted.parent.iterdir()))

            # Traversal link must fail and leave destination empty.
            bad_archive = root / "bad.tar.gz"
            with tarfile.open(bad_archive, "w:gz") as tar:
                tar.add(app_src / "Contents/MacOS/cmux", arcname="cmux NIGHTLY.app/Contents/MacOS/cmux")
                bad_link = tarfile.TarInfo(name="cmux NIGHTLY.app/Contents/Escape")
                bad_link.type = tarfile.SYMTYPE
                bad_link.linkname = "../../../../etc/passwd"
                tar.addfile(bad_link)
            bad_out = root / "bad-out"
            bad_out.mkdir()
            with mock.patch.dict(os.environ, {"CMUX_DISABLE_PIGZ": "0"}, clear=False):
                with self.assertRaises(ValueError):
                    rec.extract_app_archive(bad_out, bad_archive, "cmux-nightly-notarization-recovery-app/cmux NIGHTLY.app")
            self.assertFalse((bad_out / "cmux-nightly-notarization-recovery-app/cmux NIGHTLY.app").exists())

            # resolve_files(..., extract_app=True) overlaps extract_app_archive, _sha256_file, and resolve_state.
            bundle_dir = root / "bundle"
            bundle_dir.mkdir()
            dmg = bundle_dir / "cmux-nightly-macos-arm64.dmg"
            dmg.write_bytes(b"dmg-bytes")
            dmg_sha = hashlib.sha256(b"dmg-bytes").hexdigest()
            (bundle_dir / "cmux-nightly-macos-arm64.dmg.notarization.log").write_text("ok\n", encoding="utf-8")
            (bundle_dir / "cmux-nightly-macos-arm64.dmg.notarization.state").write_text(
                f"submission_id=sub-1\ndmg_sha256={dmg_sha}\nsubmit_exit=0\n", encoding="utf-8"
            )
            shutil.copyfile(archive, bundle_dir / "cmux-nightly-notarization-recovery-app.tar.gz")
            manifest = {
                "recovery_kind": "dmg",
                "source_run_id": "123",
                "head_sha": "a" * 40,
                "channel": "nightly",
                "variant": "arm64",
                "release_tag": "nightly",
                "dmg_prefix": "cmux-nightly-macos",
                "build": "42",
                "dmg_path": "cmux-nightly-macos-arm64.dmg",
                "immutable_path": "cmux-nightly-macos-arm64-42.dmg",
                "app_path": "cmux-nightly-notarization-recovery-app/cmux NIGHTLY.app",
                "app_archive_path": "cmux-nightly-notarization-recovery-app.tar.gz",
                "state_path": "cmux-nightly-macos-arm64.dmg.notarization.state",
                "log_path": "cmux-nightly-macos-arm64.dmg.notarization.log",
                "dmg_sha256": dmg_sha,
                "submission_id": "sub-1",
            }
            manifest_path = bundle_dir / "manifest.json"
            manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
            barrier = threading.Barrier(3, timeout=5.0)
            real_extract = rec.extract_app_archive
            real_sha = rec._sha256_file
            real_state = rec.resolve_state

            def spy_extract(*a, **kw):
                barrier.wait()
                return real_extract(*a, **kw)

            def spy_sha(p):
                barrier.wait()
                return real_sha(p)

            def spy_state(*a, **kw):
                barrier.wait()
                return real_state(*a, **kw)

            with mock.patch.object(rec, "extract_app_archive", new=spy_extract), \
                    mock.patch.object(rec, "_sha256_file", new=spy_sha), \
                    mock.patch.object(rec, "resolve_state", new=spy_state):
                vals = rec.resolve_files(manifest, manifest_path, extract_app=True)
            self.assertEqual(vals["BUILD"], "42")

    def test_traced_inputs_shadow_overlaps_tree_index_and_compact_states_parity(self) -> None:
        import io

        ti = self._load("traced_inputs_w158", "traced_inputs.py")
        idx = {
            "": ("040000", "tree", "0" * 40),
            "pkg": ("040000", "tree", "1" * 40),
            "pkg/a.py": ("100644", "blob", "2" * 40),
            "pkg/b.py": ("100644", "blob", "3" * 40),
            "other": ("040000", "tree", "4" * 40),
            "other/z.py": ("100644", "blob", "5" * 40),
        }
        man = {
            "command": ["python3", "check.py"],
            "entries": {"pkg": "N", "pkg/a.py": "F", "pkg/b.py": "F"},
            "risks": {"network": [], "untracked_reads": []},
        }
        self.assertEqual(ti.compact(man["entries"], idx), {"pkg": "T"})
        st = ti.states(man, Path("/tmp"), "HEAD", idx=idx)
        self.assertEqual(len(st), 3)

        with tempfile.TemporaryDirectory() as tmp:
            m1 = Path(tmp) / "m1.json"
            m2 = Path(tmp) / "m2.json"
            m1.write_text(json.dumps(man), encoding="utf-8")
            m2.write_text(json.dumps(man), encoding="utf-8")
            barrier = threading.Barrier(2, timeout=5.0)

            def fake_tree_index(_root, _rev):
                barrier.wait()
                return idx

            args = argparse.Namespace(
                root=tmp, manifest_old=str(m1), manifest_new=str(m2),
                rev="HEAD", prior_rev="HEAD~1", salt="",
            )
            buf = io.StringIO()
            with mock.patch.object(ti, "tree_index", new=fake_tree_index), \
                    mock.patch("sys.stdout", buf):
                rc = ti.cmd_shadow(args)
            self.assertEqual(rc, 0)
            self.assertIn('"would_reuse":true', buf.getvalue())


class SwiftSuitesAndCoverageWave160Tests(unittest.TestCase):
    """Wave 160: swift_dependent_suites.py parallel scandir+parse & swift_test_coverage.py single discover + overlapped diff."""

    @staticmethod
    def _load(mod_name: str, filename: str):
        spec = importlib.util.spec_from_file_location(mod_name, CI / filename)
        assert spec is not None and spec.loader is not None
        mod = importlib.util.module_from_spec(spec)
        sys.modules[mod_name] = mod
        spec.loader.exec_module(mod)
        return mod

    def test_swift_dependent_suites_parallel_parse_and_overlapped_package_declares(self) -> None:
        sds = self._load("swift_dependent_suites_w160", "swift_dependent_suites.py")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            pkg = root / "Packages/macOS/CmuxNext"
            (pkg / "Sources/Core").mkdir(parents=True)
            (pkg / "Tests/CoreTests").mkdir(parents=True)
            (pkg / "Sources/Core/Updater.swift").write_text(
                "extension UpdaterService {\n    func installClicked() {}\n}\n",
                encoding="utf-8",
            )
            (pkg / "Tests/CoreTests/SharedHarness.swift").write_text(
                "struct SharedUpdaterHarness {\n    let s: UpdaterService\n}\n",
                encoding="utf-8",
            )
            (pkg / "Tests/CoreTests/DirectTests.swift").write_text(
                "struct DirectClickTests {\n    func f() { u.installClicked() }\n}\n",
                encoding="utf-8",
            )
            (pkg / "Tests/CoreTests/SecondHopTests.swift").write_text(
                "struct SecondHopTests {\n    let h: SharedUpdaterHarness\n}\n",
                encoding="utf-8",
            )
            for idx in range(5):
                (pkg / "Tests/CoreTests" / f"Noise{idx}Tests.swift").write_text(
                    f"struct Noise{idx}Tests {{}}\n", encoding="utf-8"
                )
            graph = {"targets": {"CoreTests": {"kind": "test", "path": "Packages/macOS/CmuxNext/Tests/CoreTests"}}}
            barrier = threading.Barrier(2, timeout=5.0)
            real_scan = sds._scan_swift_files

            def spy_declares(_r, names):
                barrier.wait()
                return names & {"UpdaterService"}

            def spy_scan(d):
                barrier.wait()
                return real_scan(d)

            with mock.patch.object(sds, "package_declares", new=spy_declares), \
                    mock.patch.object(sds, "_scan_swift_files", new=spy_scan):
                got = sds.dependent_suites(
                    root, graph, ["Packages/macOS/CmuxNext/Sources/Core/Updater.swift"], {"CoreTests"}
                )
            self.assertEqual(got, ["DirectClickTests", "SecondHopTests"])

    def test_swift_test_coverage_single_discover_and_overlapped_check_diff(self) -> None:
        stc = self._load("swift_test_coverage_w160", "swift_test_coverage.py")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            pkg = root / "Packages/macOS/CmuxNext"
            (pkg / "Tests/NewAddedTests").mkdir(parents=True)
            (pkg / "Package.swift").write_text(
                '.testTarget(name: "ExistingTests")\n.testTarget(name: "NewAddedTests")\n',
                encoding="utf-8",
            )
            (pkg / "Tests/NewAddedTests/SampleTests.swift").write_text(
                "struct SampleTests {\n    @Test func one() {}\n    func testTwo() {}\n}\n",
                encoding="utf-8",
            )
            (pkg / "ci-target-graph.json").write_text(
                json.dumps({"targets": {
                    "ExistingTests": {"kind": "test", "path": "Tests/ExistingTests"},
                    "NewAddedTests": {"kind": "test", "path": "Tests/NewAddedTests"},
                }}),
                encoding="utf-8",
            )
            (root / "scripts/ci").mkdir(parents=True)
            (root / "scripts/cmux-next").mkdir(parents=True)
            wf_dir = root / (".git" + "hub/workflows")
            wf_dir.mkdir(parents=True)
            (root / "scripts/ci/swift-linux-packages.txt").write_text("", encoding="utf-8")
            (wf_dir / "swift-linux-packages.yml").write_text("jobs: {}\n", encoding="utf-8")
            (root / "scripts/ci/package-test-lane.sh").write_text("select_packages() {\n  PACKAGES=(\n    DemoPkg\n  )\n}\n", encoding="utf-8")
            (root / "scripts/ci/swift-test-targets.json").write_text(json.dumps({"targets": []}), encoding="utf-8")
            (root / "scripts/cmux-next/fast-tier.json").write_text(json.dumps({"entries": []}), encoding="utf-8")

            # 1. main() calls discover() ONCE (not 3 times).
            discover_calls = 0
            real_discover = stc.discover

            def spy_discover(r):
                nonlocal discover_calls
                discover_calls += 1
                return real_discover(r)

            with mock.patch.object(stc, "discover", new=spy_discover):
                rc = stc.main(["--root", str(root)])
            self.assertEqual(rc, 0)
            self.assertEqual(discover_calls, 1)

            # 2. check_diff() overlaps git show and git diff and counts tests in single pass.
            barrier = threading.Barrier(2, timeout=5.0)

            def fake_git(_r, *args):
                barrier.wait()
                if args[0] == "show":
                    return '.testTarget(name: "ExistingTests")\n'
                if args[0] == "diff":
                    return ""
                raise AssertionError(args)

            with mock.patch.object(stc, "git", new=fake_git):
                errs, warns = stc.check_diff(root, "HEAD~1", False)
            self.assertEqual(errs, [])
            self.assertEqual(len(warns), 1)
            self.assertIn("NewAddedTests (2 tests)", warns[0])


class NextRouteAndJobFingerprintWave162Tests(unittest.TestCase):
    """Wave 162: cmux_next_route.py precompiled globs/lazy registry/target index & job_input_fingerprint.py batched rev-parse."""

    def test_cmux_next_route_lazy_linux_registry_indexed_owner_and_parallel_repin(self) -> None:
        nr = _load_file("cmux_next_route_w162", CI / "cmux_next_route.py")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            pkg = root / "Packages/macOS/CmuxNext"
            (pkg / "Sources/ModA").mkdir(parents=True)
            (pkg / "Sources/ModA/Foo.swift").write_text("struct Foo {}\n", encoding="utf-8")
            (pkg / "Tests/ModATests").mkdir(parents=True)
            (pkg / "Tests/ModATests/FooTests.swift").write_text("struct FooTests {}\n", encoding="utf-8")
            (root / "scripts/cmux-next").mkdir(parents=True)
            (root / "scripts/cmux-next/cmux-tui-tree-inputs.txt").write_text("tree cmux-tui\n", encoding="utf-8")
            (root / "scripts/cmux-next/fast-tier.json").write_text(json.dumps({"entries": []}), encoding="utf-8")
            (root / "scripts/cmux-next/generated_outputs.py").write_text(
                "OUTPUTS = []\ndef output_of(p):\n    return None\n", encoding="utf-8"
            )
            graph = {
                "packages": {},
                "targets": {
                    "ModA": {"kind": "regular", "path": "Packages/macOS/CmuxNext/Sources/ModA", "targets": [], "packages": []},
                    "ModATests": {"kind": "test", "path": "Packages/macOS/CmuxNext/Tests/ModATests", "targets": ["ModA"], "packages": []},
                    "CmuxNextDaemon": {"kind": "regular", "path": "Packages/macOS/CmuxNext/Sources/CmuxNextDaemon", "targets": [], "packages": []},
                    "CmuxNextMobile": {"kind": "regular", "path": "Packages/macOS/CmuxNext/Sources/CmuxNextMobile", "targets": [], "packages": []},
                },
            }
            (pkg / "ci-target-graph.json").write_text(json.dumps(graph), encoding="utf-8")

            # 1. Precompiled glob helpers match exact expected patterns & _owning_target_index matches owning_target.
            self.assertTrue(nr.web_fast("webviews/src/App.tsx"))
            self.assertFalse(nr.web_fast("Packages/macOS/CmuxNext/Sources/ModA/Foo.swift"))
            self.assertTrue(nr.ci_only("scripts/ci/foo.py"))
            self.assertTrue(nr.matches("Packages/macOS/CmuxNext/Sources/A.swift", "Packages/macOS/CmuxNext/Sources/**/*.swift"))
            idx = nr._owning_target_index(graph)
            sample = "Packages/macOS/CmuxNext/Sources/ModA/Foo.swift"
            self.assertEqual(nr._owning_target_from_index(idx, sample), nr.owning_target(graph, sample))

            # 2. path_route skips linux_guard_tests() when no changed file is under tests/test_*.py or registry.
            linux_calls = 0

            def spy_linux(_r):
                nonlocal linux_calls
                linux_calls += 1
                return frozenset()

            with mock.patch.object(nr, "linux_guard_tests", new=spy_linux), \
                    mock.patch.object(nr, "daemon_graph", return_value=None):
                res = nr.path_route(root, "pull_request", [sample], set())
            self.assertEqual(linux_calls, 0)
            self.assertTrue(res.native)
            self.assertIn("ModATests", res.tests)

            # Touching a tests/test_*.py file DOES consult linux_guard_tests().
            with mock.patch.object(nr, "linux_guard_tests", new=spy_linux), \
                    mock.patch.object(nr, "daemon_graph", return_value=None):
                nr.path_route(root, "pull_request", ["tests/test_sample.py"], set())
            self.assertEqual(linux_calls, 1)

            # 3. pure_ffi_repin overlaps its two `git show` subprocesses via Barrier(2).
            show_barrier = threading.Barrier(2, timeout=5.0)

            def fake_subproc_run(cmd, **kw):
                if "show" in cmd:
                    show_barrier.wait()
                    return subprocess.CompletedProcess(cmd, 1, "", "missing")
                return subprocess.CompletedProcess(cmd, 1, "", "")

            with mock.patch.object(nr.subprocess, "run", new=fake_subproc_run):
                self.assertIsNone(nr.pure_ffi_repin(root, list(nr.REPIN_PATHS), "a" * 40))

    def test_job_input_fingerprint_batched_rev_parse_parallel_base_and_o1_keep_ancestors(self) -> None:
        jif = _load_file("job_input_fingerprint_w162", CI / "job_input_fingerprint.py")
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp) / "repo"
            repo.mkdir()
            env = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
            subprocess.run(["git", "-C", str(repo), "init", "-q", "-b", "main"], env=env, check=True)
            wf_dir = repo / (".git" + "hub/workflows")
            wf_dir.mkdir(parents=True)
            (wf_dir / "cmux-next.yml").write_text("name: next\n", encoding="utf-8")
            (wf_dir / "nightly-pr-build.yml").write_text("name: nightly-pr\n", encoding="utf-8")
            (repo / "scripts/ci").mkdir(parents=True)
            (repo / "scripts/ci/nightly_pr_build.py").write_text("pass\n", encoding="utf-8")
            (repo / "docs/mdm").mkdir(parents=True)
            (repo / "docs/mdm/keep.json").write_text("{}\n", encoding="utf-8")
            (repo / "docs/drop.md").write_text("drop\n", encoding="utf-8")
            (repo / "src").mkdir()
            (repo / "src/app.swift").write_text("let a = 1\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(repo), "add", "-A"], env=env, check=True)
            subprocess.run(
                ["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "base"],
                env=env, check=True,
            )
            base = subprocess.run(
                ["git", "-C", str(repo), "rev-parse", "HEAD"], capture_output=True, text=True, env=env, check=True
            ).stdout.strip()
            (repo / "src/app.swift").write_text("let a = 2\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(repo), "add", "-A"], env=env, check=True)
            subprocess.run(
                ["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "head"],
                env=env, check=True,
            )

            # 1. fingerprint() resolves commit, recipe, workflow, tree, base in ONE git rev-parse subprocess.
            cmds: list[list[str]] = []
            real_run = jif.run_bounded

            def spy_run(cmd, *a, **kw):
                cmds.append(list(cmd))
                return real_run(cmd, *a, **kw)

            extras = [
                "xcode=27.2", "macos=15.5", "macos_build=24F74", "arch=arm64",
                "pool=owned", "web_bundles=wb1", "mini=1", "xcode_app=Xcode",
            ]
            with mock.patch.object(jif, "run_bounded", new=spy_run):
                digest, val = jif.fingerprint(str(repo), "HEAD", "generated-files", extras, base_rev=base)
            self.assertEqual(len(digest), 64)
            self.assertIn("tree", val)
            self.assertIn("base_inputs", val)
            rev_parse_cmds = [c for c in cmds if "rev-parse" in c]
            self.assertEqual(len(rev_parse_cmds), 1, rev_parse_cmds)

            # 2. object_ids() with empty paths returns {} without spawning git.
            cmds.clear()
            with mock.patch.object(jif, "run_bounded", new=spy_run):
                self.assertEqual(jif.object_ids(str(repo), "HEAD", []), {})
            self.assertEqual(cmds, [])

            # 3. product_inputs() keeps docs/mdm via O(1) keep_ancestors while dropping docs/drop.md.
            with mock.patch.object(jif, "product_keeps", return_value={"docs/mdm/keep.json"}):
                prod = jif.product_inputs(str(repo), "HEAD")
            self.assertIn("docs/mdm/keep.json", prod)
            self.assertNotIn("docs/drop.md", prod)
            self.assertIn("src", prod)

            # 4. nightly-pr-build with recipe_rev overlaps product_inputs and recipe object_ids via Barrier(2).
            pr_barrier = threading.Barrier(2, timeout=5.0)

            def fake_prod(_r, _c):
                pr_barrier.wait()
                return {"src": "040000 tree " + "1" * 40}

            def fake_oids(_r, _c, paths):
                pr_barrier.wait()
                return {p: "100644 blob " + "2" * 40 for p in paths}

            with mock.patch.object(jif, "product_inputs", new=fake_prod), \
                    mock.patch.object(jif, "object_ids", new=fake_oids):
                d2, v2 = jif.fingerprint(str(repo), "HEAD", "nightly-pr-build", ["arch=arm64"], recipe_rev=base)
            self.assertEqual(len(d2), 64)
            self.assertIn("scripts/ci/nightly_pr_build.py", v2["inputs"])


class AffectedTestsAndSwiftLinuxTargetsWave164Tests(unittest.TestCase):
    """Wave 164: affected_tests.py parallel plan/ci_jobs/browser-scan & swift_linux_targets.py parallel dump/classify."""

    def test_affected_tests_plan_overlaps_focused_workspaces_and_ci_jobs(self) -> None:
        at = _load_file("affected_tests_w164", CI / "affected_tests.py")
        top_barrier = threading.Barrier(3, timeout=5.0)
        sub_barrier = threading.Barrier(4, timeout=5.0)

        def fake_focused(_root, _files):
            top_barrier.wait()
            return {"cargo": {"changed": False}, "swift": [], "swift_deferred": "", "web": [], "python": [], "native": [], "unmapped": [], "docs": []}

        def fake_workspaces(_root, _files):
            top_barrier.wait()
            return set()

        def fake_ci_jobs(_root, _base, _head, _files):
            top_barrier.wait()
            return [{"workflow": "w", "job": "j", "run": False, "why": "ok"}]

        def fake_rust_may_read(_root, _files):
            sub_barrier.wait()
            return False

        def fake_naming(_root, _docs):
            sub_barrier.wait()
            return {}, [], []

        def fake_web_app(_root, _files):
            sub_barrier.wait()
            return []

        def fake_extra(_root, _files):
            sub_barrier.wait()
            return []

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            # Also exercise parallel is_browser_test (> 8 files) in Planner.web.
            (root / "webviews/test").mkdir(parents=True)
            web_files = []
            for i in range(10):
                rel = f"test/t{i:02d}.test.ts"
                body = "requireBrowserLane();\n" if i == 3 else "expect(1).toBe(1);\n"
                (root / "webviews" / rel).write_text(body, encoding="utf-8")
                web_files.append(rel)
            planner = at.Planner(root, "a" * 40, "b" * 40, 2)
            planner.web(web_files)
            kinds = {u["name"]: u["env"] if "env" in u else u["argv"] for u in planner.units}
            self.assertTrue(any(k.startswith("web-browser") for k in kinds))
            self.assertTrue(any(k.startswith("web-") or k == "web" for k in kinds))

            with mock.patch.object(at.focused_tests, "plan", new=fake_focused), \
                    mock.patch.object(at, "rust_workspaces", new=fake_workspaces), \
                    mock.patch.object(at, "ci_jobs", new=fake_ci_jobs), \
                    mock.patch.object(at, "rust_may_read", new=fake_rust_may_read), \
                    mock.patch.object(at, "tests_naming", new=fake_naming), \
                    mock.patch.object(at, "web_app_reached", new=fake_web_app), \
                    mock.patch.object(at, "extra_python", new=fake_extra), \
                    mock.patch.object(at, "python_lane_tests", return_value={}):
                out = at.plan(root, "a" * 40, "b" * 40, ["docs/note.md"], 2, False)
            self.assertFalse(out["all"])
            self.assertEqual(out["ci_jobs"], [{"workflow": "w", "job": "j", "run": False, "why": "ok"}])

    def test_swift_linux_targets_parallelizes_dump_targets_and_classify(self) -> None:
        slt = _load_file("swift_linux_targets_w164", CI / "swift_linux_targets.py")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for idx in range(2):
                pdir = root / f"Packages/Pkg{idx}"
                (pdir / f"Sources/Lib{idx}").mkdir(parents=True)
                (pdir / "Package.swift").write_text(
                    f'// swift-tools-version: 6.0\nlet p = Package(targets: [.target(name: "Lib{idx}")])\n',
                    encoding="utf-8",
                )
                (pdir / f"Sources/Lib{idx}/A.swift").write_text("import Foundation\n", encoding="utf-8")

            # 1. classify() runs scan_imports across targets concurrently via Barrier(2).
            scan_barrier = threading.Barrier(2, timeout=5.0)
            real_scan = slt.scan_imports

            def spy_scan(t):
                scan_barrier.wait()
                return real_scan(t)

            with mock.patch.object(slt, "ROOT", root), \
                    mock.patch.object(slt, "linux_packages", return_value={}), \
                    mock.patch.object(slt, "read_list", return_value=set()), \
                    mock.patch.object(slt, "scan_imports", new=spy_scan):
                targets = slt.classify()
            self.assertEqual({t.name for t in targets}, {"Lib0", "Lib1"})

            # 2. main(--verify) runs dump_targets across packages concurrently via Barrier(2).
            dump_barrier = threading.Barrier(2, timeout=5.0)

            def fake_dump(pkg, _env, _swift):
                dump_barrier.wait()
                return {"Lib0"} if pkg.endswith("Pkg0") else {"Lib1"}

            with mock.patch.object(slt, "linux_packages", return_value={"Packages/Pkg0": {}, "Packages/Pkg1": {}}), \
                    mock.patch.object(slt, "read_list", return_value={("Packages/Pkg0", "Lib0"), ("Packages/Pkg1", "Lib1")}), \
                    mock.patch.object(slt, "dump_targets", new=fake_dump), \
                    mock.patch.object(sys, "argv", ["swift_linux_targets.py", "--verify"]):
                self.assertEqual(slt.main(), 0)


def _run_pool_case(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    result = unittest.TestResult()
    cls(method_name).run(result)
    return (
        cls_name,
        method_name,
        result.testsRun,
        [(str(t), tb) for t, tb in result.failures],
        [(str(t), tb) for t, tb in result.errors],
        [(str(t), r) for t, r in result.skipped],
    )


def _maybe_run_parallel():
    import multiprocessing as mp  # noqa: PLC0415
    import os as _os  # noqa: PLC0415
    import sys as _sys  # noqa: PLC0415
    import time as _time  # noqa: PLC0415
    if (
        len(_sys.argv) > 1
        or _os.environ.get("TEST_CI_SYSCALL_BYTE_WAVE4_SERIAL") == "1"
        or _sys.platform == "win32"
    ):
        return
    loader = unittest.defaultTestLoader
    items = []
    for name, obj in sorted(globals().items()):
        if isinstance(obj, type) and issubclass(obj, unittest.TestCase) and obj is not unittest.TestCase:
            if (
                obj.setUpClass.__func__ is not unittest.TestCase.setUpClass.__func__
                or obj.tearDownClass.__func__ is not unittest.TestCase.tearDownClass.__func__
            ):
                return
            for m in loader.getTestCaseNames(obj):
                items.append((name, m))
    workers = min(8, _os.cpu_count() or 1, len(items))
    if workers <= 1:
        return
    t0 = _time.monotonic()
    ctx = mp.get_context("fork")
    with ctx.Pool(processes=workers) as pool:
        rows = list(pool.imap_unordered(_run_pool_case, items, chunksize=1))
    dt = _time.monotonic() - t0
    total = sum(r[2] for r in rows)
    fails = [f for r in rows for f in r[3]]
    errs = [e for r in rows for e in r[4]]
    skips = [s for r in rows for s in r[5]]
    for label, tb in errs:
        _sys.stderr.write("=" * 70 + f"\nERROR: {label}\n" + "-" * 70 + f"\n{tb}")
    for label, tb in fails:
        _sys.stderr.write("=" * 70 + f"\nFAIL: {label}\n" + "-" * 70 + f"\n{tb}")
    _sys.stderr.write("-" * 70 + f"\nRan {total} tests in {dt:.3f}s\n\n")
    if fails or errs:
        parts = []
        if fails:
            parts.append(f"failures={len(fails)}")
        if errs:
            parts.append(f"errors={len(errs)}")
        if skips:
            parts.append(f"skipped={len(skips)}")
        joined = ", ".join(parts)
        _sys.stderr.write(f"FAILED ({joined})\n")
        _sys.exit(1)
    suffix = f" (skipped={len(skips)})" if skips else ""
    _sys.stderr.write(f"OK{suffix}\n")
    _sys.exit(0)


if __name__ == "__main__":
    _maybe_run_parallel()
    unittest.main()
