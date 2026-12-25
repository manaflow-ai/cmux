#!/usr/bin/env python3
"""Unit tests for scripts/cmux-next/language-packs.py bundle selection and pack splitting."""
from __future__ import annotations

import io
import json
import plistlib
import shutil
import subprocess
import sys
import tarfile
import tempfile
import unittest
import zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/cmux-next/language-packs.py"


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
                "CmuxHomeRender_CmuxHomeRender.bundle",
            )
            untouched_bundles = (
                "CmuxMessagesLab_MessagesLabSidebar.bundle",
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


    def test_split_unpacks_deflated_web_locales_and_pane_locales(self) -> None:
        def deflate_raw(text: str) -> bytes:
            packer = zlib.compressobj(9, zlib.DEFLATED, -15, 9)
            data = text.encode("utf-8")
            return packer.compress(data) + packer.flush()

        def read_tar_zst(archive: Path) -> dict[str, bytes]:
            zstd = shutil.which("zstd") or next(
                (c for c in ("/opt/homebrew/bin/zstd", "/usr/local/bin/zstd") if Path(c).is_file()), None
            )
            if zstd:
                raw_tar = subprocess.check_output([zstd, "-d", "-q", "-c", str(archive)])
            else:
                from compression import zstd as py_zstd
                raw_tar = py_zstd.decompress(archive.read_bytes())
            members: dict[str, bytes] = {}
            with tarfile.open(fileobj=io.BytesIO(raw_tar), mode="r:*") as tar:
                for member in tar.getmembers():
                    if member.isfile():
                        extracted = tar.extractfile(member)
                        assert extracted is not None
                        members[member.name] = extracted.read()
            return members

        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            app = make_app(tmp)
            res = app / "Contents" / "Resources"
            agent_bundle = make_bundle(res, "CmuxNext_CmuxNextAgentPane.bundle", ("en", "de", "ja"))
            pages_bundle = make_bundle(res, "CmuxNext_CmuxNextPages.bundle", ("en", "de", "ja"))

            agent_locales = agent_bundle / "Contents/Resources/agent-pane/locales"
            agent_locales.mkdir(parents=True)
            (agent_locales / "loader.js").write_text("/* loader */\n", encoding="utf-8")
            for lang in ("en", "de", "ja"):
                (agent_locales / f"{lang}.js.deflate").write_bytes(deflate_raw(f'window.__pane = "{lang}";\n'))

            home_locales = pages_bundle / "Contents/Resources/pages/home-channels/locales"
            home_pane_locales = pages_bundle / "Contents/Resources/pages/home-channels/pane-locales"
            home_locales.mkdir(parents=True)
            home_pane_locales.mkdir(parents=True)
            for lang in ("en", "de", "ja"):
                (home_locales / f"{lang}.js.deflate").write_bytes(deflate_raw(f'window.__home = "{lang}";\n'))
                (home_pane_locales / f"{lang}.js.deflate").write_bytes(deflate_raw(f'window.__homePane = "{lang}";\n'))

            # Uncompressed locale file continues to split too.
            settings_locales = pages_bundle / "Contents/Resources/pages/settings/locales"
            settings_locales.mkdir(parents=True)
            for lang in ("en", "de", "ja"):
                (settings_locales / f"{lang}.js").write_text(f'window.__settings = "{lang}";\n', encoding="utf-8")

            out = tmp / "out"
            r = subprocess.run(
                [sys.executable, "-I", str(SCRIPT), "split", str(app), str(out),
                 "--base-url", "https://files-next.cmux.com/language-packs"],
                capture_output=True, text=True, check=False,
            )
            self.assertEqual(r.returncode, 0, r.stderr)

            # English and loader stay in the app; non-English .js and .js.deflate are removed.
            self.assertTrue((agent_locales / "loader.js").is_file())
            self.assertTrue((agent_locales / "en.js.deflate").is_file())
            self.assertTrue((home_locales / "en.js.deflate").is_file())
            self.assertTrue((home_pane_locales / "en.js.deflate").is_file())
            self.assertTrue((settings_locales / "en.js").is_file())
            for lang in ("de", "ja"):
                self.assertFalse((agent_locales / f"{lang}.js.deflate").exists())
                self.assertFalse((home_locales / f"{lang}.js.deflate").exists())
                self.assertFalse((home_pane_locales / f"{lang}.js.deflate").exists())
                self.assertFalse((settings_locales / f"{lang}.js").exists())

                # Both stage and .tar.zst carry inflated <lang>.js (no .deflate suffix).
                expected = {
                    f"CmuxNext_CmuxNextAgentPane.bundle/Contents/Resources/agent-pane/locales/{lang}.js":
                        f'window.__pane = "{lang}";\n'.encode("utf-8"),
                    f"CmuxNext_CmuxNextPages.bundle/Contents/Resources/pages/home-channels/locales/{lang}.js":
                        f'window.__home = "{lang}";\n'.encode("utf-8"),
                    f"CmuxNext_CmuxNextPages.bundle/Contents/Resources/pages/home-channels/pane-locales/{lang}.js":
                        f'window.__homePane = "{lang}";\n'.encode("utf-8"),
                    f"CmuxNext_CmuxNextPages.bundle/Contents/Resources/pages/settings/locales/{lang}.js":
                        f'window.__settings = "{lang}";\n'.encode("utf-8"),
                }
                members = read_tar_zst(out / f"{lang}.tar.zst")
                for rel, body in expected.items():
                    self.assertEqual(members.get(rel), body, rel)
                    self.assertNotIn(rel + ".deflate", members)
                    self.assertEqual((out / "stage" / lang / rel).read_bytes(), body, rel)

    def test_split_rejects_corrupt_deflated_web_locale_without_mutating_app(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            app = make_app(tmp)
            res = app / "Contents" / "Resources"
            pages_bundle = make_bundle(res, "CmuxNext_CmuxNextPages.bundle", ("en", "de"))
            locales = pages_bundle / "Contents/Resources/pages/settings/locales"
            locales.mkdir(parents=True)
            corrupt = locales / "de.js.deflate"
            corrupt.write_bytes(b"\xff\xff\xff\xff")

            out = tmp / "out"
            r = subprocess.run(
                [sys.executable, "-I", str(SCRIPT), "split", str(app), str(out),
                 "--base-url", "https://files-next.cmux.com/language-packs"],
                capture_output=True, text=True, check=False,
            )
            self.assertNotEqual(r.returncode, 0)
            self.assertIn("invalid raw-deflate web locale", r.stderr)
            self.assertTrue(corrupt.is_file())


if __name__ == "__main__":
    unittest.main()
