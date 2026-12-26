#!/usr/bin/env python3
"""Parity and mock-safety tests for scripts/perf-bench/ Wave 3A."""
from __future__ import annotations

import http.server
import importlib.util
import os
from pathlib import Path
import plistlib
import platform
import socketserver
import struct
import subprocess
import sys
import tempfile
import threading
import unittest
from unittest import mock

HERE = Path(__file__).resolve().parent
PERF_BENCH = HERE.parent
if str(PERF_BENCH) not in sys.path:
    sys.path.insert(0, str(PERF_BENCH))


def _load(name: str, filename: str):
    path = PERF_BENCH / filename
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


class PerfBenchWave3ATests(unittest.TestCase):
    def test_fetch_browsers_macho_archs_and_find_apps(self):
        fb = _load("test_w3a_fb", "fetch_browsers.py")
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            # Thin arm64 + universal fat arm64/x86_64
            thin = root / "thin_arm64"
            thin.write_bytes(struct.pack("<II", 0xFEEDFACF, 0x0100000C) + b"\x00" * 24)
            self.assertEqual(fb._macho_archs(str(thin)), ["arm64"])

            fat = root / "fat_univ"
            fat.write_bytes(
                struct.pack(">II", 0xCAFEBABE, 2)
                + struct.pack(">IIIII", 0x0100000C, 0, 0, 0, 0)
                + struct.pack(">IIIII", 0x01000007, 0, 0, 0, 0)
            )
            self.assertEqual(fb._macho_archs(str(fat)), ["arm64", "x86_64"])

            bundle = root / "Test.app"
            (bundle / "Contents" / "MacOS").mkdir(parents=True)
            (bundle / "Contents" / "MacOS" / "Test").write_bytes(fat.read_bytes())
            with open(bundle / "Contents" / "Info.plist", "wb") as f:
                plistlib.dump({"CFBundleExecutable": "Test"}, f)
            with mock.patch.object(platform, "machine", return_value="arm64"):
                self.assertTrue(fb.runs_here(str(bundle)))
            with mock.patch.object(platform, "machine", return_value="riscv64"):
                self.assertFalse(fb.runs_here(str(bundle)))

            # Mock safety: patched subprocess.run still intercepts runs_here
            fake = subprocess.CompletedProcess(["lipo"], 0, stdout="riscv64\n", stderr="")
            with mock.patch.object(fb.subprocess, "run", return_value=fake) as mrun:
                with mock.patch.object(platform, "machine", return_value="riscv64"):
                    self.assertTrue(fb.runs_here(str(bundle)))
                mrun.assert_called_once()

            # _find_app_bundles prunes nested helper apps and matches os.walk
            pkg = root / "pkg"
            (pkg / "a" / "Outer.app" / "Contents" / "Helpers" / "Helper.app").mkdir(parents=True)
            (pkg / "Top.app").mkdir(parents=True)
            fast = fb._find_app_bundles(str(pkg))
            orig_walk = os.walk
            with mock.patch.object(fb.os, "walk", side_effect=orig_walk):
                slow = fb._find_app_bundles(str(pkg))
            self.assertEqual(fast, slow)
            self.assertEqual([Path(x).name for x in fast], ["Top.app", "Outer.app"])

    def test_session_fixture_schema_versions_and_du_mb(self):
        sf = _load("test_w3a_sf", "session_fixture.py")
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            src = root / "cmux-tui" / "crates" / "cmux-tui-core" / "src"
            (src / "sub").mkdir(parents=True)
            (src / "a.rs").write_text("pub const REGISTRY_SCHEMA_VERSION: u32 = 7;\n", encoding="utf-8")
            (src / "a_tests.rs").write_text("pub const TEST_SCHEMA_VERSION: u32 = 99;\n", encoding="utf-8")
            (src / "sub" / "b.rs").write_text("const JOURNAL_SCHEMA_VERSION: u64 = 3;\n", encoding="utf-8")
            (src / "sub" / "noop.rs").write_text("pub fn noop() {}\n", encoding="utf-8")

            fast = sf.schema_versions(str(root))
            orig_walk = os.walk
            with mock.patch.object(sf.os, "walk", side_effect=orig_walk):
                slow = sf.schema_versions(str(root))
            self.assertEqual(fast, slow)
            self.assertEqual(fast, {"a.rs": ["REGISTRY_SCHEMA_VERSION=7"], "sub/b.rs": ["JOURNAL_SCHEMA_VERSION=3"]})

            # du_mb parity with system du -sk
            data = root / "du_tree"
            (data / "sub").mkdir(parents=True)
            (data / "f1.bin").write_bytes(b"x" * 16384)
            (data / "sub" / "f2.bin").write_bytes(b"y" * 32768)
            os.link(data / "f1.bin", data / "f1_link.bin")
            fast_mb = sf.du_mb(str(data))
            orig_run = subprocess.run
            with mock.patch.object(sf.subprocess, "run", side_effect=orig_run):
                slow_mb = sf.du_mb(str(data))
            self.assertEqual(fast_mb, slow_mb)

    def test_rivals_bundle_mb_and_signed_items_parity(self):
        rv = _load("test_w3a_rv", "rivals.py")
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            app = root / "Demo.app"
            (app / "Contents" / "_CodeSignature").mkdir(parents=True)
            (app / "Contents" / "MacOS").mkdir(parents=True)
            (app / "Contents" / "MacOS" / "Demo").write_bytes(b"\xcf\xfa\xed\xfe" + b"\x00" * 64)
            (app / "Contents" / "Frameworks" / "Foo.framework" / "Versions" / "A" / "_CodeSignature").mkdir(parents=True)
            (app / "Contents" / "Frameworks" / "Foo.framework" / "Versions" / "A" / "Foo").write_bytes(
                b"\xca\xfe\xba\xbe\x00\x00\x00\x02" + b"\x00" * 64
            )
            os.symlink("A", app / "Contents" / "Frameworks" / "Foo.framework" / "Versions" / "Current")
            (app / "Contents" / "Resources").mkdir(parents=True)
            (app / "Contents" / "Resources" / "readme.txt").write_text("hello", encoding="utf-8")

            fast_sig = rv.signed_items(str(app))
            orig_walk = os.walk
            with mock.patch.object(rv.os, "walk", side_effect=orig_walk):
                slow_sig = rv.signed_items(str(app))
            self.assertEqual(fast_sig, slow_sig)
            self.assertEqual(fast_sig["machos"], 2)
            self.assertEqual(fast_sig["bundles"], 2)

            fast_mb = rv.bundle_mb(str(app))
            orig_run = subprocess.run
            with mock.patch.object(rv.subprocess, "run", side_effect=orig_run):
                slow_mb = rv.bundle_mb(str(app))
            self.assertEqual(fast_mb, slow_mb)

    def test_xbench_tree_states_clone_and_cdp_keepalive(self):
        xb = _load("test_w3a_xb", "xbench.py")
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root / "a" / "b").mkdir(parents=True)
            (root / "a" / "SingletonLock").write_text("1", encoding="utf-8")
            (root / "a" / "b" / "data.json").write_text("{}", encoding="utf-8")
            fast_ts = xb.tree_states(str(root))
            orig_walk = os.walk
            with mock.patch.object(xb.os, "walk", side_effect=orig_walk):
                slow_ts = xb.tree_states(str(root))
            self.assertEqual(fast_ts, slow_ts)

            dst = root / "cloned"
            xb.clone(str(root / "a"), str(dst))
            self.assertFalse((dst / "SingletonLock").exists())
            self.assertTrue((dst / "b" / "data.json").exists())

        # Chromium.cdp keep-alive + 404 HTTPError + mock fallback
        class _H(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"
            def log_message(self, *args):
                pass
            def address_string(self):
                return self.client_address[0]
            def do_GET(self):
                if self.path == "/404":
                    body = b"No such target id"
                    self.send_response(404)
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                    return
                body = b'{"Browser":"Chrome"}'
                self.send_response(200)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

        class _S(socketserver.ThreadingMixIn, http.server.HTTPServer):
            daemon_threads = True
            allow_reuse_address = True

        srv = _S(("127.0.0.1", 0), _H)
        port = srv.server_address[1]
        t = threading.Thread(target=srv.serve_forever, daemon=True)
        t.start()
        ch = object.__new__(xb.ChromiumBrowser)
        ch.port = port
        try:
            self.assertEqual(ch.cdp("/json/version"), {"Browser": "Chrome"})
            self.assertEqual(ch.cdp("/json/version"), {"Browser": "Chrome"})
            with self.assertRaises(xb.urllib.error.HTTPError) as ctx:
                ch.cdp("/404")
            self.assertEqual(ctx.exception.code, 404)
            self.assertIn(b"No such target id", ctx.exception.read())
        finally:
            ch._close_cdp_conn()
            srv.shutdown()
            srv.server_close()

        class _FakeResp:
            def __enter__(self):
                return self
            def __exit__(self, *a):
                pass
            def read(self):
                return b'{"mocked":true}'

        with mock.patch.object(xb.urllib.request, "urlopen", return_value=_FakeResp()) as mopen:
            self.assertEqual(ch.cdp("/json/version"), {"mocked": True})
            mopen.assert_called_once()

    def test_parity_chrome_cdp_main_pid_mock_safety(self):
        pc = _load("test_w3a_pc", "parity_chrome_cdp.py")
        fake = subprocess.CompletedProcess(
            ["ps"], 0, stdout="  4242 /Applications/Google Chrome.app --user-data-dir=/tmp/demo\n", stderr=""
        )
        with mock.patch.object(pc.subprocess, "run", return_value=fake) as mrun:
            self.assertEqual(pc.Chrome.main_pid("/tmp/demo"), 4242)
            mrun.assert_called_once()
        if sys.platform == "linux":
            self.assertIsNone(pc.Chrome.main_pid("/nonexistent-chrome-profile-xyz"))


if __name__ == "__main__":
    unittest.main()
