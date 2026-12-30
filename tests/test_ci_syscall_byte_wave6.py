#!/usr/bin/env python3
"""Unit tests for Syscall & Byte-Level Performance Wave 6 in scripts/ci/."""

from __future__ import annotations

import hashlib
import http.server
import importlib.util
import json
import os
import struct
import sys
import tempfile
import threading
import unittest
import urllib.error
import urllib.request
from pathlib import Path
from unittest import mock

import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind (Local Network prompt): tools/test_python_http_server_no_lookup.py

ROOT = Path(__file__).resolve().parents[1]
CI_DIR = ROOT / "scripts" / "ci"
if str(CI_DIR) not in sys.path:
    sys.path.insert(0, str(CI_DIR))


def _load(mod_name: str, filename: str):
    if mod_name in sys.modules:
        return sys.modules[mod_name]
    spec = importlib.util.spec_from_file_location(mod_name, CI_DIR / filename)
    assert spec and spec.loader
    module = importlib.util.module_from_spec(spec)
    sys.modules[mod_name] = module
    spec.loader.exec_module(module)
    return module


def _make_thin_macho(cputype: int, cpusubtype: int = 0) -> bytes:
    return struct.pack("<IIIIIII", 0xFEEDFACF, cputype, cpusubtype, 2, 0, 0, 0) + b"\x00" * 32


def _make_fat_macho(entries: list[tuple[int, int]]) -> bytes:
    out = bytearray(struct.pack(">II", 0xCAFEBABE, len(entries)))
    off = 4096
    for cputype, cpusubtype in entries:
        out.extend(struct.pack(">IIIII", cputype, cpusubtype, off, 64, 12))
        off += 4096
    return bytes(out)


def _start_keepalive_server(handler_cls):
    stats = {"accepts": 0, "requests": 0, "lock": threading.Lock()}

    class KeepAliveServer(http.server.ThreadingHTTPServer):
        def get_request(self):
            conn, addr = super().get_request()
            with stats["lock"]:
                stats["accepts"] += 1
            return conn, addr

    server = KeepAliveServer(("127.0.0.1", 0), handler_cls)
    server.stats = stats
    thread = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True)
    thread.start()
    return server, f"http://127.0.0.1:{server.server_address[1]}", stats


class LipoMergeFastMachoTests(unittest.TestCase):
    def test_pure_python_macho_archs_parses_thin_fat_and_rejects_java_without_fork(self) -> None:
        mod = _load("lipo_merge_app_bundles", "lipo_merge_app_bundles.py")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            arm = root / "arm_bin"
            x86 = root / "x86_bin"
            fat = root / "fat_bin"
            java = root / "Main.class"
            arm.write_bytes(_make_thin_macho(0x0100000C, 0))
            x86.write_bytes(_make_thin_macho(0x01000007, 3))
            fat.write_bytes(_make_fat_macho([(0x01000007, 3), (0x0100000C, 0)]))
            # Java .class shares 0xCAFEBABE magic with minor=0, major=65 (>32)
            java.write_bytes(b"\xca\xfe\xba\xbe\x00\x00\x00\x41" + b"\x00" * 32)
            with mock.patch.object(mod.subprocess, "run", side_effect=AssertionError("must not fork lipo")):
                self.assertEqual(mod.lipo_archs("lipo", arm), ["arm64"])
                self.assertEqual(mod.lipo_archs("lipo", x86), ["x86_64"])
                self.assertEqual(mod.lipo_archs("lipo", fat), ["x86_64", "arm64"])
                self.assertEqual(mod.lipo_archs("lipo", java), [])

    def test_find_dsym_dwarf_dirs_skips_app_bundle(self) -> None:
        mod = _load("lipo_merge_app_bundles", "lipo_merge_app_bundles.py")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            app_dsym = root / "cmux.app/Contents/Frameworks/Inner.dSYM/Contents/Resources/DWARF"
            app_dsym.mkdir(parents=True)
            top_dsym = root / "cmux.app.dSYM/Contents/Resources/DWARF"
            top_dsym.mkdir(parents=True)
            self.assertEqual(mod._find_dsym_dwarf_dirs(root), [top_dsym])

    def test_merge_products_runs_macho_dsym_and_payload_stages_concurrently(self) -> None:
        mod = _load("lipo_merge_app_bundles", "lipo_merge_app_bundles.py")
        arm_bin = _make_thin_macho(0x0100000C, 0)
        x86_bin = _make_thin_macho(0x01000007, 3)
        fat_bin = _make_fat_macho([(0x0100000C, 0), (0x01000007, 3)])
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            arm_p, x86_p = root / "arm", root / "x86"
            for rel in ("cmux.app/Contents/MacOS/cmux", "cmux.app/Contents/Frameworks/LibA.dylib"):
                (arm_p / rel).parent.mkdir(parents=True, exist_ok=True)
                (x86_p / rel).parent.mkdir(parents=True, exist_ok=True)
                (arm_p / rel).write_bytes(arm_bin)
                (x86_p / rel).write_bytes(x86_bin)
            for dsym_name in ("cmux.app.dSYM", "LibA.dylib.dSYM"):
                for base, payload in ((arm_p, arm_bin), (x86_p, x86_bin)):
                    d = base / dsym_name / "Contents/Resources/DWARF/bin"
                    d.parent.mkdir(parents=True, exist_ok=True)
                    d.write_bytes(payload)
            rbh = arm_p / "cmux.app/Contents/Helpers/cmux-remote-browser-host.app/Contents/Info.plist"
            rbh.parent.mkdir(parents=True, exist_ok=True)
            rbh.write_text("<plist/>", encoding="utf-8")

            app_barrier = threading.Barrier(2, timeout=5)
            dsym_barrier = threading.Barrier(2, timeout=5)
            stage_barrier = threading.Barrier(2, timeout=5)

            def fake_merge_pair(lipo, arm_file, x86_file, scratch, rel_posix, *, x_archs=None):
                if ".dSYM/" in rel_posix:
                    dsym_barrier.wait()
                else:
                    app_barrier.wait()
                x86_file.write_bytes(fat_bin)
                return True

            orig_copy = mod.copy_arm64_only_payloads
            orig_dsyms = mod.merge_dsyms

            def barrier_copy(a, x):
                stage_barrier.wait()
                return orig_copy(a, x)

            def barrier_dsyms(lipo, a, x, s):
                stage_barrier.wait()
                return orig_dsyms(lipo, a, x, s)

            with mock.patch.object(mod, "merge_macho_pair", side_effect=fake_merge_pair), \
                    mock.patch.object(mod, "copy_arm64_only_payloads", side_effect=barrier_copy), \
                    mock.patch.object(mod, "merge_dsyms", side_effect=barrier_dsyms):
                stats = mod.merge_products(arm_p, x86_p, lipo="lipo")

            self.assertEqual(stats["merged_macho"], 2)
            self.assertEqual(stats["merged_dsyms"], 2)
            self.assertTrue(stats["copied_remote_browser_host"])
            self.assertEqual(stats["verified_macho"], 2)


class PruneXcodeCacheTests(unittest.TestCase):
    def test_scandir_allocated_kib_and_split_generations_exact(self) -> None:
        mod = _load("prune_xcode_compilation_cache", "prune-xcode-compilation-cache.py")
        with tempfile.TemporaryDirectory() as tmp:
            cas = Path(tmp) / "builtin"
            for name in ("v1.1", "v1.2", "v1.10"):
                d = cas / name / "nested"
                d.mkdir(parents=True)
                (d / "blob.bin").write_bytes(b"x" * 16384)
            live, stale = mod.split_generations(cas)
            self.assertEqual([p.name for p in live], ["v1.2", "v1.10"])
            self.assertEqual([p.name for p in stale], ["v1.1"])
            # Exact parity with legacy rglob lstat calculation
            expected = sum(getattr(p.lstat(), "st_blocks", 0) * 512 for p in [cas / "v1.1", *(cas / "v1.1").rglob("*")]) // 1024
            self.assertEqual(mod.allocated_kib(cas / "v1.1"), expected)


class ReleaseManifestAndCacheScandirTests(unittest.TestCase):
    def test_release_product_manifest_exact_with_symlinks_and_macho(self) -> None:
        mod = _load("release_product_manifest", "release_product_manifest.py")
        with tempfile.TemporaryDirectory() as tmp:
            app = Path(tmp) / "cmux.app"
            (app / "Contents/MacOS").mkdir(parents=True)
            (app / "Contents/Resources").mkdir(parents=True)
            exe = app / "Contents/MacOS/cmux"
            exe_bytes = _make_thin_macho(0x0100000C)
            exe.write_bytes(exe_bytes)
            txt = app / "Contents/Resources/readme.txt"
            txt.write_bytes(b"hello")
            (app / "Contents/Resources/alias.txt").symlink_to("readme.txt")
            got = mod.manifest(app)
            self.assertEqual(got["Contents/MacOS/cmux"], {
                "sha256": hashlib.sha256(exe_bytes).hexdigest(),
                "size": len(exe_bytes),
                "macho": True,
            })
            self.assertEqual(got["Contents/Resources/readme.txt"], {
                "sha256": hashlib.sha256(b"hello").hexdigest(),
                "size": 5,
            })
            self.assertEqual(got["Contents/Resources/alias.txt"], {"link": "readme.txt"})

    def test_release_product_manifest_overlaps_toolchain_and_file_hashing(self) -> None:
        mod = _load("release_product_manifest", "release_product_manifest.py")
        tc_barrier = threading.Barrier(2, timeout=5)

        def fake_run_bounded(cmd, **_kwargs):
            tc_barrier.wait()
            return mock.Mock(stdout="Xcode 26.6\n" if cmd[0] == "xcodebuild" else "15.4\n")

        with mock.patch.object(mod, "run_bounded", side_effect=fake_run_bounded):
            tc = mod._toolchain()
        self.assertEqual(tc, {"xcode": "Xcode 26.6", "sdk": "15.4"})

        hash_barrier = threading.Barrier(2, timeout=5)
        orig_digest = mod._digest

        def overlap_digest(path: Path):
            hash_barrier.wait()
            return orig_digest(path)

        with tempfile.TemporaryDirectory() as tmp:
            app = Path(tmp) / "cmux.app"
            (app / "Contents").mkdir(parents=True)
            (app / "Contents/a.bin").write_bytes(b"aaa")
            (app / "Contents/b.bin").write_bytes(b"bbb")
            with mock.patch.object(mod, "_digest", side_effect=overlap_digest):
                got = mod.manifest(app)
            self.assertEqual(sorted(got), ["Contents/a.bin", "Contents/b.bin"])

            write_barrier = threading.Barrier(2, timeout=5)
            out = Path(tmp) / "out.json"
            args = mock.Mock(app=str(app), out=str(out), sha="a" * 40, recipe="nightly")

            def overlap_tc():
                write_barrier.wait()
                return {"xcode": "26.6", "sdk": "15.4"}

            def overlap_manifest(_app: Path):
                write_barrier.wait()
                return got

            with mock.patch.object(mod, "_toolchain", side_effect=overlap_tc), \
                 mock.patch.object(mod, "manifest", side_effect=overlap_manifest):
                rc = mod.write(args)
            self.assertEqual(rc, 0)
            written = json.loads(out.read_text())
            self.assertEqual(written["toolchain"], {"xcode": "26.6", "sdk": "15.4"})
            self.assertEqual(sorted(written["files"]), ["Contents/a.bin", "Contents/b.bin"])

    def test_node_product_cache_and_ios_ffi_cache_scandir_and_sha256(self) -> None:
        npc = _load("node_product_cache", "node_product_cache.py")
        ffi = _load("ios_ffi_cache", "ios_ffi_cache.py")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            blob = root / "big.bin"
            payload = os.urandom(300_000)
            blob.write_bytes(payload)
            want = hashlib.sha256(payload).hexdigest()
            self.assertEqual(npc._sha256(blob), want)
            self.assertEqual(ffi.sha256(blob), want)

            # ios_ffi_cache listing + tree_bytes
            tree = root / "entry"
            (tree / "sub").mkdir(parents=True)
            (tree / "sub" / "a.bin").write_bytes(b"abcde")
            self.assertEqual(ffi.tree_bytes(tree), 5)
            self.assertEqual(ffi.listing(tree), {"sub/a.bin": [hashlib.sha256(b"abcde").hexdigest(), 5]})

            # node_product_cache _staging_snapshot
            store = npc.Store(root / "store")
            stag = store.root / "staging" / ("a" * 64 + ".tmp")
            (stag / "nested").mkdir(parents=True)
            (stag / "nested" / "f.dat").write_bytes(b"1234567")
            self.assertEqual(npc._staging_snapshot(store), (1, 7))


class MigratedKeepAlivePoolTests(unittest.TestCase):
    def test_pinned_files_mirror_and_fleet_results_reuse_single_keepalive_socket(self) -> None:
        mirror = _load("pinned_files_mirror", "pinned_files_mirror.py")
        fc = _load("fleet_compile_result", "fleet_compile_result.py")
        ff = _load("fleet_fast_tier_result", "fleet_fast_tier_result.py")
        seed = _load("machine_channel_cargo_seed_due", "machine_channel_cargo_seed_due.py")
        art = _load("nightly_next_artifact_check", "nightly_next_artifact_check.py")
        train = _load("nightly_next_train", "nightly_next_train.py")

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, fmt, *args):
                return

            def do_HEAD(self):
                with self.server.stats["lock"]:
                    self.server.stats["requests"] += 1
                self.send_response(200)
                self.send_header("Content-Length", "123")
                self.send_header("Last-Modified", "Wed, 23 Dec 2026 10:00:00 GMT")
                self.end_headers()

            def do_GET(self):
                with self.server.stats["lock"]:
                    self.server.stats["requests"] += 1
                body = b'{"ok":true}'
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

        server, base, stats = _start_keepalive_server(Handler)
        self.addCleanup(server.shutdown)
        self.addCleanup(server.server_close)

        # 6 sequential HEADs via pinned_files_mirror reuse 1 socket
        for i in range(6):
            self.assertTrue(mirror.edge_has(f"{base}/v1/any/pinned/{i}", 123))
        self.assertEqual(stats["accepts"], 1)

        # fleet_compile_result + fleet_fast_tier_result + machine_channel_cargo_seed_due + artifact_check + train
        self.assertEqual(fc.fetch(f"{base}/compile", 5)[:2], (200, {"ok": True}))
        self.assertEqual(ff.fetch(f"{base}/fast", 5)[:2], (200, {"ok": True}))
        with mock.patch.object(seed, "PUBLIC_URL", base):
            self.assertIsNotNone(seed.read_pointer_time("latest/key", timeout=5))
        self.assertEqual(art.fetch_url(f"{base}/notes.json"), b'{"ok":true}')
        self.assertEqual(train.http_get(f"{base}/verdict.json"), b'{"ok":true}')


class Wave153NightlyAndIosSimParallelTests(unittest.TestCase):
    def test_nightly_next_ring_retag_and_legacy_fetch_verdicts_concurrently(self):
        ring = _load("wave153_nightly_next_ring", "nightly_next_ring.py")
        feed_xml = (
            '<?xml version="1.0"?><rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel>'
            "<item><sparkle:version>200</sparkle:version><sparkle:channel>cmux-next-dev</sparkle:channel></item>"
            "<item><sparkle:version>100</sparkle:version><sparkle:channel>cmux-next-dev</sparkle:channel></item>"
            "</channel></rss>"
        )
        retag_barrier = threading.Barrier(2)

        def retag_verdict(build: str):
            retag_barrier.wait(timeout=5.0)
            return "pass" if build == "100" else None

        new_xml, summary = ring.retag(feed_xml, "on", retag_verdict)
        self.assertEqual(summary["channels"], {"200": "cmux-next-dev", "100": "cmux-next"})
        self.assertTrue(summary["changed"])
        self.assertIn("<sparkle:channel>cmux-next</sparkle:channel>", new_xml)

        legacy_barrier = threading.Barrier(2)

        def legacy_verdict(build: str):
            legacy_barrier.wait(timeout=5.0)
            return "pass" if build == "100" else None

        new_item = (
            '<?xml version="1.0"?><rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel>'
            "<item><sparkle:version>200</sparkle:version></item></channel></rss>"
        )
        cur_item = (
            '<?xml version="1.0"?><rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel>'
            "<item><sparkle:version>100</sparkle:version></item></channel></rss>"
        )
        _, leg_summary = ring.legacy(new_item, cur_item, "on", legacy_verdict)
        self.assertEqual(leg_summary["channels"], {"200": "cmux-next-dev", "100": "cmux-next"})

    def test_nightly_status_overlaps_three_initial_reads_and_folds_ffi_git_log(self):
        import datetime as dt

        ns = _load("wave153_nightly_status", "nightly_status.py")
        pub = "a" * 40
        tip = "b" * 40
        barrier = threading.Barrier(3)

        def fake_gh(path: str):
            if path.endswith("/releases/tags/nightly-next"):
                barrier.wait(timeout=5.0)
                return {
                    "body": f"cmux-published-sha: {pub}",
                    "assets": [{"name": "cmux-nightly-next-macos-arm64-77.dmg", "updated_at": "2026-12-29T10:00:00Z"}],
                }
            if path.endswith("/branches/feat-cmux-next"):
                barrier.wait(timeout=5.0)
                return {"commit": {"sha": tip, "commit": {"committer": {"date": "2026-12-29T12:00:00Z"}}}}
            if "/actions/workflows/" in path:
                barrier.wait(timeout=5.0)
                return {"workflow_runs": []}
            if "/compare/" in path:
                return {"ahead_by": 2}
            raise AssertionError(f"unexpected gh path: {path}")

        res = ns.status("o/r", gh=fake_gh, text=lambda _p: "", now=dt.datetime(2026, 12, 29, 13, tzinfo=dt.timezone.utc))
        self.assertEqual(res["published"]["build"], "77")
        self.assertEqual(res["waiting_commits"], 2)

        # FFI_DRIFT culprit fetches sha + metadata in a single git log invocation.
        git_calls = []
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            check = root / "scripts/cmux-next/check-app-ffi-pin.sh"
            check.parent.mkdir(parents=True)
            check.write_text("#!/bin/sh\necho Cargo.toml\n")
            check.chmod(0o755)

            def fake_git(*args):
                git_calls.append(args)
                return f"{tip}|{tip[:7]}|Alice|2026-12-29T11:00:00Z|bump ffi"

            with mock.patch.object(ns, "ROOT", root), mock.patch.object(ns, "git", side_effect=fake_git):
                info = ns.culprit(ns.FFI_DRIFT, pub, tip)
        self.assertEqual(len(git_calls), 1)
        self.assertEqual(info["sha"], tip)
        self.assertEqual(info["author"], "Alice")

    def test_nightly_deltas_yield_overlaps_feed_and_batched_ls_remote(self):
        import datetime as dt
        import subprocess

        ndy = _load("wave153_nightly_deltas_yield", "nightly_deltas_yield.py")
        sha_a, sha_b = "1" * 40, "2" * 40
        ls_calls = []

        def fake_run_bounded(argv, **_kw):
            ls_calls.append(argv)
            out = f"{sha_a}\trefs/heads/nightly-next\n{sha_b}\trefs/heads/feat-cmux-next\n"
            return subprocess.CompletedProcess(argv, 0, out, "")

        with mock.patch.object(ndy, "run_bounded", side_effect=fake_run_bounded):
            got = ndy.ls_remotes("o/r", ("nightly-next", "feat-cmux-next"))
        self.assertEqual(got, (sha_a, sha_b))
        self.assertEqual(len(ls_calls), 1)

        barrier = threading.Barrier(2)
        feed_xml = '<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel><item><sparkle:version>99</sparkle:version></item></channel></rss>'

        def fake_feed(_url: str) -> str:
            barrier.wait(timeout=5.0)
            return feed_xml

        def fake_ref(_repo: str, branch: str) -> str:
            if branch == "nightly-next":
                barrier.wait(timeout=5.0)
                return sha_a
            return sha_b

        now = dt.datetime(2026, 12, 30, tzinfo=dt.timezone.utc)
        rc = ndy.main(
            ["--repo", "o/r", "--build", "50", "--feed", "https://f.example/appcast.xml", "--signers", "1"],
            feed=fake_feed,
            ref=fake_ref,
            clock=lambda: now,
            sleep=lambda _s: None,
        )
        self.assertEqual(rc, 0)

    def test_nightly_next_retry_guard_overlaps_compile_check_and_run_jobs(self):
        rg = _load("wave153_nightly_retry_guard", "nightly_next_retry_guard.py")
        sha, tip = "a" * 40, "b" * 40
        barrier = threading.Barrier(2)

        def fake_cc(_repo, _sha):
            barrier.wait(timeout=5.0)
            return False

        def fake_det(_repo, _run):
            barrier.wait(timeout=5.0)
            return "Build nightly app (Release)"

        with mock.patch.object(rg, "compile_check_failed", side_effect=fake_cc), \
                mock.patch.object(rg, "deterministic_build_failure", side_effect=fake_det):
            reason = rg.doomed_reason("o/r", sha, "123", tip)
        self.assertIn("Build nightly app (Release)", reason)

    def test_ios_sim_public_reuses_keepalive_socket_across_token_and_calls(self):
        isp = _load("wave153_ios_sim_public", "ios_sim_public.py")

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, fmt, *args):
                return

            def do_GET(self):
                with self.server.stats["lock"]:
                    self.server.stats["requests"] += 1
                body = b'{"value":"tok-1"}'
                self.send_response(200)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def do_POST(self):
                with self.server.stats["lock"]:
                    self.server.stats["requests"] += 1
                self.rfile.read(int(self.headers.get("Content-Length") or 0))
                body = b'{"simsdk":true}'
                self.send_response(200)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

        server, base, stats = _start_keepalive_server(Handler)
        self.addCleanup(server.shutdown)
        self.addCleanup(server.server_close)
        isp._HTTP_POOL.close()
        self.addCleanup(isp._HTTP_POOL.close)

        env = {
            "ACTIONS_ID_TOKEN_REQUEST_URL": f"{base}/oidc",
            "ACTIONS_ID_TOKEN_REQUEST_TOKEN": "bearer",
        }
        with mock.patch.dict(os.environ, env), mock.patch.object(isp, "ROUTE", f"{base}/ios-sim"):
            for _ in range(3):
                self.assertEqual(isp.call("capabilities", tries=1), {"simsdk": True})
        self.assertEqual(stats["requests"], 6)
        self.assertEqual(stats["accepts"], 1)


if __name__ == "__main__":
    unittest.main()
