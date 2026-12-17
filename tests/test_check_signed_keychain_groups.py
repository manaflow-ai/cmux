#!/usr/bin/env python3
"""Behavior tests for scripts/check-signed-keychain-groups.py and the channel entitlements.

Leo (ask-891c7af9b0): "why would an update sign me out?" The shared sign-in
item lives in 7WLXT3NR37.com.cmuxterm.app.shared; a signed cmux, RC or NIGHTLY
without that group loses the session on every update.
"""
import plistlib
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "check-signed-keychain-groups.py"
SHARED = "7WLXT3NR37.com.cmuxterm.app.shared"
NIGHTLY = "7WLXT3NR37.com.cmuxterm.app.nightly"


class CheckSignedKeychainGroupsTests(unittest.TestCase):
    def run_check(self, requested, signed, *extra, binary=False):
        with tempfile.TemporaryDirectory() as tmp:
            req = Path(tmp) / "requested.plist"
            sig = Path(tmp) / "signed.plist"
            fmt = plistlib.FMT_BINARY if binary else plistlib.FMT_XML
            req.write_bytes(plistlib.dumps(requested, fmt=fmt))
            sig.write_bytes(plistlib.dumps(signed, fmt=fmt))
            return subprocess.run([sys.executable, str(SCRIPT), str(req), str(sig), *extra],
                                  capture_output=True, text=True)

    def test_signature_with_every_group_passes(self):
        both = {"keychain-access-groups": [NIGHTLY, SHARED]}
        self.assertEqual(self.run_check(both, both).returncode, 0)
        self.assertEqual(self.run_check(both, both, binary=True).returncode, 0)

    def test_signature_that_dropped_the_shared_group_fails(self):
        result = self.run_check({"keychain-access-groups": [NIGHTLY, SHARED]},
                                {"keychain-access-groups": [NIGHTLY]})
        self.assertEqual(result.returncode, 1)
        self.assertIn(SHARED, result.stderr)

    def test_require_fails_even_when_the_request_omits_it(self):
        own = {"keychain-access-groups": [NIGHTLY]}
        result = self.run_check(own, own, "--require", SHARED)
        self.assertEqual(result.returncode, 1)
        self.assertIn(SHARED, result.stderr)

    def test_signature_without_entitlements_fails(self):
        result = self.run_check({"keychain-access-groups": [SHARED]}, {})
        self.assertEqual(result.returncode, 1)


class ChannelEntitlementsTests(unittest.TestCase):
    def test_team_signed_channels_request_the_shared_group(self):
        for name in ("cmux.release.entitlements", "cmux.rc.entitlements", "cmux.nightly.entitlements"):
            with self.subTest(name=name):
                groups = plistlib.loads((ROOT / name).read_bytes()).get("keychain-access-groups") or []
                self.assertIn(SHARED, groups)


if __name__ == "__main__":
    unittest.main()
