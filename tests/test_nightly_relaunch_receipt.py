#!/usr/bin/env python3
"""The L5 receipt binds observed bundle fields and input bytes, never the harness checkout's commit."""
from __future__ import annotations

import hashlib
import plistlib
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import relaunch_restore_check as l5  # noqa: E402


class RelaunchReceiptTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.app = self.root / "test.app"
        (self.app / "Contents").mkdir(parents=True)
        self.plist = self.app / "Contents" / "Info.plist"

    def write(self, **fields):
        self.plist.write_bytes(plistlib.dumps(fields))

    def test_actual_bundle_fields_and_full_commit(self):
        sha = "a1" * 20
        self.write(CFBundleIdentifier="com.cmuxterm.app.nightly", CFBundleVersion="12301",
                   CFBundleShortVersionString="2.0.0-nightly.12301", CMUXCommit=sha)
        self.assertEqual(l5.installed_bundle_identity(self.app), {
            "bundle_id": "com.cmuxterm.app.nightly", "build": "12301", "version": "2.0.0-nightly.12301",
            "bundle_commit": sha, "source_commit": sha})

    def test_short_commit_is_not_a_full_source_identity(self):
        self.write(CFBundleVersion="12302", CMUXCommit="c60a419")
        identity = l5.installed_bundle_identity(self.app)
        self.assertEqual(identity["build"], "12302")
        self.assertEqual(identity["bundle_commit"], "c60a419")
        self.assertIsNone(identity["source_commit"])

    def test_missing_malformed_and_non_dictionary_plists(self):
        self.assertIsNone(l5.installed_bundle_identity(self.app))
        for raw in (b"not a plist", b"<?xml version='1.0'?><plist><dict>", plistlib.dumps(["unexpected"])):
            self.plist.write_bytes(raw)
            self.assertIsNone(l5.installed_bundle_identity(self.app))

    def test_invalid_fields_and_unrelated_values_do_not_escape(self):
        self.write(CFBundleIdentifier="private/path", CFBundleVersion=123,
                   CFBundleShortVersionString="bad\nline", CMUXCommit="not-a-sha", Secret="private")
        identity = l5.installed_bundle_identity(self.app)
        self.assertTrue(all(value is None for value in identity.values()))
        self.assertNotIn("Secret", identity)

    def test_input_bytes_are_hashed_and_app_is_distinct(self):
        dmg = self.root / "artifact.dmg"
        dmg.write_bytes(b"fixture bytes")
        receipt = l5.relaunch_artifact(str(dmg))
        self.assertEqual(receipt["input_kind"], "dmg")
        self.assertEqual(receipt["dmg_sha256"], hashlib.sha256(b"fixture bytes").hexdigest())
        self.assertIsNone(receipt["bundle"])
        self.assertEqual(len(receipt["relaunch_script_sha256"]), 64)
        dmg.write_bytes(b"other bytes")
        self.assertNotEqual(l5.relaunch_artifact(str(dmg))["dmg_sha256"], receipt["dmg_sha256"])
        app = l5.relaunch_artifact(None)
        self.assertEqual(app["input_kind"], "app")
        self.assertIsNone(app["dmg_sha256"])
        self.assertIsNone(l5.relaunch_artifact(str(self.root / "missing"))["dmg_sha256"])


if __name__ == "__main__":
    unittest.main()
