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

import hashlib
import json
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
ICON = ROOT / "AppIcon.icon"
BADGED = ("AppIcon-Debug", "AppIcon-Nightly", "AppIcon-RC")
APPICONSET = ROOT / "Assets.xcassets/AppIcon.appiconset"
PBXPROJ = ROOT / "cmux.xcodeproj/project.pbxproj"
ARTWORK = ROOT / "design/cmux-icon-chevron.png"
SVG = ROOT / "design/cmux-icon-chevron.svg"
IOS_PROJECT = ROOT / "cmux-next-ios/project.yml"
LAUNCH_MARK = ROOT / "cmux-next-ios/scripts/generate-launch-mark.swift"
PROMO = ROOT / "cmux-next-ios/scripts/make_subscription_promo.py"
EXPORT = ROOT / "cmux-next-ios/scripts/app-icon/export-app-icon.sh"
STABLE_IDENTITY = ROOT / "scripts/ci/stable-next-identity.sh"
PINNED = ROOT / "cmux-next-ios/AppIcons"
SETTINGS = ROOT / "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileSettings"
CHOICE = SETTINGS / "AppIconChoice.swift"
PREVIEWS = SETTINGS / "Resources/AppIconPreviews.xcassets"


def layer_images(layer: dict) -> list[str]:
    if "image-name" in layer:
        return [layer["image-name"]]
    return [spec["value"] for spec in layer["image-name-specializations"]]


class AppIconWiringTests(unittest.TestCase):
    def test_mac_dock_overrides_are_available_in_every_build(self) -> None:
        # NSImage(named:) must work independently of which app icon actool picked.
        catalog = ROOT / "Assets.xcassets"
        for badge in BADGED:
            image_set = catalog / (badge.replace("-", "") + ".imageset")
            image = json.loads((image_set / "Contents.json").read_text())["images"][0]
            self.assertEqual((image_set / image["filename"]).read_bytes(),
                             (catalog / f"{badge}.appiconset/512.png").read_bytes(), badge)
        self.assertEqual((catalog / "AppIconLight.imageset/AppIconLight.png").read_bytes(),
                         (APPICONSET / "512@2x.png").read_bytes())

    def test_mac_picker_includes_every_iphone_composer_style(self) -> None:
        # The Mac also keeps the original release channel artwork after the shared choices.
        source = json.loads((ROOT / "schemas/settings/source/appearance.json").read_text())
        choices = next(row["choices"] for group in source["lists"] for row in group["rows"]
                       if row["key"] == "app.appIcon")
        phone = re.findall(r'^\s+case (\w+) = "(AppIcon[^"]*)"', CHOICE.read_text(), re.M)
        self.assertEqual([c["value"] for c in choices],
                         [key for key, _ in phone] + ["stable", "debug", "nightly", "rc"])
        unique = set()
        for key, name in phone[1:]:
            suffix = name.removeprefix("AppIcon-")
            asset = "AppIcon" + ("Composer" if key in ("light", "dark") else "") + suffix
            folder = ROOT / "Assets.xcassets" / f"{asset}.imageset"
            image, = json.loads((folder / "Contents.json").read_text())["images"]
            dock = (folder / image["filename"]).read_bytes()
            self.assertEqual(image["idiom"], "universal")
            self.assertEqual(int.from_bytes(dock[16:20], "big"), 512, asset)
            digest = hashlib.sha256(dock).digest()
            self.assertNotIn(digest, unique, asset)
            unique.add(digest)
            slug = re.sub(r"([A-Z])", r"-\1", key).lower()
            preview = ROOT / "webviews/src/pages/settings/assets" / f"app-icon-{slug}.png"
            self.assertEqual(int.from_bytes(preview.read_bytes()[16:20], "big"), 128, asset)

    def test_icon_layers_exist_and_chevron_is_glass(self) -> None:
        doc = json.loads((ICON / "icon.json").read_text())
        groups = {group["name"]: group for group in doc["groups"]}
        self.assertEqual(set(groups), {"Chevron", "Glow"})
        for group in groups.values():
            for layer in group["layers"]:
                for name in layer_images(layer):
                    self.assertTrue((ICON / "Assets" / name).is_file(), name)
        self.assertTrue(all(layer["glass"] for layer in groups["Chevron"]["layers"]))
        self.assertFalse(any(layer["glass"] for layer in groups["Glow"]["layers"]))
        referenced = {name for group in doc["groups"] for layer in group["layers"] for name in layer_images(layer)}
        self.assertEqual({path.name for path in (ICON / "Assets").iterdir()}, referenced,
                         "AppIcon.icon/Assets holds a file no layer uses")

    def test_tinted_and_clear_keep_the_gradient_and_glow(self) -> None:
        # Tinted and clear draw each layer's luminance; chevron.png's gradient spans too little of it,
        # so both layers name a tinted image (export-app-icon.sh tinted_layers) and neither is hidden.
        # An image specialization only takes effect when the layer has no plain "image-name".
        doc = json.loads((ICON / "icon.json").read_text())
        for group in doc["groups"]:
            for layer in group["layers"]:
                self.assertNotIn("image-name", layer, layer["name"])
                self.assertNotIn("hidden-specializations", layer, layer["name"])
                specs = layer["image-name-specializations"]
                self.assertNotIn("appearance", specs[0])
                tinted = [s["value"] for s in specs if s.get("appearance") == "tinted"]
                self.assertEqual(tinted, [specs[0]["value"].replace(".png", "-tinted.png")], layer["name"])

    def test_mac_configurations_carry_appicon_as_alternate(self) -> None:
        text = PBXPROJ.read_text()
        configs = re.findall(r"buildSettings = \{(.*?)\n\t\t\t\};", text, re.S)
        with_icon = [body for body in configs if "ASSETCATALOG_COMPILER_APPICON_NAME" in body]
        self.assertGreaterEqual(len(with_icon), 2, "expected the app target's Debug and Release settings")
        for body in with_icon:
            self.assertRegex(body, r"ASSETCATALOG_COMPILER_ALTERNATE_APPICON_NAMES = AppIcon;")

    def test_every_icon_is_compiled_into_the_mac_app(self) -> None:
        # A .icon only reaches Assets.car from the Resources phase; a group entry alone is not compiled.
        text = PBXPROJ.read_text()
        phase = re.search(r"isa = PBXResourcesBuildPhase;.*?files = \((.*?)\);", text, re.S)
        self.assertIsNotNone(phase)
        for name in ("AppIcon", *BADGED):
            ref = re.search(rf"(\w+) /\* {re.escape(name)}\.icon \*/ = {{isa = PBXFileReference; "
                            rf"lastKnownFileType = wrapper\.icon;", text)
            self.assertIsNotNone(ref, f"{name}.icon has no wrapper.icon file reference")
            build = re.search(rf"(\w+) /\* {re.escape(name)}\.icon in Resources \*/ = "
                              rf"{{isa = PBXBuildFile; fileRef = {ref.group(1)} ", text)
            self.assertIsNotNone(build, f"{name}.icon has no build file")
            self.assertIn(build.group(1), phase.group(1), f"{name}.icon is not in the Resources phase")

    def test_badged_icons_are_the_icon_plus_a_flat_badge(self) -> None:
        base = json.loads((ICON / "icon.json").read_text())
        for name in BADGED:
            bundle = ROOT / f"{name}.icon"
            doc = json.loads((bundle / "icon.json").read_text())
            self.assertEqual(doc["groups"][0]["name"], "Badge", name)
            self.assertFalse(doc["groups"][0]["layers"][0]["glass"], name)
            self.assertEqual(doc["groups"][1:], base["groups"], f"{name}.icon's other groups differ from AppIcon.icon")
            for layer in ("chevron.png", "glow.png", "chevron-tinted.png", "glow-tinted.png"):
                self.assertEqual((bundle / "Assets" / layer).read_bytes(), (ICON / "Assets" / layer).read_bytes())
            self.assertTrue((bundle / "Assets/badge.png").is_file())
            # The flat icon set of the same name stays: macOS before 26 and the .icns come from it.
            self.assertTrue((ROOT / f"Assets.xcassets/{name}.appiconset/512@2x.png").is_file())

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

    def test_iphone_alternate_icons_match_the_picker(self) -> None:
        # Settings > App Icon (AppIconChoice.swift) offers each alternate project.yml compiles, in its order.
        project = IOS_PROJECT.read_text()
        names = re.search(r"ASSETCATALOG_COMPILER_ALTERNATE_APPICON_NAMES: (.+)", project).group(1).split()
        cases = re.findall(r'^\s+case \w+ = "(AppIcon[^"]*)"', CHOICE.read_text(), re.M)
        self.assertEqual(cases[0], "AppIcon", "Automatic is the primary icon")
        self.assertEqual(cases[1:], names)
        for name in names:
            self.assertTrue((PINNED / f"{name}.icon/icon.json").is_file(), f"AppIcons/{name}.icon is missing")
            self.assertRegex(project, rf"- path: AppIcons/{re.escape(name)}\.icon\n\s+buildPhase: resources",
                             f"{name}.icon is not in the app's resources")
        for name in ["AppIcon", *names]:
            preview = PREVIEWS / f"AppIconPreview-{name}.imageset"
            self.assertTrue((preview / "light.png").is_file() and (preview / "dark.png").is_file(), name)

    def test_pinned_icons_hold_one_look_in_every_appearance(self) -> None:
        base = json.loads((ICON / "icon.json").read_text())
        for name, specular in (("AppIcon-Light", True), ("AppIcon-Dark", False)):
            doc = json.loads((PINNED / f"{name}.icon/icon.json").read_text())
            fills = doc["fill-specializations"]
            self.assertNotIn("fill", doc, name)
            self.assertEqual({f.get("appearance") for f in fills}, {None, "dark"}, name)
            self.assertEqual(fills[0]["value"], fills[1]["value"], f"{name}'s dark fill differs from its light one")
            chevron = next(g for g in doc["groups"] if g["name"] == "Chevron")
            self.assertEqual([s["value"] for s in chevron["specular-specializations"]], [specular, specular], name)
            self.assertEqual([g["layers"] for g in doc["groups"]], [g["layers"] for g in base["groups"]], name)
            # Every image the icon names (its tinted and clear layers too) is AppIcon.icon's own.
            for layer in sorted(set(re.findall(r'"([^"/]+\.png)"', json.dumps(doc)))):
                pinned = PINNED / f"{name}.icon/Assets" / layer
                self.assertTrue(pinned.is_file(), f"{name}.icon names {layer} but has no Assets/{layer}")
                self.assertEqual(pinned.read_bytes(), (ICON / "Assets" / layer).read_bytes(), f"{name}: {layer}")
        self.assertEqual((PINNED / "AppIcon-Mono.icon/icon.json").read_bytes(),
                         (ROOT / "design/AppIcon-Mono.icon/icon.json").read_bytes())

    def test_tinted_and_clear_icons_are_one_flat_look(self) -> None:
        # export-app-icon.sh flat_look: ictool's rendition as one flat layer over its edge colour.
        for name in ("AppIcon-Tinted", "AppIcon-TintedDark", "AppIcon-Clear", "AppIcon-ClearDark"):
            doc = json.loads((PINNED / f"{name}.icon/icon.json").read_text())
            self.assertIn("solid", doc["fill"], name)
            (group,) = doc["groups"]
            (layer,) = group["layers"]
            self.assertEqual((layer["image-name"], layer["glass"], group["specular"]), ("look.png", False, False), name)
            self.assertTrue((PINNED / f"{name}.icon/Assets/look.png").is_file(), name)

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
