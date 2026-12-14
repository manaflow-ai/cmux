#!/usr/bin/env python3
"""Unit tests for scripts/cmux-next/component-hash-manifest.py."""
from __future__ import annotations

import importlib.util
import json
import os
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent.parent / "component-hash-manifest.py"
SPEC = importlib.util.spec_from_file_location("component_hash_manifest", SCRIPT)
assert SPEC and SPEC.loader
MOD = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MOD)


def make_fake_app(root: Path, *, build: str = "1001") -> Path:
    app = root / "cmux NIGHTLY.app"
    files = {
        "Contents/MacOS/cmux": b"macho-launcher-v1",
        "Contents/Frameworks/CmuxNextApp.framework/Versions/A/CmuxNextApp": b"swift-framework-v1",
        "Contents/Frameworks/libcmux_app_ffi.dylib": b"rust-ffi-v1",
        "Contents/Resources/Assets.car": b"assets-v1",
        "Contents/Resources/bin/cmux": b"acpmux-multicall-v1",
        "Contents/Resources/bin/ghostty": b"ghostty-v1",
        "Contents/Resources/bin/daemon-capabilities.json": b'{"schema":1}\n',
        "Contents/Resources/CmuxNext_CmuxNextDesign.bundle/Contents/Resources/tokens.json": b'{"ok":true}\n',
        "Contents/Resources/CmuxNext_CmuxNextPages.bundle/Contents/Resources/pages/index.html": b"<html>pages-v1</html>",
        "Contents/Resources/CmuxNext_CmuxNextPages.bundle/Contents/Resources/pages/web-abi.json": b'{"abi":5}\n',
        "Contents/Resources/CmuxNext_CmuxNextAgentPane.bundle/Contents/Resources/agent-pane/index.html": b"<html>pane-v1</html>",
        "Contents/Resources/CmuxNext_CmuxNextAgentActivity.bundle/Contents/Resources/agent-activity/index.html": b"<html>activity-v1</html>",
        "Contents/Resources/markdown-viewer/webviews-app/index.html": b"<html>viewer-v1</html>",
        "Contents/_CodeSignature/CodeResources": b"sig-v1",
    }
    for rel, content in files.items():
        path = app / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(content)

    # Symlinks mimicking real cmux NIGHTLY.app layout.
    os.symlink("cmux", app / "Contents/Resources/bin/acpmux")
    os.symlink("cmux", app / "Contents/Resources/bin/cmux-tui")
    os.symlink("cmux", app / "Contents/Resources/bin/cmux-cloud-v2-bridge")
    os.symlink("A", app / "Contents/Frameworks/CmuxNextApp.framework/Versions/Current")

    with open(app / "Contents/Info.plist", "wb") as fh:
        plistlib.dump({"CFBundleVersion": build, "CFBundleShortVersionString": "0.99.0"}, fh)
    return app


class ComponentHashManifestTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="cmux-manifest-test-"))

    def tearDown(self) -> None:
        shutil.rmtree(self.tmp, ignore_errors=True)

    def test_unchanged_ignores_info_plist_and_code_signature(self) -> None:
        app_a = make_fake_app(self.tmp / "a", build="1001")
        app_b = make_fake_app(self.tmp / "b", build="1002")
        (app_b / "Contents/_CodeSignature/CodeResources").write_bytes(b"sig-v2-different")
        (app_b / "Contents/Resources/bin/cmux-tui.version").write_text("commit=deadbeef\n", encoding="utf-8")

        m_a = MOD.generate_manifest(app_a)
        m_b = MOD.generate_manifest(app_b)
        self.assertEqual(m_a["build"], "1001")
        self.assertEqual(m_b["build"], "1002")
        diff = MOD.classify_manifests(m_a, m_b)
        self.assertEqual(diff["kind"], "unchanged")
        self.assertFalse(diff["requires_app_restart"])

    def test_webviews_only_classification(self) -> None:
        app_a = make_fake_app(self.tmp / "a", build="1001")
        app_b = make_fake_app(self.tmp / "b", build="1002")
        (app_b / "Contents/Resources/CmuxNext_CmuxNextPages.bundle/Contents/Resources/pages/index.html").write_bytes(
            b"<html>pages-v2</html>"
        )
        diff = MOD.classify_manifests(MOD.generate_manifest(app_a), MOD.generate_manifest(app_b))
        self.assertEqual(diff["kind"], "webviews_only")
        self.assertFalse(diff["requires_app_restart"])
        self.assertTrue(diff["can_hot_swap_webviews"])
        self.assertFalse(diff["native_changed"])
        self.assertTrue(diff["webviews_changed"])
        self.assertFalse(diff["daemon_changed"])

    def test_daemon_only_classification(self) -> None:
        app_a = make_fake_app(self.tmp / "a", build="1001")
        app_b = make_fake_app(self.tmp / "b", build="1002")
        (app_b / "Contents/Resources/bin/cmux").write_bytes(b"acpmux-multicall-v2")
        diff = MOD.classify_manifests(MOD.generate_manifest(app_a), MOD.generate_manifest(app_b))
        self.assertEqual(diff["kind"], "daemon_only")
        self.assertFalse(diff["requires_app_restart"])
        self.assertFalse(diff["can_hot_swap_webviews"])
        self.assertFalse(diff["native_changed"])
        self.assertFalse(diff["webviews_changed"])
        self.assertTrue(diff["daemon_changed"])

    def test_webviews_and_daemon_classification(self) -> None:
        app_a = make_fake_app(self.tmp / "a", build="1001")
        app_b = make_fake_app(self.tmp / "b", build="1002")
        (app_b / "Contents/Resources/bin/cmux").write_bytes(b"acpmux-multicall-v2")
        (app_b / "Contents/Resources/markdown-viewer/webviews-app/index.html").write_bytes(b"<html>viewer-v2</html>")
        diff = MOD.classify_manifests(MOD.generate_manifest(app_a), MOD.generate_manifest(app_b))
        self.assertEqual(diff["kind"], "webviews_and_daemon")
        self.assertFalse(diff["requires_app_restart"])
        self.assertTrue(diff["can_hot_swap_webviews"])

    def test_native_changes_force_full_restart(self) -> None:
        app_a = make_fake_app(self.tmp / "a", build="1001")
        for mutated_rel in (
            "Contents/MacOS/cmux",
            "Contents/Frameworks/CmuxNextApp.framework/Versions/A/CmuxNextApp",
            "Contents/Frameworks/libcmux_app_ffi.dylib",
            "Contents/Resources/bin/ghostty",
            "Contents/Resources/Assets.car",
            "Contents/Resources/CmuxNext_CmuxNextDesign.bundle/Contents/Resources/tokens.json",
        ):
            sub_dir = self.tmp / f"mut-{mutated_rel.replace('/', '_')}"
            app_b = make_fake_app(sub_dir, build="1002")
            (app_b / mutated_rel).write_bytes(b"changed-native-bytes")
            diff = MOD.classify_manifests(MOD.generate_manifest(app_a), MOD.generate_manifest(app_b))
            self.assertEqual(diff["kind"], "full_restart_required", f"expected full restart for {mutated_rel}")
            self.assertTrue(diff["requires_app_restart"])

    def test_fail_closed_on_unverified_or_malformed(self) -> None:
        app_a = make_fake_app(self.tmp / "a")
        m_a = MOD.generate_manifest(app_a)
        unverified = MOD.classify_manifests(m_a, m_a, signature_verified=False)
        self.assertEqual(unverified["kind"], "full_restart_required")
        self.assertIn("signature", unverified["reason"])

        missing = MOD.classify_manifests(m_a, None)
        self.assertEqual(missing["kind"], "full_restart_required")

        bad_schema = dict(m_a, schema=99)
        self.assertEqual(MOD.classify_manifests(m_a, bad_schema)["kind"], "full_restart_required")

        bad_hex = dict(m_a, native_app_sha256="not-a-sha")
        self.assertEqual(MOD.classify_manifests(m_a, bad_hex)["kind"], "full_restart_required")

    def test_refuses_symlinks_in_webviews_and_acpmux_escape(self) -> None:
        app_web = make_fake_app(self.tmp / "sym-web")
        os.symlink("/etc/hosts", app_web / "Contents/Resources/markdown-viewer/webviews-app/escape.html")
        with self.assertRaises(MOD.ManifestError):
            MOD.generate_manifest(app_web)

        app_bin = make_fake_app(self.tmp / "sym-bin")
        (app_bin / "Contents/Resources/bin/acpmux").unlink()
        os.symlink("/bin/sh", app_bin / "Contents/Resources/bin/acpmux")
        with self.assertRaises(MOD.ManifestError):
            MOD.generate_manifest(app_bin)

    def test_cli_generate_and_classify_roundtrip(self) -> None:
        app_a = make_fake_app(self.tmp / "cli-a", build="2001")
        app_b = make_fake_app(self.tmp / "cli-b", build="2002")
        (app_b / "Contents/Resources/CmuxNext_CmuxNextAgentPane.bundle/Contents/Resources/agent-pane/index.html").write_bytes(
            b"<html>pane-v2</html>"
        )
        out_a = self.tmp / "a.json"
        subprocess.run(
            [sys.executable, str(SCRIPT), "generate", "--app", str(app_a), "--output", str(out_a), "--commit", "abcdef1234"],
            check=True,
        )
        proc = subprocess.run(
            [sys.executable, str(SCRIPT), "classify", "--installed", str(out_a), "--incoming", str(app_b), "--json"],
            check=True,
            capture_output=True,
            text=True,
        )
        parsed = json.loads(proc.stdout)
        self.assertEqual(parsed["kind"], "webviews_only")


if __name__ == "__main__":
    unittest.main()
