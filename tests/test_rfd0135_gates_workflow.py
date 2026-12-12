#!/usr/bin/env python3
"""The RFD 0135 gates workflow never starts a high-memory gate leg that skips its gate.

Nightly 48514494397 (2026-12-10), gates (move): "No space left on device" building acpmux on its owned slot, after
failing the same way on 12-08 and 12-09 (48270611310, 48159884662). The owned runner sizes a slot's disk image from
the job key's own disk rows (cmux-ci owned_elastic_runners.py slot_allotment; cmuxterm-hq handbook
runner-disk-cap-sized-for-a-different-job). Every pull request run started the move leg, checked out and set up,
then skipped its gate step, so the key's rows read 1.6-4.7 GiB and the nightly's real build (25+ GiB, as the
lid-close and phone legs read) got an image sized for a skip. A pull request (or a dispatch without the matrix)
now leaves the move leg out of the matrix, so the key records only runs that build.

The gate step also builds with CARGO_INCREMENTAL=0: a one-shot CI build never reuses the incremental folder, which
is a large share of a debug target's disk.
"""
from __future__ import annotations

import pathlib
import re
import unittest

WF = pathlib.Path(__file__).resolve().parent.parent / ".github/workflows/rfd0135-gates.yml"


def gates_job(text: str) -> str:
    m = re.search(r"^  gates:\n(.*?)(?=^  \S)", text, re.S | re.M)
    assert m, "no gates job"
    return m.group(1)


class GatesWorkflow(unittest.TestCase):
    def setUp(self) -> None:
        self.job = gates_job(WF.read_text())

    def test_move_leg_left_out_where_its_gate_is_skipped(self) -> None:
        m = re.search(r"^        gate: (.+)$", self.job, re.M)
        self.assertIsNotNone(m, "no matrix gate line")
        line = m.group(1)
        self.assertNotEqual(line.strip(), "[lid-close, move, phone]",
                            "a static matrix starts the move leg on pull requests, where its gate is skipped")
        self.assertIn("pull_request", line)
        self.assertIn("inputs.move_matrix", line)
        self.assertRegex(line, r"'\[\"lid-close\",\s*\"phone\"\]'")
        self.assertRegex(line, r"'\[\"lid-close\",\s*\"move\",\s*\"phone\"\]'")

    def test_gate_step_builds_without_incremental(self) -> None:
        step = re.search(r"- name: Gate \$\{\{ matrix\.gate \}\}\n(.*?)(?=\n      - )", self.job, re.S)
        self.assertIsNotNone(step)
        self.assertRegex(step.group(1), r'CARGO_INCREMENTAL: "0"')


if __name__ == "__main__":
    unittest.main()
