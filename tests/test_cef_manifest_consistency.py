#!/usr/bin/env python3
"""Every CEF pin in cef-manifest.json names one archive, everywhere.

cmux#68842 merged a WIP bump that set version, tag, asset and url to cef-158.0.0-cmux.56 while sha256 and
r2_key still named the cef-157.0.0-cmux.55 archive (the cmux.56 release was never published). ensure-cef.sh
fetched cmux.55 from R2, found no cef-158.0.0-cmux.56/ folder in it and, run --optional by the nightly, built
NEXT without the Chromium engine; "Verify third-party notices" then failed every nightly-next build
(WebRTC.framework's notice is CEF's CREDITS.html.gz; run 46364411678). This fails such a pin at PR time.
"""
import json
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
MANIFEST = ROOT / "scripts/cmux-next/cef-manifest.json"


def pins(manifest):
    yield "arm64", manifest
    if isinstance(manifest.get("x86_64"), dict):
        yield "x86_64", manifest["x86_64"]


def problems(manifest):
    out = []
    for arch, pin in pins(manifest):
        version = pin.get("version", "")
        if not version:
            out.append(f"{arch}: no version")
            continue
        for key in ("tag",):
            if key in pin and pin[key] != version:
                out.append(f"{arch}: {key} {pin[key]!r} is not version {version!r}")
        for key in ("asset", "debug_asset"):
            if key in pin and not pin[key].startswith(f"{version}-macos-{arch}"):
                out.append(f"{arch}: {key} {pin[key]!r} is not {version}'s {arch} archive")
        if "url" in pin and not pin["url"].endswith(f"/{version}/{pin.get('asset', '')}"):
            out.append(f"{arch}: url {pin['url']!r} is not release {version}'s {pin.get('asset')}")
        for key, asset, digest in (("r2_key", "asset", "sha256"), ("debug_r2_key", "debug_asset", "debug_sha256")):
            if key not in pin:
                continue
            parts = pin[key].split("/")
            if parts[-1] != pin.get(asset):
                out.append(f"{arch}: {key} names {parts[-1]!r}, not {asset} {pin.get(asset)!r}")
            if pin.get(digest) and pin[digest] not in parts:
                out.append(f"{arch}: {key} is not under {digest} {pin[digest]}")
    return out


class CefManifestConsistency(unittest.TestCase):
    def test_the_checked_in_manifest_names_one_archive_per_arch(self):
        self.assertEqual(problems(json.loads(MANIFEST.read_text())), [])

    def test_the_68842_wip_pin_fails(self):
        wip = {
            "version": "cef-158.0.0-cmux.56",
            "tag": "cef-158.0.0-cmux.56",
            "asset": "cef-158.0.0-cmux.56-macos-arm64.tar.xz",
            "url": "https://github.com/manaflow-ai/cef/releases/download/cef-158.0.0-cmux.56/cef-158.0.0-cmux.56-macos-arm64.tar.xz",
            "sha256": "c2c1",
            "r2_key": "cef/c2c1/cef-157.0.0-cmux.55-macos-arm64.tar.xz",
        }
        found = problems(wip)
        self.assertEqual(len(found), 1)
        self.assertIn("r2_key names 'cef-157.0.0-cmux.55-macos-arm64.tar.xz'", found[0])


if __name__ == "__main__":
    unittest.main()
