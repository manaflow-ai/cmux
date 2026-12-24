#!/usr/bin/env python3
"""Syscall & Byte-Level Wave 7 verification tests.

Covers:
1. app_bundle_parity: zero-fork pure-Python Mach-O dylib parser (thin 64/32,
   big-endian, fat universal, non-Mach-O), os.scandir _CodeSignature pruning,
   and compare() parity diffs.
2. relocate_package_framework_rpaths: single-read thin/fat Mach-O rpaths()
   (including >8 KiB load-command regions) and hoisted-realpath stale_rpaths().
3. builder_products: os.scandir inventory() and reap() read-only dir chmod.
4. publish-release-assets / restore-r2-artifact: hashlib.file_digest and
   Python 3.9 memoryview fallback bit-exactness.
5. Migrated LEGACY scripts (LEGACY 24 -> 0): HTTP/1.1 keep-alive TCP socket
   reuse, streaming redirect / size-cap handling, and unittest mock
   compatibility (urllib.request.urlopen & submodule_forward_only.urlopen).
"""
from __future__ import annotations

import hashlib
import http.server
import importlib.util
import io
import json
import os
import plistlib
import shutil
import socket
import stat
import struct
import sys
import tempfile
import threading
import unittest
import urllib.request
from datetime import datetime, timedelta, timezone
from pathlib import Path
from unittest import mock

import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind (Local Network prompt): tools/test_python_http_server_no_lookup.py

ROOT = Path(__file__).resolve().parents[1]
CI = ROOT / "scripts" / "ci"
sys.path.insert(0, str(CI))


def _load(name: str, filename: str):
    spec = importlib.util.spec_from_file_location(name, CI / filename)
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


app_bundle_parity = _load("wave7_app_bundle_parity", "app_bundle_parity.py")
relocate = _load("wave7_relocate", "relocate_package_framework_rpaths.py")
builder_products = _load("wave7_builder_products", "builder_products.py")
publish_assets = _load("wave7_publish_assets", "publish-release-assets.py")
triage_radar = _load("wave7_triage_radar", "triage-radar.py")
finalize_release = _load("wave7_finalize_release", "finalize-release.py")
submodule_fwd = _load("wave7_submodule_fwd", "submodule_forward_only.py")
stop_doomed = _load("wave7_stop_doomed", "stop_if_publish_doomed.py")
actions_prune = _load("wave7_actions_prune", "actions_artifact_prune.py")
ci_steps = _load("wave7_ci_steps", "ci_steps.py")


def _make_dylib_cmd(cmd: int, install_name: str, *, endian: str = "<") -> bytes:
    raw = install_name.encode("utf-8") + b"\0"
    str_off = 24
    total = str_off + len(raw)
    pad = (-total) % 8
    cmdsize = total + pad
    return struct.pack(endian + "IIIIII", cmd, cmdsize, str_off, 0, 0, 0) + raw + b"\0" * pad


def _make_rpath_cmd(rpath: str, *, endian: str = "<") -> bytes:
    raw = rpath.encode("utf-8") + b"\0"
    str_off = 12
    total = str_off + len(raw)
    pad = (-total) % 8
    cmdsize = total + pad
    return struct.pack(endian + "III", 0x8000001C, cmdsize, str_off) + raw + b"\0" * pad


def _make_thin_macho(cmds: list[bytes], *, bits: int = 64, endian: str = "<", cputype: int = 0x0100000C) -> bytes:
    payload = b"".join(cmds)
    if bits == 64:
        magic = 0xFEEDFACF if endian == "<" else 0xFEEDFACF
        hdr = struct.pack(endian + "IIIIIIII", magic, cputype, 0, 2, len(cmds), len(payload), 0, 0)
    else:
        magic = 0xFEEDFACE
        hdr = struct.pack(endian + "IIIIIII", magic, cputype, 0, 2, len(cmds), len(payload), 0)
    return hdr + payload


def _make_fat_macho(slices: list[tuple[int, bytes]]) -> bytes:
    nfat = len(slices)
    offset = 8 + nfat * 20
    offset = (offset + 4095) & ~4095
    entries = []
    blobs = bytearray(offset)
    struct.pack_into(">II", blobs, 0, 0xCAFEBABE, nfat)
    cur = offset
    for idx, (cputype, data) in enumerate(slices):
        struct.pack_into(">IIIII", blobs, 8 + idx * 20, cputype, 0, cur, len(data), 12)
        blobs.extend(data)
        pad = (-len(data)) % 4096
        blobs.extend(b"\0" * pad)
        cur += len(data) + pad
    return bytes(blobs)


class AppBundleParityWave7Tests(unittest.TestCase):
    def test_pure_python_macho_dylib_parser_handles_thin_fat_be_and_non_macho(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            thin64 = root / "thin64"
            thin64.write_bytes(_make_thin_macho([
                _make_dylib_cmd(0xD, "@rpath/libSelf.dylib"),
                _make_dylib_cmd(0xC, "/usr/lib/libSystem.B.dylib"),
                _make_dylib_cmd(0x80000018, "/System/Library/Frameworks/AppKit.framework/AppKit"),
                _make_dylib_cmd(0x8000001F, "@rpath/libReexport.dylib"),
                _make_dylib_cmd(0x20, "@rpath/libLazy.dylib"),
                _make_dylib_cmd(0x80000023, "@rpath/libUpward.dylib"),
            ], bits=64, endian="<"))
            self.assertEqual(app_bundle_parity.libs(str(thin64)), sorted([
                "@rpath/libSelf.dylib",
                "/usr/lib/libSystem.B.dylib",
                "/System/Library/Frameworks/AppKit.framework/AppKit",
                "@rpath/libReexport.dylib",
                "@rpath/libLazy.dylib",
                "@rpath/libUpward.dylib",
            ]))

            thin32_be = root / "thin32_be"
            thin32_be.write_bytes(_make_thin_macho([
                _make_dylib_cmd(0xC, "/usr/lib/libz.1.dylib", endian=">"),
            ], bits=32, endian=">"))
            self.assertEqual(app_bundle_parity.libs(str(thin32_be)), ["/usr/lib/libz.1.dylib"])

            arm = _make_thin_macho([_make_dylib_cmd(0xC, "/usr/lib/libSystem.B.dylib")], cputype=0x0100000C)
            x86 = _make_thin_macho([
                _make_dylib_cmd(0xC, "/usr/lib/libSystem.B.dylib"),
                _make_dylib_cmd(0xC, "@rpath/libX86Only.dylib"),
            ], cputype=0x01000007)
            fat = root / "universal"
            fat.write_bytes(_make_fat_macho([(0x0100000C, arm), (0x01000007, x86)]))
            self.assertEqual(
                app_bundle_parity.libs(str(fat)),
                ["/usr/lib/libSystem.B.dylib", "@rpath/libX86Only.dylib"],
            )

            plain = root / "readme.txt"
            plain.write_text("not a mach-o file at all")
            self.assertIsNone(app_bundle_parity.libs(str(plain)))

    def test_files_prunes_code_signature_and_compare_detects_dylib_diff(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for side, extra_lib in (("fleet", None), ("mac", "@rpath/libExtra.dylib")):
                app = root / side / "App.app"
                (app / "Contents/MacOS").mkdir(parents=True)
                (app / "Contents/_CodeSignature/Nested").mkdir(parents=True)
                (app / "Contents/_CodeSignature/CodeResources").write_text(side)
                (app / "Contents/_CodeSignature/Nested/sig").write_text(side)
                (app / "Contents/Info.plist").write_bytes(plistlib.dumps({"CFBundleVersion": "1"}))
                cmds = [_make_dylib_cmd(0xC, "/usr/lib/libSystem.B.dylib")]
                if extra_lib:
                    cmds.append(_make_dylib_cmd(0xC, extra_lib))
                (app / "Contents/MacOS/App").write_bytes(_make_thin_macho(cmds))
            fleet_files = app_bundle_parity.files(str(root / "fleet/App.app"))
            self.assertEqual(sorted(fleet_files), ["Contents/Info.plist", "Contents/MacOS/App"])
            diff = app_bundle_parity.compare(str(root / "fleet/App.app"), str(root / "mac/App.app"))
            self.assertFalse(diff["match"])
            self.assertEqual(diff["macho_link_diffs"], [{
                "path": "Contents/MacOS/App",
                "only_fleet": [],
                "only_mac": ["@rpath/libExtra.dylib"],
            }])


class RelocateRpathsWave7Tests(unittest.TestCase):
    def test_single_read_and_large_load_commands_and_fat_slices(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            small = root / "small"
            small.write_bytes(_make_thin_macho([
                _make_rpath_cmd("/tmp/cmux-ci-2/derived-data-compile-admission/Build/Products/Debug/PackageFrameworks"),
                _make_rpath_cmd("@executable_path/../Frameworks"),
            ]))
            self.assertEqual(relocate.rpaths(small), [
                "/tmp/cmux-ci-2/derived-data-compile-admission/Build/Products/Debug/PackageFrameworks",
                "@executable_path/../Frameworks",
            ])

            # >8 KiB of load commands forces the tail-read continuation path.
            pad_cmds = [_make_dylib_cmd(0xC, f"/usr/lib/libpad{i:04d}_" + "x" * 60 + ".dylib") for i in range(110)]
            pad_cmds.append(_make_rpath_cmd("@loader_path/PackageFrameworks"))
            large = root / "large"
            large.write_bytes(_make_thin_macho(pad_cmds))
            self.assertGreater(large.stat().st_size, 8192)
            self.assertEqual(relocate.rpaths(large), ["@loader_path/PackageFrameworks"])

            s1 = _make_thin_macho([_make_rpath_cmd("@loader_path/ArmFrameworks")], cputype=0x0100000C)
            s2 = _make_thin_macho([_make_rpath_cmd("@loader_path/X86Frameworks")], cputype=0x01000007)
            fat = root / "fat"
            fat.write_bytes(_make_fat_macho([(0x0100000C, s1), (0x01000007, s2)]))
            self.assertEqual(relocate.rpaths(fat), ["@loader_path/ArmFrameworks", "@loader_path/X86Frameworks"])


class BuilderProductsWave7Tests(unittest.TestCase):
    def test_inventory_and_reap_unlocks_readonly_nested_dirs(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            old = root / "10-1-nightly"
            nested = old / "signed/App.app/Contents"
            nested.mkdir(parents=True)
            (nested / "payload").write_text("ok")
            stamp = (datetime.now(timezone.utc) - timedelta(hours=36)).strftime(builder_products.STAMP)
            (old / "kept.txt").write_text(
                f"run=10 attempt=1 job=nightly build_sha={'a' * 40} build=1 kept={stamp}\n"
            )
            os.chmod(nested, stat.S_IRUSR | stat.S_IXUSR)
            try:
                inv = builder_products.inventory(root)
                self.assertEqual(len(inv), 1)
                self.assertEqual(inv[0][1], old)
                with mock.patch.dict(os.environ, {"CMUX_NIGHTLY_KEEP_RUNS": "0"}):
                    builder_products.reap(root)
                self.assertFalse(old.exists())
            finally:
                if nested.exists():
                    os.chmod(nested, 0o700)


class FileDigestWave7Tests(unittest.TestCase):
    def test_publish_asset_read_matches_sha256_on_both_fast_and_fallback_paths(self):
        with tempfile.TemporaryDirectory() as tmp:
            blob = Path(tmp) / "sample.dmg"
            payload = os.urandom(600 * 1024 + 13)
            blob.write_bytes(payload)
            expected = "sha256:" + hashlib.sha256(payload).hexdigest()
            fast = publish_assets.Asset.read(blob)
            self.assertEqual((fast.size, fast.digest), (len(payload), expected))
            # Simulate Python 3.9/3.10 without hashlib.file_digest.
            orig = getattr(hashlib, "file_digest", None)
            if orig is not None:
                with mock.patch.object(publish_assets, "hashlib", mock.MagicMock(wraps=hashlib)):
                    del publish_assets.hashlib.file_digest
                    fallback = publish_assets.Asset.read(blob)
                self.assertEqual((fallback.size, fallback.digest), (len(payload), expected))


class LegacyUrlopenDrainWave7Tests(unittest.TestCase):
    def _start_server(self):
        stats = {"accepts": 0, "requests": 0, "lock": threading.Lock()}

        class KeepAliveServer(http.server.ThreadingHTTPServer):
            def get_request(self):
                conn, addr = super().get_request()
                conn.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                with stats["lock"]:
                    stats["accepts"] += 1
                return conn, addr

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, fmt, *args):
                return

            def do_GET(self):
                with stats["lock"]:
                    stats["requests"] += 1
                if self.path == "/big":
                    body = b"x" * 2048
                elif self.path == "/empty":
                    self.send_response(204)
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return
                else:
                    body = json.dumps({"ok": True, "path": self.path}).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

        server = KeepAliveServer(("127.0.0.1", 0), Handler)
        t = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True)
        t.start()
        self.addCleanup(server.shutdown)
        self.addCleanup(server.server_close)
        return f"http://127.0.0.1:{server.server_address[1]}", stats

    def test_triage_radar_reuses_single_keepalive_socket(self):
        base, stats = self._start_server()
        triage_radar._HTTP_POOL = None
        client = triage_radar.GitHub("tok", "o/r")
        with mock.patch.object(triage_radar, "API", base):
            for i in range(8):
                self.assertEqual(client.request("GET", f"/item/{i}"), {"ok": True, "path": f"/item/{i}"})
            self.assertEqual(client.request("GET", "/empty"), {})
        self.assertEqual(stats["requests"], 9)
        self.assertEqual(stats["accepts"], 1)

    def test_actions_artifact_prune_reuses_single_keepalive_socket(self):
        base, stats = self._start_server()
        actions_prune._HTTP_POOL = None
        client = actions_prune.GitHub("o/r", "tok")
        with mock.patch.object(actions_prune, "API", base):
            for i in range(6):
                self.assertEqual(client.request("GET", f"/actions/artifacts?p={i}"),
                                 {"ok": True, "path": f"/repos/o/r/actions/artifacts?p={i}"})
        self.assertEqual(stats["requests"], 6)
        self.assertEqual(stats["accepts"], 1)

    def test_ci_steps_step_results_honors_patched_urlopen(self):
        seen = []

        def fake_urlopen(req, timeout=None):
            seen.append(req.full_url)
            raise TimeoutError("simulated timeout")

        store = ci_steps.StepResults("http://127.0.0.1:9", True, {})
        self.assertIsInstance(store._pool.stats(), dict)
        with mock.patch.object(ci_steps.urllib.request, "urlopen", fake_urlopen):
            res = store.lookup("k" * 64, "step-a")
        self.assertIsNone(res)
        self.assertTrue(store.down)
        self.assertGreaterEqual(len(seen), 1)

    def test_submodule_forward_only_preserves_module_urlopen_mock_hook(self):
        class FakeResp:
            def __enter__(self):
                return self

            def __exit__(self, *_a):
                return False

            def read(self):
                return b'{"status":"behind","ahead_by":0,"behind_by":3}'

        with mock.patch.object(submodule_fwd, "urlopen", return_value=FakeResp()) as patched:
            rel = submodule_fwd.github_relation("https://github.com/o/r.git", "aaa", "bbb")
        self.assertEqual(rel, "forward")
        self.assertEqual(patched.call_count, 1)

    def test_stop_if_publish_doomed_uses_gh_http_when_unmocked_and_honors_urlopen_mock(self):
        env = {
            "GITHUB_REPOSITORY": "o/r",
            "GITHUB_RUN_ID": "9",
            "GITHUB_RUN_ATTEMPT": "1",
            "GH_TOKEN": "tok",
            "GITHUB_API_URL": "https://api.example",
        }
        with mock.patch.dict(os.environ, env), \
                mock.patch.object(stop_doomed.gh_http, "request", return_value=(200, b'{"jobs":[{"name":"a"}]}', {})) as gh_req:
            jobs = stop_doomed.jobs_of_attempt()
        self.assertEqual(jobs, [{"name": "a"}])
        self.assertEqual(gh_req.call_count, 1)

        with mock.patch.dict(os.environ, env), \
                mock.patch.object(urllib.request, "urlopen", return_value=io.BytesIO(b'{"jobs":[{"name":"b"}]}')) as mock_u:
            jobs = stop_doomed.jobs_of_attempt()
        self.assertEqual(jobs, [{"name": "b"}])
        self.assertEqual(mock_u.call_count, 1)


if __name__ == "__main__":
    unittest.main()
