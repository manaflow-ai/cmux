#!/usr/bin/env python3
"""scripts/ci/nightly-sign-shadow.sh signs through the loopback signer and publishes nothing (RFD 0265).

The step runs on the sign worker with the signer token; it must not read the signer from the environment,
reach any host but loopback, or upload what it signed.
"""
from __future__ import annotations

import re
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / "scripts" / "ci" / "nightly-sign-shadow.sh"


class NightlySignShadowStepTest(unittest.TestCase):
    def setUp(self):
        self.text = SCRIPT.read_text(encoding="utf-8")
        self.code = "\n".join(l for l in self.text.splitlines() if not l.lstrip().startswith("#"))

    def test_signer_is_pinned_to_loopback(self):
        self.assertIn('export CMUX_SIGNER_URL="http://127.0.0.1:8790"', self.code)
        self.assertNotIn("${CMUX_SIGNER_URL", self.code)
        self.assertNotIn("${CMUX_SIGNER_TOKEN_FILE:-", self.code)

    def test_uses_the_installed_client(self):
        self.assertIn('client="$base/signer_client.py"', self.code)
        self.assertIn('base="/Library/Application Support/cmux-signer"', self.code)

    def test_publishes_and_uploads_nothing(self):
        for word in ("curl", "gh ", "aws ", "wrangler", "rclone", "scp ", "rsync", "git push", "sparkle", "appcast"):
            self.assertNotIn(word, self.code.lower(), word)
        self.assertRegex(self.code, re.compile(r'"published": False'))

    def test_checks_the_signed_app(self):
        self.assertIn("codesign --verify --deep --strict", self.code)
        self.assertIn("spctl --assess --type execute", self.code)


    def test_signs_with_the_live_script_through_codesign_via_signer(self):
        # Parity in shadow (signer-service.md step 3): the same inside-out signing as live, each codesign --sign
        # made by the signer, and a manifest line nightly.yml compares with the live signed app.
        self.assertRegex(self.code, r'CMUX_CODESIGN_TOOL="\$shim"[^\n]*\\\n\s*\./scripts/sign-cmux-bundle\.sh "\$app"')
        self.assertIn('shim="$base/codesign-via-signer"', self.code)
        self.assertNotIn('"$client" sign ', self.code)
        self.assertIn('scripts/signed-app-manifest.py manifest "$app" --encode', self.code)


if __name__ == "__main__":
    unittest.main()
