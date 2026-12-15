#!/usr/bin/env python3
"""The cmux app icon's wiring, checked without Xcode.

AppIcon.icon (Icon Composer) is the icon the Mac and iPhone apps both ship. The Mac's Release build
uses it as the app icon; the nightly's app icon is AppIcon-Nightly, and cmux NEXT Stable is the
nightly's build relabeled (scripts/ci/stable-next-identity.sh sets CFBundleIconName AppIcon), so the
nightly must also carry AppIcon in its Assets.car as an alternate app icon. Without it macOS 26 draws
Stable's flat AppIcon.icns shrunk inside a gray frame.

cmux-next-ios/scripts/app-icon/export-app-icon.sh check does the compile-level checks on a Mac.
"""
from __future__ import annotations

import json
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
ICON = ROOT / "AppIcon.icon"
APPICONSET = ROOT / "Assets.xcassets/AppIcon.appiconset"
PBXPROJ = ROOT / "cmux.xcodeproj/project.pbxproj"
ARTWORK = ROOT / "design/cmux-icon-chevron.png"
SVG = ROOT / "design/cmux-icon-chevron.svg"
IOS_PROJECT = ROOT / "cmux-next-ios/project.yml"
LAUNCH_MARK = ROOT / "cmux-next-ios/scripts/generate-launch-mark.swift"
PROMO = ROOT / "cmux-next-ios/scripts/make_subscription_promo.py"
EXPORT = ROOT / "cmux-next-ios/scripts/app-icon/export-app-icon.sh"
STABLE_IDENTITY = ROOT / "scripts/ci/stable-next-identity.sh"


class AppIconWiringTests(unittest.TestCase):
    def test_icon_layers_exist_and_chevron_is_glass(self) -> None:
        doc = json.loads((ICON / "icon.json").read_text())
        groups = {group["name"]: group for group in doc["groups"]}
        self.assertEqual(set(groups), {"Chevron", "Glow"})
        for group in groups.values():
            for layer in group["layers"]:
                self.assertTrue((ICON / "Assets" / layer["image-name"]).is_file(), layer["image-name"])
        self.assertTrue(all(layer["glass"] for layer in groups["Chevron"]["layers"]))
        self.assertFalse(any(layer["glass"] for layer in groups["Glow"]["layers"]))
        referenced = {layer["image-name"] for group in doc["groups"] for layer in group["layers"]}
        self.assertEqual({path.name for path in (ICON / "Assets").iterdir()}, referenced,
                         "AppIcon.icon/Assets holds a file no layer uses")

    def test_mac_configurations_carry_appicon_as_alternate(self) -> None:
        text = PBXPROJ.read_text()
        configs = re.findall(r"buildSettings = \{(.*?)\n\t\t\t\};", text, re.S)
        with_icon = [body for body in configs if "ASSETCATALOG_COMPILER_APPICON_NAME" in body]
        self.assertGreaterEqual(len(with_icon), 2, "expected the app target's Debug and Release settings")
        for body in with_icon:
            self.assertRegex(body, r"ASSETCATALOG_COMPILER_ALTERNATE_APPICON_NAMES = AppIcon;")

    def test_stable_identity_names_appicon(self) -> None:
        self.assertIn('STABLE_ICON="AppIcon"', STABLE_IDENTITY.read_text())

    def test_mac_appiconset_has_no_unassigned_children(self) -> None:
        # A macOS icon set cannot hold appearance variants: actool warns about each one, unassigned.
        images = json.loads((APPICONSET / "Contents.json").read_text())["images"]
        self.assertFalse([image["filename"] for image in images if image.get("appearances")])
        named = {image["filename"] for image in images}
        on_disk = {path.name for path in APPICONSET.glob("*.png")}
        self.assertEqual(named, on_disk)

    def test_iphone_app_ships_the_shared_icon(self) -> None:
        self.assertRegex(IOS_PROJECT.read_text(), r"- path: \.\./AppIcon\.icon\n\s+buildPhase: resources")
        self.assertFalse((ROOT / "cmux-next-ios/AppIcon.icon").exists())

    def test_artwork_readers_point_at_the_flat_artwork(self) -> None:
        self.assertTrue(ARTWORK.is_file())
        self.assertIn('"../design/cmux-icon-chevron.png"', LAUNCH_MARK.read_text())
        self.assertIn('REPO / "design" / "cmux-icon-chevron.png"', PROMO.read_text())
        self.assertIn('shared="$repo/design/cmux-icon-chevron.png"', EXPORT.read_text())

    def test_vector_matches_the_artwork_canvas(self) -> None:
        svg = SVG.read_text()
        self.assertIn('viewBox="0 0 639 818"', svg)
        self.assertEqual(svg.count("<stop "), 17)


if __name__ == "__main__":
    unittest.main()
