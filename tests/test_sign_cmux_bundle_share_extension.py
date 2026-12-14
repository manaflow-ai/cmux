#!/usr/bin/env python3
"""cmux NEXT DEV signs with main's scripts/sign-cmux-bundle.sh: its CmuxShare.appex must get the App Sandbox.

The DEV publisher (cmux-next-dev-daily.yml) runs from main and signs the feat-cmux-next app with main's signer.
That signer signed every plug-in with --deep and no entitlements, so the published DEV share extension carried
no com.apple.security.app-sandbox and macOS never listed it in the Share menu, while NIGHTLY (feat's signer) did.
"""
from __future__ import annotations

import plistlib
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SIGNER = ROOT / "scripts/sign-cmux-bundle.sh"
ENTITLEMENTS = ROOT / "scripts/cmux-next/share-extension.entitlements"


class ShareExtensionSigning(unittest.TestCase):
    def test_entitlements_are_the_sandbox_only(self) -> None:
        data = plistlib.loads(ENTITLEMENTS.read_bytes())
        self.assertEqual(data, {"com.apple.security.app-sandbox": True})

    def test_signer_signs_the_share_extension_with_them(self) -> None:
        text = SIGNER.read_text(encoding="utf-8")
        self.assertIn("SHARE_EXTENSION=CmuxShare.appex", text)
        self.assertIn('SHARE_EXTENSION_ENTITLEMENTS="$SCRIPT_DIR/cmux-next/share-extension.entitlements"', text)
        self.assertIn('--entitlements "$SHARE_EXTENSION_ENTITLEMENTS" "$plugin"', text)

    def test_signer_refuses_an_unsandboxed_share_extension(self) -> None:
        text = SIGNER.read_text(encoding="utf-8")
        verify = text.index('codesign --verify --deep --strict --verbose=2 "$APP_PATH"')
        check = text.index("is not signed with the App Sandbox")
        self.assertLess(verify, check, "the sandbox check runs after the bundle verify")


if __name__ == "__main__":
    unittest.main()
