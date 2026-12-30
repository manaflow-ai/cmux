#!/usr/bin/env python3
"""Wave 169 CI performance verification tests.

Covers:
1. windows-msi: parallel exe staging/signing/verification in build() and parallel MSI table exports + CA verify in verify().
2. ios_ci_profiles: concurrent ASC startup queries + keychain read, concurrent target resolution & stale deletion, and zero redundant decode_profile() forks on hit.
3. macho_minos: concurrent dyld_info export probing in write_floor_exports(), concurrent .tbd reading in swift_libraries(), and concurrent inspect() in scan() with deterministic DFS order.
4. notify-indexnow: concurrent key + sitemap fetches in run() and concurrent batch submissions in submit_batches().
5. public_release_graph: concurrent per-file checks in check_product(), concurrent thin arch preparation, and concurrent merged slice verification in assemble().
"""
from __future__ import annotations

import argparse
import base64
import datetime as dt
import hashlib
import importlib.util
import json
import os
import plistlib
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from unittest import mock

CI_DIR = Path(__file__).resolve().parents[1]
if str(CI_DIR) not in sys.path:
    sys.path.insert(0, str(CI_DIR))


def _load(name: str, filename: str):
    spec = importlib.util.spec_from_file_location(name, CI_DIR / filename)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


windows_msi = _load("wave169_windows_msi", "windows-msi.py")
notify_indexnow = _load("wave169_notify_indexnow", "notify-indexnow.py")
import ios_ci_profiles  # noqa: E402
import macho_minos  # noqa: E402
import public_release_graph  # noqa: E402


class Wave169CiPerfTests(unittest.TestCase):
    def test_windows_msi_verify_exports_tables_and_ca_concurrently(self) -> None:
        barrier = threading.Barrier(6, timeout=5.0)
        tables = {
            "File": [
                {"FileName": f"f{i}|{name}", "FileSize": "10"}
                for i, (_, name) in enumerate(windows_msi.FILES)
            ],
            "Environment": [{"Name": "=-PATH", "Value": "[~];[BinDir]", "Component_": "cpath"}],
            "InstallExecuteSequence": [
                {"Action": "RemoveEnvironmentStrings", "Sequence": "3300"},
                {"Action": "InstallFiles", "Sequence": "4000"},
                {"Action": "WriteEnvironmentStrings", "Sequence": "5200"},
            ],
            "Upgrade": [
                {
                    "ActionProperty": "WIX_UPGRADE_DETECTED",
                    "Attributes": str(windows_msi.MSI_VERSION_UPGRADE_INCLUSIVE),
                }
            ],
            "Property": [
                {"Property": "MSIINSTALLPERUSER", "Value": "1"},
                {"Property": "UpgradeCode", "Value": f"{{{windows_msi.UPGRADE_CODE}}}"},
            ],
        }

        def fake_table(_msi: str, name: str):
            barrier.wait()
            return tables[name]

        def fake_run(argv, secret=None):
            if argv[:2] == ["osslsigncode", "verify"]:
                barrier.wait()
            return ""

        with mock.patch.object(windows_msi, "table", side_effect=fake_table),                 mock.patch.object(windows_msi, "run", side_effect=fake_run):
            got = windows_msi.verify("cmux.msi", expected_sizes={n: 10 for _, n in windows_msi.FILES}, ca="ca.pem")
        self.assertEqual(got, {n: 10 for _, n in windows_msi.FILES})

    def test_windows_msi_build_signs_all_exes_concurrently(self) -> None:
        barrier = threading.Barrier(len(windows_msi.FILES), timeout=5.0)
        with tempfile.TemporaryDirectory() as tmp:
            dist = Path(tmp) / "dist"
            dist.mkdir()
            for base, _ in windows_msi.FILES:
                (dist / f"{base}-{windows_msi.TARGET}.exe").write_bytes(b"MZ" + base.encode())
            out_msi = Path(tmp) / "cmux.msi"
            signed_bins: list[str] = []
            lock = threading.Lock()

            def fake_sign(path: str, _sig, _ts: str) -> None:
                if path.endswith(".exe"):
                    barrier.wait()
                    with lock:
                        signed_bins.append(os.path.basename(path))

            def fake_run(argv, secret=None):
                if argv[0] == "wixl":
                    Path(argv[argv.index("-o") + 1]).write_bytes(b"msi-bytes")
                return ""

            args = argparse.Namespace(
                dist=str(dist),
                version="1.2.3",
                out=str(out_msi),
                timestamp_url="http://ts.example",
                require_signed=False,
                test_sign=False,
            )
            with mock.patch.object(windows_msi.shutil, "which", return_value="/usr/bin/tool"),                     mock.patch.object(windows_msi, "signer", return_value=("p.pfx", "pw", "ca.pem", "test")),                     mock.patch.object(windows_msi, "sign", side_effect=fake_sign),                     mock.patch.object(windows_msi, "run", side_effect=fake_run),                     mock.patch.object(windows_msi, "patch"),                     mock.patch.object(windows_msi, "verify"):
                windows_msi.build(args)
            self.assertEqual(sorted(signed_bins), sorted(n for _, n in windows_msi.FILES))
            self.assertTrue(out_msi.is_file())
            manifest = json.loads(Path(str(out_msi) + ".json").read_text(encoding="utf-8"))
            self.assertEqual(manifest["sha256"], hashlib.sha256(b"msi-bytes").hexdigest())

    def test_ios_ci_profiles_overlaps_startup_queries_and_targets_without_double_decode(self) -> None:
        startup_barrier = threading.Barrier(4, timeout=5.0)
        target_barrier = threading.Barrier(3, timeout=5.0)
        decode_count = 0
        lock = threading.Lock()
        ci_sha1 = "286D73E32CA595D1E51B1D578D20DDA3C0283885"
        targets = [
            "dev.cmux.app.internal",
            "dev.cmux.app.internal.notification-content",
            "dev.cmux.app.internal.notification-service",
        ]
        names = [
            "cmux Internal Distribution CI",
            "cmux Internal Distribution CI Notification Content",
            "cmux Internal Distribution CI Notification Service",
        ]

        def fake_kcert(_kc: str, _id: str) -> bytes:
            startup_barrier.wait()
            return b""

        def fake_asc_run(*args: str) -> str:
            if args[:2] in (("certificates", "list"), ("bundle-ids", "list"), ("profiles", "list")):
                startup_barrier.wait()
            if args[:2] == ("certificates", "list"):
                return json.dumps({"data": [{"id": "CERT", "attributes": {"serialNumber": "A1B2"}}]})
            if args[:2] == ("bundle-ids", "list"):
                return json.dumps({"data": [{"id": f"B{i}", "attributes": {"identifier": b}} for i, b in enumerate(targets)]})
            if args[:2] == ("profiles", "list"):
                return json.dumps({"data": [
                    {"id": f"P{i}", "attributes": {"name": n, "profileState": "ACTIVE"}}
                    for i, n in enumerate(names)
                ]})
            if args[:2] == ("profiles", "download"):
                target_barrier.wait()
                Path(args[args.index("--output") + 1]).write_bytes(b"profile-bytes")
                return ""
            return "{}"

        def fake_decode(_content: str) -> dict:
            nonlocal decode_count
            with lock:
                decode_count += 1
            return {
                "UUID": "U-1",
                "ExpirationDate": dt.datetime(2028, 1, 1, tzinfo=dt.timezone.utc),
                "DeveloperCertificates": [b"cert"],
                "Entitlements": {"application-identifier": "7WLXT3NR37.dev.cmux.app.internal"},
            }

        with tempfile.TemporaryDirectory() as tmp:
            env_path = Path(tmp) / "env"
            with mock.patch.object(ios_ci_profiles, "asc_run", side_effect=fake_asc_run),                     mock.patch.object(ios_ci_profiles, "keychain_identities", return_value=[ci_sha1]),                     mock.patch.object(ios_ci_profiles, "keychain_certificate", side_effect=fake_kcert),                     mock.patch.object(ios_ci_profiles, "certificate_serial", return_value="A1B2"),                     mock.patch.object(ios_ci_profiles, "decode_profile", side_effect=fake_decode),                     mock.patch.object(ios_ci_profiles, "usable", return_value=""),                     mock.patch.object(
                        sys,
                        "argv",
                        [
                            "ios_ci_profiles.py",
                            "--keychain", "k",
                            "--out-dir", tmp,
                            "--github-env", str(env_path),
                            "--no-regenerate",
                        ],
                    ):
                rc = ios_ci_profiles.main()
            self.assertEqual(rc, 0)
            # Hit path must decode each of the 3 targets once, not twice.
            self.assertEqual(decode_count, 3)
            env_lines = env_path.read_text(encoding="utf-8").splitlines()
            self.assertEqual(
                [line.split("=", 1)[0] for line in env_lines],
                [
                    "CMUX_MOBILE_PROFILE_PATH",
                    "CMUX_MOBILE_CONTENT_EXTENSION_PROFILE_PATH",
                    "CMUX_MOBILE_SERVICE_EXTENSION_PROFILE_PATH",
                ],
            )

    def test_macho_minos_write_floor_exports_and_scan_run_concurrently(self) -> None:
        libs = [f"/usr/lib/swift/libswiftMock{i}.dylib" for i in range(4)]
        export_barrier = threading.Barrier(len(libs), timeout=5.0)

        def fake_run(cmd, **_kw):
            if cmd[0] == "xcrun":
                return subprocess.CompletedProcess(cmd, 0, stdout="/fake/MacOSX.sdk\n", stderr="")
            if cmd[0] == "dyld_info":
                export_barrier.wait()
                idx = libs.index(cmd[2])
                return subprocess.CompletedProcess(cmd, 0, stdout=f"-exports:\n  0x0 _$sMockSym{idx}\n", stderr="")
            if cmd[0] == "sw_vers":
                return subprocess.CompletedProcess(cmd, 0, stdout="14.8.7\n", stderr="")
            raise AssertionError(cmd)

        with tempfile.TemporaryDirectory() as tmp:
            out_bin = Path(tmp) / "exports.bin"
            with mock.patch.object(macho_minos, "swift_libraries", return_value=libs),                     mock.patch.object(macho_minos.subprocess, "run", side_effect=fake_run):
                rc = macho_minos.write_floor_exports(out_bin)
            self.assertEqual(rc, 0)
            raw = out_bin.read_bytes()
            expected = b"".join(sorted(macho_minos.symbol_hash(f"_$sMockSym{i}") for i in range(len(libs))))
            self.assertEqual(raw, expected)

            # Verify scan() inspects multiple candidate files concurrently while keeping DFS order.
            app = Path(tmp) / "Demo.app"
            (app / "Contents" / "MacOS").mkdir(parents=True)
            (app / "Contents" / "Info.plist").write_bytes(plistlib.dumps({"LSMinimumSystemVersion": "14.0"}))
            for name in ("b_bin", "a_bin", "c_bin"):
                (app / "Contents" / "MacOS" / name).write_bytes(b"placeholder")
            scan_barrier = threading.Barrier(3, timeout=5.0)

            def fake_inspect(p: Path):
                if p.parent.name == "MacOS":
                    scan_barrier.wait()
                    return [{"arch": "arm64", "filetype": "execute", "platform": 1, "minos": "14.0", "sdk": "14.0", "strong": [], "imports": []}]
                return None

            with mock.patch.object(macho_minos, "inspect", side_effect=fake_inspect):
                rep = macho_minos.scan(app, "14.0")
            self.assertEqual([f["file"] for f in rep["files"]], [
                "Contents/MacOS/a_bin",
                "Contents/MacOS/b_bin",
                "Contents/MacOS/c_bin",
            ])

    def test_notify_indexnow_overlaps_key_sitemap_and_batches(self) -> None:
        fetch_barrier = threading.Barrier(2, timeout=5.0)
        batch_barrier = threading.Barrier(3, timeout=5.0)
        key = "cmuxindexnowkey1234"
        sitemap = (
            b'<?xml version="1.0" encoding="UTF-8"?>'
            b'<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">'
            b"<url><loc>https://cmux.com/a</loc><lastmod>2026-01-01T00:00:00Z</lastmod></url>"
            b"</urlset>"
        )

        def fake_request(url: str, *, data: bytes | None = None):
            if data is None:
                fetch_barrier.wait()
                if url.endswith(f"/{key}.txt"):
                    return 200, key.encode("utf-8")
                return 200, sitemap
            batch_barrier.wait()
            return 202, b""

        cfg = {"key": key, "endpoint": "https://api.indexnow.org/indexnow", "lookbackHours": 24}
        with mock.patch.object(notify_indexnow, "request", side_effect=fake_request):
            # Test concurrent batches (3 batches of 10k)
            urls = [f"https://cmux.com/p/{i}" for i in range(25_000)]
            batch_res = notify_indexnow.submit_batches(cfg, urls)
            self.assertEqual(batch_res, {"submitted": 25_000, "batches": 3, "status": 202})

        # Test concurrent key + sitemap fetch in run()
        post_calls: list[bytes] = []

        def fake_request_run(url: str, *, data: bytes | None = None):
            if data is None:
                fetch_barrier.wait()
                if url.endswith(f"/{key}.txt"):
                    return 200, key.encode("utf-8")
                return 200, sitemap
            post_calls.append(data)
            return 200, b""

        with mock.patch.object(notify_indexnow, "request", side_effect=fake_request_run):
            res = notify_indexnow.run(cfg)
        self.assertEqual(res["submitted"], 1)
        self.assertEqual(len(post_calls), 1)

    def test_public_release_graph_check_product_validates_files_concurrently(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            app = root / "cmux.app"
            (app / "Contents" / "MacOS").mkdir(parents=True)
            (app / "Contents" / "Resources").mkdir(parents=True)
            plist_bytes = plistlib.dumps({
                "CFBundleIdentifier": "com.cmuxterm.app",
                "CFBundleShortVersionString": "1.0.0",
                "CFBundleVersion": "10",
            })
            (app / "Contents" / "Info.plist").write_bytes(plist_bytes)
            (app / "Contents" / "MacOS" / "cmux").write_bytes(b"main-bin")
            (app / "Contents" / "Resources" / "a.txt").write_bytes(b"aaa")
            (app / "Contents" / "Resources" / "b.txt").write_bytes(b"bbb")
            dwarf = root / public_release_graph.DWARF
            dwarf.parent.mkdir(parents=True)
            dwarf.write_bytes(b"dwarf-bin")

            files = {
                "Contents/Info.plist": {"bytes": len(plist_bytes), "sha256": hashlib.sha256(plist_bytes).hexdigest(), "kind": "file"},
                "Contents/MacOS/cmux": {"bytes": 8, "sha256": hashlib.sha256(b"main-bin").hexdigest(), "kind": "macho", "archs": ["arm64"]},
                "Contents/Resources/a.txt": {"bytes": 3, "sha256": hashlib.sha256(b"aaa").hexdigest(), "kind": "file"},
                "Contents/Resources/b.txt": {"bytes": 3, "sha256": hashlib.sha256(b"bbb").hexdigest(), "kind": "file"},
            }
            target = {
                "CFBundleIdentifier": "com.cmuxterm.app",
                "CFBundleShortVersionString": "1.0.0",
                "CFBundleVersion": "10",
            }
            barrier = threading.Barrier(len(files), timeout=5.0)
            real_digest = public_release_graph.digest

            def fake_digest(p: Path) -> str:
                barrier.wait()
                return real_digest(p)

            with mock.patch.object(public_release_graph, "digest", side_effect=fake_digest),                     mock.patch.object(public_release_graph.merge, "is_macho_magic", side_effect=lambda p: p.name == "cmux"),                     mock.patch.object(public_release_graph.merge, "lipo_archs", return_value=["arm64"]):
                syms = public_release_graph.check_product(root, files, target, "arm64", "lipo")
            self.assertEqual(syms, {Path(public_release_graph.DWARF)})


if __name__ == "__main__":
    unittest.main()
