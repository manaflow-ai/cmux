"""republish-nightly-deltas runs on the Linux publisher label on nightly-next, off the signer Macs.

Measured 2026-11-29: the post-publish tail held a signer Mac about 35 minutes per build, so the next build's
signer picker found "no signer is free". republish-nightly-deltas only uploads to R2 and the feed; vars
NIGHTLY_NEXT_REPUBLISH_ON_SIGNER == 'on' restores the signer route. generate-nightly-deltas signs the appcast with
the Sparkle key, so it stays on an owned trusted Mac: since #78425 the nightly-only pool, not the signer.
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

    def test_generate_stays_on_an_owned_trusted_mac(self) -> None:
        # It holds the Sparkle EdDSA key, so every label it can take in manaflow-ai is an owned glaeda Mac:
        # the signer, or (#78425) the nightly-only pool. Never a rented, shared or re-run spill label.
        block = job_block("generate-nightly-deltas")
        runs_on = re.search(r"^    runs-on: (.*)$", block, re.M).group(1)
        alias = re.fullmatch(r"\*([\w-]+)", runs_on.strip())
        if alias:  # nightly.yml shares repeated runs-on values as YAML anchors (#73944's size cut)
            runs_on = re.search(rf"runs-on: &{re.escape(alias.group(1))} (.*)$", WORKFLOW.read_text(), re.M).group(1)
        self.assertNotIn("NIGHTLY_NEXT_REPUBLISH_ON_SIGNER", runs_on)
        self.assertNotIn("run_attempt", runs_on)
        fork, sep, ours = runs_on.partition("github.repository_owner != 'manaflow-ai' && ")
        self.assertTrue(sep, runs_on)
        ours = ours.split("||", 1)[1]  # past the fork's hosted label
        labels = re.findall(r"'([^']+)'", ours)
        self.assertTrue(labels, runs_on)
        for label in labels:
            self.assertIn(label, ("glaeda-trusted-next-signing", "glaeda-nightly-only-m4pro"), runs_on)
        self.assertNotRegex(ours, r"nscloud-|blacksmith|cmux-need-|ubuntu-|macos-")
        # The key still comes only through the release environment.
        self.assertRegex(block, r"(?m)^    environment: .*release")
        self.assertIn("SPARKLE_NEXT_PRIVATE_KEY", block)

    def test_note_exists_and_is_linked(self) -> None:
        self.assertTrue(NOTE.exists())
        self.assertIn(NOTE.name, job_block("republish-nightly-deltas"))


if __name__ == "__main__":
    unittest.main()
