#!/usr/bin/env python3
"""The iPhone Use driver runner shows on a phone as "iPhone Use" with the cmux icon, not as a generic test runner.

Covers cmux-next-ios/PhoneDriverRunner/scripts/brand_runner.py (copies the host app's compiled icon and sets the
display name on the generated XCTRunner app), and that build.sh runs it before sign.py and project.yml compiles
the icon into the host app. Bundle ids must not change: the Mac's XCTest driver and installed phones rely on them.
"""
import os
import plistlib
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
RUNNER_DIR = ROOT / "cmux-next-ios/PhoneDriverRunner"
SCRIPT = RUNNER_DIR / "scripts/brand_runner.py"
BUILD_SH = RUNNER_DIR / "scripts/build.sh"
PROJECT_YML = RUNNER_DIR / "project.yml"
ICON_JSON = RUNNER_DIR / "AppIcon.icon/icon.json"

HOST_ICONS = {
    "CFBundleIcons": {"CFBundlePrimaryIcon": {"CFBundleIconFiles": ["AppIcon60x60"], "CFBundleIconName": "AppIcon"}},
    "CFBundleIcons~ipad": {"CFBundlePrimaryIcon": {"CFBundleIconFiles": ["AppIcon60x60", "AppIcon76x76"], "CFBundleIconName": "AppIcon"}},
}


def write_plist(path, data, fmt=plistlib.FMT_XML):
    with open(path, "wb") as f:
        plistlib.dump(data, f, fmt=fmt)


def read_plist(path):
    with open(path, "rb") as f:
        return plistlib.load(f)


class BrandRunnerTests(unittest.TestCase):
    def make_products(self, root, host_icons=True):
        platform = Path(root) / "Debug-iphoneos"
        host = platform / "CmuxPhoneDriver.app"
        runner = platform / "CmuxPhoneDriverRunner-Runner.app"
        host.mkdir(parents=True)
        runner.mkdir(parents=True)
        info = {"CFBundleIdentifier": "dev.cmux.phonedriver", "CFBundleDisplayName": "cmux iPhone Use"}
        if host_icons:
            info.update(HOST_ICONS)
            (host / "Assets.car").write_bytes(b"car")
            (host / "AppIcon60x60@2x.png").write_bytes(b"png60")
            (host / "AppIcon76x76@2x~ipad.png").write_bytes(b"png76")
        write_plist(host / "Info.plist", info)
        write_plist(runner / "Info.plist", {
            "CFBundleIdentifier": "dev.cmux.phonedriver.runner.xctrunner",
            "CFBundleName": "CmuxPhoneDriverRunner-Runner",
            "CFBundleExecutable": "CmuxPhoneDriverRunner-Runner",
        }, fmt=plistlib.FMT_BINARY)
        return host, runner

    def run_script(self, products, *extra):
        return subprocess.run([sys.executable, "-I", str(SCRIPT), "--products", str(products), *extra],
                              capture_output=True, text=True)

    def test_runner_gets_host_icon_and_name_and_keeps_its_bundle_id(self):
        with tempfile.TemporaryDirectory() as tmp:
            host, runner = self.make_products(tmp)
            for _ in range(2):  # build.sh may run on products it branded before
                result = self.run_script(tmp)
                self.assertEqual(result.returncode, 0, result.stderr)
            info = read_plist(runner / "Info.plist")
            self.assertEqual(info["CFBundleDisplayName"], "iPhone Use")
            self.assertEqual(info["CFBundleIdentifier"], "dev.cmux.phonedriver.runner.xctrunner")
            self.assertEqual(info["CFBundleExecutable"], "CmuxPhoneDriverRunner-Runner")
            for key, value in HOST_ICONS.items():
                self.assertEqual(info[key], value)
            for name in ("Assets.car", "AppIcon60x60@2x.png", "AppIcon76x76@2x~ipad.png"):
                self.assertEqual((runner / name).read_bytes(), (host / name).read_bytes())
            self.assertEqual(read_plist(host / "Info.plist")["CFBundleIdentifier"], "dev.cmux.phonedriver")

    def test_host_without_compiled_icon_fails_instead_of_shipping_a_generic_runner(self):
        with tempfile.TemporaryDirectory() as tmp:
            _, runner = self.make_products(tmp, host_icons=False)
            result = self.run_script(tmp)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("no app icon", result.stderr)
            self.assertNotIn("CFBundleDisplayName", read_plist(runner / "Info.plist"))

    def test_products_without_a_runner_fail(self):
        with tempfile.TemporaryDirectory() as tmp:
            self.assertNotEqual(self.run_script(tmp).returncode, 0)

    def test_build_brands_before_signing_and_project_compiles_the_icon(self):
        build = BUILD_SH.read_text()
        self.assertIn("brand_runner.py", build)
        self.assertLess(build.index("scripts/brand_runner.py"), build.index("scripts/sign.py"))
        project = PROJECT_YML.read_text()
        self.assertIn("path: AppIcon.icon", project)
        self.assertIn("ASSETCATALOG_COMPILER_APPICON_NAME: AppIcon", project)
        self.assertIn("INFOPLIST_KEY_CFBundleDisplayName: cmux iPhone Use", project)
        # The Mac's XCTest driver and phones that have it installed know these ids.
        self.assertIn("PRODUCT_BUNDLE_IDENTIFIER: dev.cmux.phonedriver\n", project)
        self.assertIn("PRODUCT_BUNDLE_IDENTIFIER: dev.cmux.phonedriver.runner\n", project)
        self.assertTrue(ICON_JSON.is_file())
        for asset in ("chevron.png", "phone.svg", "touch.svg"):
            self.assertTrue((ICON_JSON.parent / "Assets" / asset).is_file(), asset)


if __name__ == "__main__":
    unittest.main()
