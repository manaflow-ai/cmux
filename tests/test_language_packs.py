#!/usr/bin/env python3
"""Unit tests for scripts/cmux-next/language-packs.py bundle selection and pack splitting."""
from __future__ import annotations

import importlib.util
import json
import plistlib
import subprocess
import sys
import tarfile
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/cmux-next/language-packs.py"


def load_module():
    spec = importlib.util.spec_from_file_location("language_packs", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    assert spec.loader is not None
    spec.loader.exec_module(module)
    return module


def make_bundle(resources: Path, name: str, langs: tuple[str, ...]) -> Path:
    bundle = resources / name
    (bundle / "Contents" / "Resources").mkdir(parents=True)
    with (bundle / "Contents" / "Info.plist").open("wb") as f:
        plistlib.dump({"CFBundleIdentifier": f"test.{name}"}, f)
    for lang in langs:
        lproj = bundle / "Contents" / "Resources" / f"{lang}.lproj"
        lproj.mkdir(parents=True)
        (lproj / "Localizable.strings").write_text(f"\"hello\" = \"{name}:{lang}\";\n", encoding="utf-8")
    return bundle


def make_app(root: Path) -> Path:
    app = root / "cmux.app"
    resources = app / "Contents" / "Resources"
    resources.mkdir(parents=True)
    with (app / "Contents" / "Info.plist").open("wb") as f:
        plistlib.dump({"CFBundleLocalizations": ["en", "de", "ja"]}, f)
    for name in (
        "CmuxNext_CmuxNextSettings.bundle",
        "CmuxMessagesLab_MessagesLabHome.bundle",
        "CmuxMessagesLab_MessagesLabSidebar.bundle",
        "CmuxHomeRender_CmuxHomeRender.bundle",
        "CmuxSpinner_CmuxSpinner.bundle",
        "swift-crypto_Crypto.bundle",
    ):
        make_bundle(resources, name, ("en", "de", "ja"))
    return app


class LanguagePacksTests(unittest.TestCase):
    def test_split_includes_cmux_next_messages_lab_and_home_render_bundles(self) -> None:
        lp = load_module()
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            app = make_app(tmp)
            out = tmp / "out"
            r = subprocess.run(
                [sys.executable, "-I", str(SCRIPT), "split", str(app), str(out),
                 "--base-url", "https://files-next.cmux.com/language-packs"],
                capture_output=True, text=True, check=False,
            )
            self.assertEqual(r.returncode, 0, r.stderr)

            res = app / "Contents" / "Resources"
            split_bundles = (
                "CmuxNext_CmuxNextSettings.bundle",
                "CmuxMessagesLab_MessagesLabHome.bundle",
                "CmuxMessagesLab_MessagesLabSidebar.bundle",
                "CmuxHomeRender_CmuxHomeRender.bundle",
            )
            untouched_bundles = (
                "CmuxSpinner_CmuxSpinner.bundle",
                "swift-crypto_Crypto.bundle",
            )
            for name in split_bundles:
                self.assertTrue((res / name / "Contents/Resources/en.lproj").is_dir(), name)
                self.assertFalse((res / name / "Contents/Resources/de.lproj").exists(), name)
                self.assertFalse((res / name / "Contents/Resources/ja.lproj").exists(), name)
            for name in untouched_bundles:
                for lang in ("en", "de", "ja"):
                    self.assertTrue((res / name / f"Contents/Resources/{lang}.lproj").is_dir(), f"{name}/{lang}")

            pin = json.loads((res / "language-packs.json").read_text(encoding="utf-8"))
            self.assertEqual(sorted(pin["packs"]), ["de", "ja"])
            for lang in ("de", "ja"):
                stage_lang = out / "stage" / lang
                for name in split_bundles:
                    self.assertTrue((stage_lang / name / f"Contents/Resources/{lang}.lproj/Localizable.strings").is_file())
                    self.assertTrue((stage_lang / name / "Contents/Info.plist").is_file())
                for name in untouched_bundles:
                    self.assertFalse((stage_lang / name).exists())


if __name__ == "__main__":
    unittest.main()
