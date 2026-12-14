#!/usr/bin/env python3
"""Behavioral checks for the release packaging gate using generated artifacts."""

import copy
import hashlib
import importlib.util
import json
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import unittest
import zlib


ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("verify_release", ROOT / "scripts/verify_remote_daemon_release.py")
verify = importlib.util.module_from_spec(spec)
spec.loader.exec_module(verify)


class ReleaseVerificationTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.root = Path(self.directory.name)
        self.manifest_path = self.root / "cmuxd-remote-manifest.json"
        self.app = self.root / "cmux.app"
        (self.app / "Contents").mkdir(parents=True)
        self.plist = self.app / "Contents/Info.plist"
        self.plist.write_bytes(plistlib.dumps({"CFBundleShortVersionString": "0.64.25"}))
        release_url = "https://github.com/manaflow-ai/cmux/releases/download/v0.64.25"
        entries, checksums = [], []
        for go_os, go_arch in sorted(verify.TARGETS):
            name = f"cmuxd-remote-{go_os}-{go_arch}"
            payload = f"test fixture for {go_os}/{go_arch}".encode()
            (self.root / name).write_bytes(payload)
            digest = hashlib.sha256(payload).hexdigest()
            entries.append(dict(goOS=go_os, goArch=go_arch, assetName=name,
                                downloadURL=f"{release_url}/{name}", sha256=digest))
            checksums.append(f"{digest}  {name}\n")
        self.checksums_path = self.root / "cmuxd-remote-checksums.txt"
        self.checksums_path.write_text("".join(checksums))
        self.manifest = dict(schemaVersion=1, appVersion="0.64.25", releaseTag="v0.64.25",
                             releaseURL=release_url, checksumsAssetName=self.checksums_path.name,
                             checksumsURL=f"{release_url}/{self.checksums_path.name}", entries=entries)
        self.write_manifest()

    def write_manifest(self):
        self.manifest_path.write_text(json.dumps(self.manifest))

    def test_suffixed_channel_per_release_tag(self):
        # The cmux-next track publishes `-nightly.<build>` versions to release nightly-next.
        self.assertEqual(verify.suffixed_channel("nightly"), "nightly")
        self.assertEqual(verify.suffixed_channel("nightly-next"), "nightly")
        self.assertEqual(verify.suffixed_channel("rc"), "rc")
        self.assertIsNone(verify.suffixed_channel("v0.64.25"))

    def test_complete_assets_embed_and_verify(self):
        manifest = verify.verify_assets(self.manifest_path, self.root)
        verify.verify_bundle(self.app, manifest, embed=True)
        verify.verify_bundle(self.app, manifest)
        self.assertEqual(json.loads(plistlib.loads(self.plist.read_bytes())[verify.MANIFEST_KEY]), manifest)

    def test_missing_embedded_manifest_rejects_the_reported_release(self):
        with self.assertRaisesRegex(ValueError, "missing the SSH daemon manifest"):
            verify.verify_bundle(self.app, self.manifest)

    def test_app_version_mismatch_never_embeds(self):
        self.manifest["appVersion"] = "0.64.22"
        before = self.plist.read_bytes()
        with self.assertRaisesRegex(ValueError, "versions differ"):
            verify.verify_bundle(self.app, self.manifest, embed=True)
        self.assertEqual(self.plist.read_bytes(), before)

    def test_stale_embedded_manifest_rejected(self):
        stale = copy.deepcopy(self.manifest)
        stale["entries"][0]["sha256"] = "0" * 64
        verify.verify_bundle(self.app, stale, embed=True)
        with self.assertRaisesRegex(ValueError, "manifests differ"):
            verify.verify_bundle(self.app, self.manifest)

    def test_missing_asset_and_corrupted_asset_rejected(self):
        path = self.root / self.manifest["entries"][0]["assetName"]
        path.unlink()
        with self.assertRaisesRegex(ValueError, "missing or empty asset"):
            verify.verify_assets(self.manifest_path, self.root)
        path.write_bytes(b"incorrect daemon")
        with self.assertRaisesRegex(ValueError, "checksum mismatch"):
            verify.verify_assets(self.manifest_path, self.root)

    def test_partial_or_duplicate_platforms_rejected(self):
        original = copy.deepcopy(self.manifest["entries"])
        for entries in (original[:-1], original[:-1] + [original[0]]):
            self.manifest["entries"] = entries
            self.write_manifest()
            with self.assertRaisesRegex(ValueError, "exactly once"):
                verify.verify_assets(self.manifest_path, self.root)

    def test_checksums_cannot_omit_a_platform(self):
        lines = self.checksums_path.read_text().splitlines()
        self.checksums_path.write_text("\n".join(lines[:-1] + [lines[0]]))
        with self.assertRaisesRegex(ValueError, "checksum mismatch"):
            verify.verify_assets(self.manifest_path, self.root)

    def rehost(self, release_url):
        self.manifest["releaseURL"] = release_url
        self.manifest["checksumsURL"] = f"{release_url}/{self.checksums_path.name}"
        for entry in self.manifest["entries"]:
            entry["downloadURL"] = f"{release_url}/{entry['assetName']}"
        self.write_manifest()

    def test_the_nightly_download_host_folder_is_accepted(self):
        # A NIGHTLY with no GitHub release upload: its daemons are on the NIGHTLY download host, in the folder
        # named by the build suffix of its assets (RFD 0265).
        self.use_release("nightly-next", "2.0.0-nightly.4848082836101", "-4848082836101",
                         "https://files-next.cmux.com/nightly-next/cmuxd-remote/4848082836101")
        verify.verify_assets(self.manifest_path, self.root)

    def test_download_host_folder_of_unsuffixed_assets_rejected(self):
        # The folder's build must be the assets' build: stable (unsuffixed) assets have none.
        self.rehost("https://files-next.cmux.com/nightly-next/cmuxd-remote/4848082836101")
        with self.assertRaisesRegex(ValueError, "another build"):
            verify.verify_assets(self.manifest_path, self.root)

    def test_any_other_host_is_rejected(self):
        for url in ("https://example.com/nightly-next/cmuxd-remote/1",
                    "https://files-next.cmux.com/nightly-next/cmuxd-remote/1/../x",
                    "http://files-next.cmux.com/nightly-next/cmuxd-remote/1",
                    "https://files-next.cmux.com.example.com/nightly-next/cmuxd-remote/1"):
            with self.subTest(url=url):
                self.rehost(url)
                with self.assertRaisesRegex(ValueError, "release URL"):
                    verify.verify_assets(self.manifest_path, self.root)

    def test_wrong_download_url_rejected(self):
        self.manifest["entries"][0]["downloadURL"] = "https://example.com/old-daemon"
        self.write_manifest()
        with self.assertRaisesRegex(ValueError, "download URL"):
            verify.verify_assets(self.manifest_path, self.root)

    def use_release(self, release_tag, app_version, suffix, release_url):
        # Rename the fixture's assets to a suffixed build and point every URL at release_url.
        for entry in self.manifest["entries"]:
            old = self.root / entry["assetName"]
            entry["assetName"] = f"cmuxd-remote-{entry['goOS']}-{entry['goArch']}{suffix}"
            old.rename(self.root / entry["assetName"])
            entry["downloadURL"] = f"{release_url}/{entry['assetName']}"
        sums = self.root / f"cmuxd-remote-checksums{suffix}.txt"
        sums.write_text("".join(f"{e['sha256']}  {e['assetName']}\n" for e in self.manifest["entries"]))
        self.manifest.update(releaseTag=release_tag, appVersion=app_version, releaseURL=release_url,
                             checksumsAssetName=sums.name, checksumsURL=f"{release_url}/{sums.name}")
        self.manifest_path = self.root / f"cmuxd-remote-manifest{suffix}.json"
        self.write_manifest()

    def test_feed_host_url_for_another_build_rejected(self):
        self.use_release("nightly-next", "2.0.0-nightly.4848082836101", "-4848082836101",
                         "https://files-next.cmux.com/nightly-next/cmuxd-remote/4848082835601")
        with self.assertRaisesRegex(ValueError, "another build"):
            verify.verify_assets(self.manifest_path, self.root)

    def test_other_host_release_url_rejected(self):
        self.use_release("nightly-next", "2.0.0-nightly.4848082836101", "-4848082836101",
                         "https://example.com/nightly-next/cmuxd-remote/4848082836101")
        with self.assertRaisesRegex(ValueError, "release URL"):
            verify.verify_assets(self.manifest_path, self.root)

    def test_generator_fills_the_build_into_the_feed_host_base(self):
        entries = self.root / "entries.tsv"
        entries.write_text("darwin\tarm64\tcmuxd-remote-darwin-arm64-4848082836101\t" + "0" * 64 + "\n")
        out = self.root / "gen-manifest.json"
        subprocess.run([sys.executable, str(ROOT / "scripts/generate_remote_daemon_release_manifest.py"),
                        "2.0.0-nightly.4848082836101", "nightly-next", "manaflow-ai/cmux",
                        "cmuxd-remote-checksums-4848082836101.txt", str(self.root / "sums.txt"), str(out),
                        str(entries)], check=True, timeout=60,
                       env={"CMUX_REMOTE_DAEMON_RELEASE_BASE":
                            "https://files-next.cmux.com/nightly-next/cmuxd-remote/{build}", "PATH": "/usr/bin:/bin"})
        got = json.loads(out.read_text())
        self.assertEqual(got["releaseURL"], "https://files-next.cmux.com/nightly-next/cmuxd-remote/4848082836101")
        self.assertEqual(got["entries"][0]["downloadURL"], got["releaseURL"] + "/cmuxd-remote-darwin-arm64-4848082836101")

    def write_bundled_assets(self):
        directory = self.app / "Contents/Resources/remote-daemons"
        directory.mkdir(parents=True)
        for entry in self.manifest["entries"]:
            data = (self.root / entry["assetName"]).read_bytes()
            compressor = zlib.compressobj(wbits=-15)
            (directory / (entry["assetName"] + ".deflate")).write_bytes(
                compressor.compress(data) + compressor.flush())
        return directory

    def test_corrupt_bundled_daemon_rejected_before_signing(self):
        verify.verify_bundle(self.app, self.manifest, embed=True)
        directory = self.write_bundled_assets()
        entry = self.manifest["entries"][0]
        compressor = zlib.compressobj(wbits=-15)
        (directory / (entry["assetName"] + ".deflate")).write_bytes(
            compressor.compress(b"wrong daemon") + compressor.flush())
        with self.assertRaisesRegex(ValueError, "bundled daemon checksum mismatch"):
            verify.verify_bundle(self.app, self.manifest)

    def test_missing_bundled_platform_rejected(self):
        verify.verify_bundle(self.app, self.manifest, embed=True)
        directory = self.write_bundled_assets()
        (directory / (self.manifest["entries"][0]["assetName"] + ".deflate")).unlink()
        with self.assertRaisesRegex(ValueError, "missing or empty asset"):
            verify.verify_bundle(self.app, self.manifest)

    def test_unpublished_bundle_contains_every_verified_platform(self):
        subprocess.run([sys.executable, str(ROOT / "scripts/verify_remote_daemon_release.py"),
                        "--manifest", str(self.manifest_path), "--assets-dir", str(self.root),
                        "--app", str(self.app), "--embed", "--bundle-assets"], check=True, capture_output=True)
        verify.verify_bundle(self.app, self.manifest, require_bundled_assets=True)
        for entry in self.manifest["entries"]:
            path = self.app / "Contents/Resources/remote-daemons" / (entry["assetName"] + ".deflate")
            self.assertEqual(zlib.decompress(path.read_bytes(), wbits=-15),
                             (self.root / entry["assetName"]).read_bytes())

    def test_unpublished_bundle_cannot_omit_all_daemons(self):
        verify.verify_bundle(self.app, self.manifest, embed=True)
        with self.assertRaisesRegex(ValueError, "missing bundled SSH daemon assets"):
            verify.verify_bundle(self.app, self.manifest, require_bundled_assets=True)


if __name__ == "__main__":
    unittest.main()
