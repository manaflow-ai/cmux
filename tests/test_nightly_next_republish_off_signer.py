"""republish-nightly-deltas runs on the Linux publisher label on nightly-next, off the signer Macs.

Measured 2026-11-29: the post-publish tail held a signer Mac about 35 minutes per build, so the next build's
signer picker found "no signer is free". republish-nightly-deltas only uploads to R2 and the feed; vars
NIGHTLY_NEXT_REPUBLISH_ON_SIGNER == 'on' restores the signer route. generate-nightly-deltas signs and stays.
"""
from __future__ import annotations

import re
import unittest
from pathlib import Path

WORKFLOW = Path(__file__).resolve().parents[1] / ".github/workflows/nightly.yml"
# The job links its note by name. This test does not read docs/: guard-group tests skip on a docs-only pull request
# (tests/test_ci_docs_only_prs.py), so a docs read here would go unchecked.
NOTE_NAME = "2026-11-30-republish-nightly-deltas-off-signer.md"


def job_block(name: str) -> str:
    text = WORKFLOW.read_text()
    match = re.search(rf"^  {re.escape(name)}:\n(.*?)(?=^  [A-Za-z0-9_-]+:\n)", text, re.S | re.M)
    assert match, name
    return match.group(1)


class RepublishOffSigner(unittest.TestCase):
    def test_nightly_next_route_prefers_linux_with_off_switch(self) -> None:
        runs_on = re.search(r"^    runs-on: (.*)$", job_block("republish-nightly-deltas"), re.M).group(1)
        linux = runs_on.index("vars.NIGHTLY_NEXT_REPUBLISH_ON_SIGNER != 'on' && 'cmux-gcp-nightly-jit-x64'")
        self.assertLess(linux, runs_on.index("'glaeda-trusted-next-signing'"))

    def test_generate_stays_on_signer(self) -> None:
        runs_on = re.search(r"^    runs-on: (.*)$", job_block("generate-nightly-deltas"), re.M).group(1)
        self.assertIn("glaeda-trusted-next-signing", runs_on)
        self.assertNotIn("NIGHTLY_NEXT_REPUBLISH_ON_SIGNER", runs_on)

    def test_note_is_linked(self) -> None:
        self.assertIn(NOTE_NAME, job_block("republish-nightly-deltas"))


if __name__ == "__main__":
    unittest.main()
