#!/usr/bin/env python3
"""scripts/ci/nightly-sign-shadow.sh signs through the loopback signer and publishes nothing (RFD 0265).

The step runs on the sign worker with the signer token; it must not read the signer from the environment,
reach any host but loopback, or upload what it signed.
"""
from __future__ import annotations

import hashlib
import os
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / "scripts" / "ci" / "nightly-sign-shadow.sh"


class NightlySignShadowStepTest(unittest.TestCase):
    def setUp(self):
        self.text = SCRIPT.read_text(encoding="utf-8")
        self.code = "\n".join(l for l in self.text.splitlines() if not l.lstrip().startswith("#"))

    def test_submission_uses_the_archive_digest_for_upload_and_run(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            app = root / "prepared-app-handoff/cmux-prepared-app.tar.gz"
            app.parent.mkdir()
            app.write_bytes(bytes(range(256)) * 4096 + b"tail")
            digest = hashlib.sha256(app.read_bytes()).hexdigest()
            client = root / "client"
            client.write_text('#!/bin/bash\necho "$@" >> calls\n')
            client.chmod(0o755)
            env = dict(os.environ, CMUX_CI_CLIENT=str(client), RUNNER_TEMP=tmp,
                       GITHUB_REPOSITORY="owner/repo", GITHUB_RUN_ID="123", GITHUB_RUN_ATTEMPT="1",
                       REF="abc", SHADOW_SUMMARY_FILE=str(root / "summary"))
            subprocess.run(["bash", str(SCRIPT.parent / "nightly-steps/sign-shadow-submit.sh")],
                           cwd=root, env=env, check=True, capture_output=True)
            upload, run = (root / "calls").read_text().splitlines()
            self.assertIn(f"artifact-put --sha256 {digest} ", upload)
            self.assertIn(f"--input prepared-app=sha256:{digest} ", run)
            self.assertIn(f"--key nightly-sign-shadow-123-1-{digest[:12]} ", run)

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
