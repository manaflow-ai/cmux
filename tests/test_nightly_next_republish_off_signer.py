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

    def test_generate_stays_on_the_signer(self) -> None:
        # generate-nightly-deltas holds the Sparkle key: it stays on the trusted signer (#79999 undid #78425's move).
        runs_on = re.search(r"^    runs-on: (.*)$", job_block("generate-nightly-deltas"), re.M).group(1)
        alias = re.fullmatch(r"\*([\w-]+)", runs_on.strip())
        if alias:  # nightly.yml shares repeated runs-on values as YAML anchors (#73944's size cut)
            runs_on = re.search(rf"runs-on: &{re.escape(alias.group(1))} (.*)$", WORKFLOW.read_text(), re.M).group(1)
        self.assertNotIn("CI_NIGHTLY_ONLY_RUNNER", runs_on)
        self.assertIn("glaeda-trusted-next-signing", runs_on)
        self.assertNotIn("NIGHTLY_NEXT_REPUBLISH_ON_SIGNER", runs_on)

    def test_note_exists_and_is_linked(self) -> None:
        # The job keeps one `# Why: jobs/<job>.md` line; its step and key notes are linked from that file (#83375).
        self.assertTrue(NOTE.exists())
        job_notes = NOTE.parent / "jobs/republish-nightly-deltas.md"
        linked = job_block("republish-nightly-deltas") + (job_notes.read_text() if job_notes.exists() else "")
        self.assertIn(NOTE.name, linked)


if __name__ == "__main__":
    unittest.main()
