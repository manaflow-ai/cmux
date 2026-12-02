#!/usr/bin/env python3
"""Every CEF pin names one archive: version, asset, url and r2 keys agree.

#68842 moved version, tag, asset and url to cef-158.0.0-cmux.56 but kept the
cef-157.0.0-cmux.55 sha256 and r2_key. Every download then verified (the sha
matched the old archive), the archive held cef-157.0.0-cmux.55/, embed-cef.sh
built "without the Chromium engine", and every nightly-next build failed at
check_bundle_notices for six hours. This test fails such a pin at its PR, with
no download.
"""
import json
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
MANIFEST = ROOT / "scripts/cmux-next/cef-manifest.json"


def problems(manifest):
    out = []
    pins = [("arm64", manifest, manifest)]
    for arch, obj in manifest.items():
        if isinstance(obj, dict) and "asset" in obj:
            pins.append((arch, {**manifest, **obj}, obj))
    for arch, pin, _own in pins:
        version = pin.get("version", "")
        tag = pin.get("tag", "")
        for kind in ("", "debug_"):
            asset = pin.get(f"{kind}asset")
            sha = pin.get(f"{kind}sha256")
            key = pin.get(f"{kind}r2_key")
            if not asset:
                continue
            if not asset.startswith(f"{version}-"):
                out.append(f"{arch}: {kind}asset {asset} is not a {version} archive")
            if key is not None:
                if not key.endswith(f"/{asset}"):
                    out.append(f"{arch}: {kind}r2_key {key} names another archive than {kind}asset {asset}")
                if sha and f"/{sha}/" not in f"/{key}":
                    out.append(f"{arch}: {kind}r2_key {key} is not under its {kind}sha256 {sha}")
            url = pin.get("url") if kind == "" else None
            if url and not url.endswith(f"/{tag}/{asset}"):
                out.append(f"{arch}: url {url} is not release {tag} asset {asset}")
    return out


class CefManifestConsistency(unittest.TestCase):
    def test_the_pinned_manifest_names_one_archive_per_arch(self):
        self.assertEqual(problems(json.loads(MANIFEST.read_text())), [])

    def test_a_version_bump_that_keeps_the_old_sha_and_key_is_refused(self):
        old = json.loads(MANIFEST.read_text())
        bumped = dict(old)
        new = "cef-999.0.0-cmux.1"
        bumped["version"] = bumped["tag"] = new
        bumped["asset"] = f"{new}-macos-arm64.tar.xz"
        bumped["url"] = f"https://github.com/{old['repo']}/releases/download/{new}/{bumped['asset']}"
        found = problems(bumped)
        self.assertTrue(any("r2_key" in p and "another archive" in p for p in found), found)

    def test_an_x86_64_pin_is_checked_on_its_own_fields(self):
        old = json.loads(MANIFEST.read_text())
        broken = json.loads(json.dumps(old))
        broken["x86_64"]["asset"] = broken["x86_64"]["asset"].replace("cmux.", "cmux.9")
        self.assertTrue(any(p.startswith("x86_64:") for p in problems(broken)))


if __name__ == "__main__":
    unittest.main(verbosity=2) if sys.stdout.isatty() else unittest.main()
