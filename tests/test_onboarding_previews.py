#!/usr/bin/env python3
"""The iPhone app's onboarding previews: every display in IntroShotLayout.swift has its own pictures,
in its shape (cmux-next-ios/scripts/onboarding-previews.py check). An iPad or iPhone Duo with no
pictures of its own, or with an iPhone's, fails here."""
import importlib.util
import json
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "cmux-next-ios/scripts/onboarding-previews.py"
SOURCE = ROOT / "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileOnboarding/IntroShotLayout.swift"
spec = importlib.util.spec_from_file_location("onboarding_previews", SCRIPT)
previews = importlib.util.module_from_spec(spec)
spec.loader.exec_module(previews)


class OnboardingPreviews(unittest.TestCase):
    def test_every_display_has_its_own_pictures(self):
        self.assertEqual(previews.check(), [])

    def test_the_layouts_cover_every_device_family(self):
        layouts = previews.layouts(SOURCE.read_text())
        self.assertEqual({family for family, *_ in layouts}, {"phone", "cover", "inner", "pad"})
        sizes = {(w, h) for family, w, h, _ in layouts if family in ("inner", "pad")}
        self.assertEqual(sizes, {(h, w) for w, h in sizes}, "a display that turns needs both ways")

    def test_an_iphones_picture_on_an_ipad_is_refused(self):
        phone = previews.CATALOG / "OnboardingTourAgent.imageset"
        with tempfile.TemporaryDirectory() as tmp:
            for page in previews.PAGES:
                folder = Path(tmp) / f"OnboardingTour{page}-pad-1032x1376.imageset"
                folder.mkdir()
                for name in ("Contents.json", *(i["filename"] for i in json.loads((phone / "Contents.json").read_text())["images"])):
                    (folder / name).write_bytes((phone / name).read_bytes())
            found = previews.check(Path(tmp), [("pad", 1032, 1376, "-pad-1032x1376")])
        self.assertEqual(len(found), 8)
        self.assertIn("is not the shape of a 1032x1376 display", found[0])


if __name__ == "__main__":
    unittest.main()
