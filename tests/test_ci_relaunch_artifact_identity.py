"""The L5 receipt describes the installed bundle, including abbreviated or missing source stamps."""
from __future__ import annotations

import plistlib
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/ci"))
from relaunch_restore_check import bundle_identity  # noqa: E402


class RelaunchArtifactIdentityTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.app = Path(tmp.name) / "installed.app"
        self.plist = self.app / "Contents" / "Info.plist"
        self.plist.parent.mkdir(parents=True)

    def identity(self, info, fmt=plistlib.FMT_XML):
        self.plist.write_bytes(plistlib.dumps(info, fmt=fmt))
        return bundle_identity(self.app)

    def test_short_commit_is_a_prefix_even_with_exact_build(self):
        self.assertEqual(self.identity({"CFBundleVersion": "1234567801", "CFBundleIdentifier": "com.cmuxterm.app.nightly",
                                        "CMUXCommit": "0123456"}),
                         {"build": "1234567801", "bundle_id": "com.cmuxterm.app.nightly",
                          "bundle_commit": "0123456", "source_precision": "prefix"})

    def test_full_commit_in_binary_plist(self):
        sha = "a" * 40
        r = self.identity({"CFBundleVersion": "1.2.3", "CMUXCommit": sha}, plistlib.FMT_BINARY)
        self.assertEqual((r["build"], r["bundle_commit"], r["source_precision"]), ("1.2.3", sha, "full"))

    def test_missing_file_and_invalid_plist_are_unavailable(self):
        expected = {"build": None, "bundle_id": None, "bundle_commit": None, "source_precision": "unavailable"}
        self.assertEqual(bundle_identity(self.app), expected)
        self.plist.write_bytes(b"<plist><dict>")
        self.assertEqual(bundle_identity(self.app), expected)
        self.assertEqual(self.identity(["not a dict"]), expected)

    def test_bad_stamps_are_never_substituted_or_echoed(self):
        for bad in ("abc", "g" * 40, "a" * 41, 123, "a" * 40 + "\n"):
            with self.subTest(bad=bad):
                r = self.identity({"CFBundleVersion": "1234", "CMUXCommit": bad, "OtherCommit": "b" * 40,
                                   "CFBundleIdentifier": "private value\n"})
                self.assertEqual((r["build"], r["bundle_id"], r["bundle_commit"], r["source_precision"]),
                                 ("1234", None, None, "unavailable"))

    def test_separate_bundles_never_share_identity(self):
        self.identity({"CFBundleVersion": "1001", "CMUXCommit": "aaaaaaa"})
        other = self.app.parent / "other.app"
        (other / "Contents").mkdir(parents=True)
        (other / "Contents" / "Info.plist").write_bytes(plistlib.dumps({"CFBundleVersion": "2001", "CMUXCommit": "bbbbbbb"}))
        self.assertEqual(bundle_identity(other)["bundle_commit"], "bbbbbbb")
        self.assertEqual(bundle_identity(self.app)["bundle_commit"], "aaaaaaa")


if __name__ == "__main__":
    unittest.main()
