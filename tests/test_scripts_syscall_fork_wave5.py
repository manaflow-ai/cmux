#!/usr/bin/env python3
"""Regression, bash-3.2 syntax, and functional guards for Perf Wave 5."""

from __future__ import annotations

import os
import plistlib
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

WAVE5_SCRIPTS = (
    "scripts/verify-app-bundle-channel-metadata.sh",
    "scripts/verify-diff-sidecar-artifact.sh",
    "scripts/cmux-next/publish-cef-r2.sh",
    "scripts/cmux-next/nightly-app-ffi-tip-pin.sh",
    "scripts/cmux-next/cloud-dev-stack.sh",
    "scripts/nightly/restore-published-web-bundles.sh",
)


class ScriptsSyscallForkWave5Tests(unittest.TestCase):
    def test_wave5_scripts_pass_bash_syntax_and_have_no_here_strings(self) -> None:
        for rel in WAVE5_SCRIPTS:
            with self.subTest(script=rel):
                path = ROOT / rel
                res = subprocess.run(["bash", "-n", str(path)], capture_output=True, text=True)
                self.assertEqual(res.returncode, 0, res.stderr)
                text = path.read_text(encoding="utf-8")
                self.assertNotIn("<<<", text, f"{rel} introduced a bash here-string")

    def test_wave5_scripts_eliminate_redundant_forks_and_double_reads(self) -> None:
        meta_code = "\n".join(l for l in (ROOT / "scripts/verify-app-bundle-channel-metadata.sh").read_text(encoding="utf-8").splitlines() if not l.lstrip().startswith("#"))
        self.assertNotIn("/usr/libexec/PlistBuddy", meta_code)

        sidecar = (ROOT / "scripts/verify-diff-sidecar-artifact.sh").read_text(encoding="utf-8")
        self.assertEqual(sidecar.count('otool -arch "$arch" -l "$BINARY"'), 1)

        cef_r2 = (ROOT / "scripts/cmux-next/publish-cef-r2.sh").read_text(encoding="utf-8")
        self.assertNotIn('shasum -a 256 "$path"', cef_r2)

        cloud = (ROOT / "scripts/cmux-next/cloud-dev-stack.sh").read_text(encoding="utf-8")
        self.assertNotIn('"${SSH[@]}" true', cloud)

        rwb = (ROOT / "scripts/nightly/restore-published-web-bundles.sh").read_text(encoding="utf-8")
        self.assertGreaterEqual(rwb.count("cp -cR"), 2)

    def test_verify_app_bundle_channel_metadata_checks_all_fields_in_one_pass(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            app = Path(td) / "cmux NEXT.app"
            (app / "Contents" / "Resources").mkdir(parents=True)
            (app / "Contents" / "Resources" / "AppIcon-Nightly.icns").write_bytes(b"icnsdata")
            plist_path = app / "Contents" / "Info.plist"
            good = {
                "CFBundleName": "cmux NEXT",
                "CFBundleDisplayName": "cmux NEXT",
                "CFBundleIdentifier": "com.cmuxterm.app.nightly.cmux-next",
                "CrProductDirName": "com.cmuxterm.app.nightly.cmux-next/Chromium",
                "CFBundleIconFile": "AppIcon-Nightly",
                "CFBundleIconName": "AppIcon-Nightly",
            }
            with open(plist_path, "wb") as f:
                plistlib.dump(good, f)

            res = subprocess.run(
                ["bash", str(ROOT / "scripts/verify-app-bundle-channel-metadata.sh"), str(app), "next"],
                capture_output=True,
                text=True,
            )
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertIn("verified next app bundle metadata", res.stdout)

            bad = dict(good)
            bad["CFBundleIdentifier"] = "com.cmuxterm.app.wrong"
            with open(plist_path, "wb") as f:
                plistlib.dump(bad, f)
            res_bad = subprocess.run(
                ["bash", str(ROOT / "scripts/verify-app-bundle-channel-metadata.sh"), str(app), "next"],
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(res_bad.returncode, 0)
            self.assertIn("CFBundleIdentifier expected", res_bad.stderr)

    def test_restore_published_web_bundles_local_cache_hit(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            td = Path(td)
            key = "a" * 64
            cache_root = td / "cache"
            entry = cache_root / key
            for sub in (
                "Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/Resources/agent-pane",
                "Packages/macOS/CmuxNext/Sources/CmuxNextPages/Resources/pages",
                "Packages/macOS/CmuxNext/Sources/CmuxNextAgentActivity/Resources/agent-activity",
                "Resources/markdown-viewer/webviews-app",
                "Native/OptChat/optchat-chief/inspector",
            ):
                (entry / sub).mkdir(parents=True)
            (entry / "Native/OptChat/optchat-chief/inspector/index.html").write_text("<html/>", encoding="utf-8")
            out = td / "out"
            gh_out = td / "gh_out"
            env = {**os.environ, "CMUX_WEB_BUNDLE_CACHE_DIR": str(cache_root), "GITHUB_OUTPUT": str(gh_out)}
            res = subprocess.run(
                ["bash", str(ROOT / "scripts/nightly/restore-published-web-bundles.sh"), key, str(out)],
                env=env,
                capture_output=True,
                text=True,
            )
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertIn("hit=true", gh_out.read_text(encoding="utf-8"))
            self.assertTrue((out / "Native/OptChat/optchat-chief/inspector/index.html").is_file())


if __name__ == "__main__":
    unittest.main()
