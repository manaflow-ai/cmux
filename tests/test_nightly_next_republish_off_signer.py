"""republish-nightly-deltas runs on the Linux publisher label on nightly-next, off the signer Macs.

Measured 2026-11-29: the post-publish tail held a signer Mac about 35 minutes per build, so the next build's
signer picker found "no signer is free". republish-nightly-deltas only uploads to R2 and the feed; vars
NIGHTLY_NEXT_REPUBLISH_ON_SIGNER == 'on' restores the signer route. generate-nightly-deltas signs and stays.
"""
from __future__ import annotations

import re
import unittest
from pathlib import Path

import workflow_jobs

WORKFLOW = Path(__file__).resolve().parents[1] / ".github/workflows/nightly.yml"
NOTE = Path(__file__).resolve().parents[1] / "docs/ci/nightly-workflow-notes/2026-11-30-republish-nightly-deltas-off-signer.md"


def job_block(name: str) -> str:
    text = WORKFLOW.read_text()
    match = re.search(rf"^  {re.escape(name)}:\n(.*?)(?=^  [A-Za-z0-9_-]+:\n)", text, re.S | re.M)
    assert match, name
    return match.group(1)


def runs_on(name: str) -> str:
    """The job's runs-on as GitHub reads it: nightly.yml writes a runs-on it repeats once, as a YAML anchor, and
    the other jobs alias it (`runs-on: *shared-runs-on-13`; #73982), so the line itself may name no label."""
    return workflow_jobs.jobs(WORKFLOW)[name]["runs-on"]


class RepublishOffSigner(unittest.TestCase):
    def test_nightly_next_route_prefers_linux_with_off_switch(self) -> None:
        runs_on = re.search(r"^    runs-on: (.*)$", job_block("republish-nightly-deltas"), re.M).group(1)
        linux = runs_on.index("vars.NIGHTLY_NEXT_REPUBLISH_ON_SIGNER != 'on' && 'cmux-gcp-nightly-jit-x64'")
        self.assertLess(linux, runs_on.index("'glaeda-trusted-next-signing'"))

    def test_generate_stays_on_signer(self) -> None:
        route = runs_on("generate-nightly-deltas")
        self.assertIn("glaeda-trusted-next-signing", route)
        self.assertNotIn("NIGHTLY_NEXT_REPUBLISH_ON_SIGNER", route)

    def test_note_exists_and_is_linked(self) -> None:
        self.assertTrue(NOTE.exists())
        self.assertIn(NOTE.name, job_block("republish-nightly-deltas"))


if __name__ == "__main__":
    unittest.main()
