"""republish-nightly-deltas runs on the Linux publisher label on nightly-next, off the signer Macs.

Measured 2026-11-29: the post-publish tail held a signer Mac about 35 minutes per build, so the next build's
signer picker found "no signer is free". republish-nightly-deltas only uploads to R2 and the feed, so it takes the
one-job JIT VM on every track, a literal label: the NIGHTLY_NEXT_REPUBLISH_ON_SIGNER switch back to the signer is
gone. generate-nightly-deltas signs and stays.
"""
from __future__ import annotations

import re
import unittest
from pathlib import Path

WORKFLOW = Path(__file__).resolve().parents[1] / ".github/workflows/nightly.yml"
NOTE = Path(__file__).resolve().parents[1] / "docs/ci/nightly-workflow-notes/2026-11-30-republish-nightly-deltas-off-signer.md"


def job_block(name: str) -> str:
    text = WORKFLOW.read_text()
    match = re.search(rf"^  {re.escape(name)}:\n(.*?)(?=^  [A-Za-z0-9_-]+:\n)", text, re.S | re.M)
    assert match, name
    return match.group(1)


class RepublishOffSigner(unittest.TestCase):
    def test_route_is_the_jit_label_with_no_switch(self) -> None:
        runs_on = re.search(r"^    runs-on: (.*)$", job_block("republish-nightly-deltas"), re.M).group(1)
        self.assertEqual(runs_on, "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || "
                                  "'cmux-gcp-nightly-jit-x64' }}")
        self.assertNotIn("vars.", runs_on)

    def test_generate_stays_on_signer(self) -> None:
        runs_on = re.search(r"^    runs-on: (.*)$", job_block("generate-nightly-deltas"), re.M).group(1)
        self.assertIn("glaeda-trusted-next-signing", runs_on)
        self.assertNotIn("NIGHTLY_NEXT_REPUBLISH_ON_SIGNER", runs_on)

    def test_note_exists_and_is_linked(self) -> None:
        self.assertTrue(NOTE.exists())
        self.assertIn(NOTE.name, job_block("republish-nightly-deltas"))


if __name__ == "__main__":
    unittest.main()
