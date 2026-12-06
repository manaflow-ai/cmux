"""republish-nightly-deltas runs on the Linux nightly label, off the signer Macs.

Measured 2026-11-29: the post-publish tail held a signer Mac about 35 minutes per build, so the next build's
signer picker found "no signer is free". republish-nightly-deltas only uploads to R2 and the feed. Its signer
route sat behind vars.NIGHTLY_NEXT_REPUBLISH_ON_SIGNER == 'on', which was set nowhere; #75070 folded that switch
out, so the job runs on Linux on every ref. generate-nightly-deltas signs and stays.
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
    def test_republish_runs_on_linux_on_every_ref(self) -> None:
        from runs_on_labels import GCP_NIGHTLY_LINUX, resolve_labels  # noqa: PLC0415

        route = re.search(r"^    runs-on: (.*)$", job_block("republish-nightly-deltas"), re.M).group(1)
        # Every label the route can pick in manaflow-ai, on any ref and any variable setting: the Linux nightly label
        # only, so no setting puts the job back on a signer Mac.
        self.assertEqual(resolve_labels(route), {GCP_NIGHTLY_LINUX})
        self.assertNotIn("glaeda-trusted-next-signing", route)
        self.assertNotIn("vars.", route)

    def test_generate_stays_on_signer(self) -> None:
        runs_on = re.search(r"^    runs-on: (.*)$", job_block("generate-nightly-deltas"), re.M).group(1)
        self.assertIn("glaeda-trusted-next-signing", runs_on)
        self.assertNotIn("NIGHTLY_NEXT_REPUBLISH_ON_SIGNER", runs_on)

    def test_note_exists_and_is_linked(self) -> None:
        self.assertTrue(NOTE.exists())
        self.assertIn(NOTE.name, job_block("republish-nightly-deltas"))


if __name__ == "__main__":
    unittest.main()
