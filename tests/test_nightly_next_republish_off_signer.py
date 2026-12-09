"""Nightly Finish preparation runs on ordinary runners; key-bearing work stays isolated."""
from __future__ import annotations

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/nightly.yml"
NOTE = ROOT / "docs/ci/nightly-workflow-notes/2026-11-30-republish-nightly-deltas-off-signer.md"


def job_block(name: str) -> str:
    text = WORKFLOW.read_text()
    match = re.search(rf"^  {re.escape(name)}:\n(.*?)(?=^  [A-Za-z0-9_-]+:\n)", text, re.S | re.M)
    assert match, name
    return match.group(1)


class FinishOffSigner(unittest.TestCase):
    def test_delta_prepare_is_keyless_and_off_signer(self) -> None:
        block = job_block("generate-nightly-deltas")
        self.assertIn("*shared-runs-on-10", block)
        self.assertNotIn("*hold-the-whole-mac", block)
        self.assertIn("*claim-publication-mac", block)
        self.assertIn("NIGHTLY_DELTAS_PREPARE_ONLY", block)
        self.assertNotIn("SPARKLE_NEXT_PRIVATE_KEY", block)
        workflow = WORKFLOW.read_text()
        claim = re.search(r"      - &claim-publication-mac\n(?P<body>.*?)(?=\n      - &|\n      - \*|\Z)", workflow, re.S)
        self.assertIsNotNone(claim)
        self.assertIn("if: env.NIGHTLY_DELTAS_PREPARE_ONLY != '1'", claim.group("body"))

    def test_delta_sign_is_on_signer(self) -> None:
        block = job_block("sign-nightly-deltas")
        self.assertIn("*shared-runs-on-13", block)
        self.assertIn("*hold-the-whole-mac", block)
        self.assertIn("*claim-publication-mac", block)
        self.assertIn("SPARKLE_NEXT_PRIVATE_KEY", block)

    def test_pkg_prepare_is_keyless_and_sign_is_on_signer(self) -> None:
        prepare = job_block("prepare-nightly-next-pkg")
        sign = job_block("nightly-next-pkg")
        self.assertIn("*shared-runs-on-10", prepare)
        self.assertIn("NEXT_PKG_PREPARE_ONLY", prepare)
        self.assertNotIn("APPLE_CERTIFICATE_BASE64", prepare)
        self.assertIn("*shared-runs-on-13", sign)
        self.assertIn("*hold-the-whole-mac", sign)
        self.assertIn("APPLE_CERTIFICATE_BASE64", sign)

    def test_republish_stays_off_signer(self) -> None:
        block = job_block("republish-nightly-deltas")
        self.assertIn("cmux-need-xl", block)
        self.assertNotIn("glaeda-trusted-next-signing", block)

    def test_note_exists(self) -> None:
        self.assertTrue(NOTE.exists())


if __name__ == "__main__":
    unittest.main()
