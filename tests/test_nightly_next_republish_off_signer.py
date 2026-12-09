"""nightly-next's Finish jobs run off the signer Macs.

Measured 2026-11-29: the post-publish tail held a signer Mac about 35 minutes per build, so the next build's signer
picker found "no signer is free". The key-bearing Finish jobs use the ordinary nightly-only Mac route and retain
their claim and key steps.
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
    def test_nightly_next_route_is_linux_off_the_signer(self) -> None:
        # #75070 folded NIGHTLY_NEXT_REPUBLISH_ON_SIGNER (set nowhere) out of the expression and #75351 moved
        # the GCP-jit label to the owned elastic one: the job now always takes the Linux publisher label.
        runs_on = re.search(r"^    runs-on: (.*)$", job_block("republish-nightly-deltas"), re.M).group(1)
        self.assertIn("'cmux-need-xl'", runs_on)
        self.assertNotIn("glaeda-trusted-next-signing", runs_on)

    def test_finish_keyed_jobs_use_the_nightly_only_route(self) -> None:
        workflow = WORKFLOW.read_text()
        anchor = re.search(r"^    runs-on: &shared-runs-on-10 (.*)$", workflow, re.M).group(1)
        self.assertIn("CI_NIGHTLY_ONLY_RUNNER", anchor)
        self.assertNotIn("glaeda-trusted-next-signing", anchor)
        for name, key in (("generate-nightly-deltas", "NEXT_SPARKLE_PRIVATE_KEY"),
                          ("nightly-next-pkg", "APPLE_CERTIFICATE_BASE64")):
            with self.subTest(job=name):
                self.assertEqual(re.search(r"^    runs-on: (.*)$", job_block(name), re.M).group(1),
                                 "*shared-runs-on-10")
                block = job_block(name)
                self.assertIn("*hold-the-whole-mac", block)
                self.assertIn("*claim-publication-mac", block)
                self.assertIn(key, block)

    def test_note_exists_and_is_linked(self) -> None:
        self.assertTrue(NOTE.exists())
        self.assertIn(NOTE.name, job_block("republish-nightly-deltas"))


if __name__ == "__main__":
    unittest.main()
