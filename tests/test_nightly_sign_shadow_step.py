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
            env.pop("CMUX_NIGHTLY_PREPARED_APP_SHA256", None)  # older workflow/tooling, no digest handoff
            subprocess.run(["bash", str(SCRIPT.parent / "nightly-steps/sign-shadow-submit.sh")],
                           cwd=root, env=env, check=True, capture_output=True)
            upload, run = (root / "calls").read_text().splitlines()
            self.assertIn(f"artifact-put --sha256 {digest} ", upload)
            self.assertIn(f"--input prepared-app=sha256:{digest} ", run)
            self.assertIn(f"--key nightly-sign-shadow-123-1-{digest[:12]} ", run)

    def test_recorded_digest_is_reused_and_the_client_still_verifies_it(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            archive = root / "prepared-app-handoff/cmux-prepared-app.tar.gz"
            archive.parent.mkdir()
            archive.write_bytes(b"prepared app")
            expected = hashlib.sha256(archive.read_bytes()).hexdigest()
            steps = SCRIPT.parent / "nightly-steps"
            env = dict(os.environ, GITHUB_ENV=str(root / "env"), NIGHTLY_VARIANT="arm64",
                       PREPARED_APP_ARTIFACT="cmux-nightly-prepared-app-shadow-123",
                       NIGHTLY_SHOULD_PUBLISH="true", NIGHTLY_FAST_BUILD="false",
                       RUNNER_TEMP=tmp, GITHUB_REPOSITORY="owner/repo", GITHUB_RUN_ID="123",
                       GITHUB_RUN_ATTEMPT="1", REF="abc", SHADOW_SUMMARY_FILE=str(root / "summary"))
            env.pop("CMUX_NIGHTLY_PREPARED_APP_SHA256", None)
            (root / "env").touch()
            record = subprocess.run(["bash", str(steps / "prepare-record-app-digest.sh")],
                                    cwd=root, env=env, check=True, capture_output=True, text=True)
            self.assertIn(f"sha256={expected} publish=true", record.stdout)
            self.assertEqual((root / "env").read_text(), f"CMUX_NIGHTLY_PREPARED_APP_SHA256={expected}\n")

            # Refuse any redundant Python hash in the submit script. The client stub checks the actual
            # file via shasum, just as artifact-put independently verifies bytes before requesting a URL.
            tools = root / "bin"
            tools.mkdir()
            python = tools / "python3"
            python.write_text("#!/bin/sh\nexit 99\n")
            python.chmod(0o755)
            client = root / "client"
            client.write_text(
                '#!/bin/bash\n'
                'echo "$@" >> calls\n'
                'if [[ "$1" == artifact-put ]]; then\n'
                '  [[ "$3" == "$(shasum -a 256 "$6" | cut -d " " -f 1)" ]] || exit 1\n'
                'fi\n'
            )
            client.chmod(0o755)
            env.update(CMUX_CI_CLIENT=str(client), CMUX_NIGHTLY_PREPARED_APP_SHA256=expected,
                       PATH=f"{tools}:{os.environ['PATH']}")
            command = ["bash", str(steps / "sign-shadow-submit.sh")]
            subprocess.run(command, cwd=root, env=env, check=True, capture_output=True)
            calls = (root / "calls").read_text().splitlines()
            self.assertIn(f"artifact-put --sha256 {expected} ", calls[0])
            self.assertIn(f"--input prepared-app=sha256:{expected} ", calls[1])

            # A changed archive cannot be uploaded under the recorded digest, or submitted.
            archive.write_bytes(b"changed app")
            (root / "calls").unlink()
            result = subprocess.run(command, cwd=root, env=env, capture_output=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(len((root / "calls").read_text().splitlines()), 1)

            # A malformed nonempty handoff fails before invoking the client.
            (root / "calls").unlink()
            result = subprocess.run(command, cwd=root, env=dict(env, CMUX_NIGHTLY_PREPARED_APP_SHA256="bad"),
                                    capture_output=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertFalse((root / "calls").exists())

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


    def test_parallel_read_only_stages_preserve_verify_before_notarize_and_output_order(self):
        # Verify runs before notarize is called (joined even when overlapped with ditto).
        verify_idx = self.code.index("codesign --verify --deep --strict --verbose=2")
        wait_verify_idx = self.code.index('wait "$verify_pid"')
        notarize_idx = self.code.index('notarize --file "$work/cmux.zip"')
        self.assertLess(verify_idx, wait_verify_idx)
        self.assertLess(wait_verify_idx, notarize_idx)

        # Post-staple spctl, signed_sha, and manifest all launch after staple and join before receipt/manifest output.
        staple_idx = self.code.index('xcrun stapler staple "$app"')
        spctl_idx = self.code.index("spctl --assess --type execute")
        manifest_idx = self.code.index('scripts/signed-app-manifest.py manifest "$app" --encode')
        receipt_idx = self.code.index("nightly-sign-shadow receipt:")
        manifest_out_idx = self.code.index('cat "$work/manifest.out"')
        self.assertLess(staple_idx, spctl_idx)
        self.assertLess(staple_idx, manifest_idx)
        self.assertLess(spctl_idx, receipt_idx)
        self.assertLess(manifest_idx, receipt_idx)
        self.assertLess(receipt_idx, manifest_out_idx)

    def test_fast_notarization_zip_sha256_and_stage_timings(self):
        self.assertIn("/usr/bin/ditto -c -k --zlibCompressionLevel 1 --keepParent", self.code)
        self.assertIn("/usr/bin/openssl dgst -sha256 -r", self.code)
        self.assertIn("shasum -a 256", self.code)
        self.assertIn("nightly-sign-shadow: timings extract=", self.code)


if __name__ == "__main__":
    unittest.main()
