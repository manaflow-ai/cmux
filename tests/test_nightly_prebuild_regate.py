#!/usr/bin/env python3
"""Detector: nightly-next-prebuild asks its gate again right before the cmux-tui tree wait.

Run 48351372508 (2026-12-09): nightly-next-one stopped waiting for the prebuild at 16:50:44Z and compiled itself,
but the prebuild still waited on an unpublished tree in "Bundle the cmux-tui client" until its 45 min limit
cancelled it (docs/ci/nightly-workflow-notes/2026-12-09-prebuild-regate.md). This fails when the second gate step
is dropped, moved after the bundle step, or stops running prebuild-gate.sh, and when the bundle, pack or upload
steps stop honouring LEFT_SLOT, which is how the gate skips them.
"""
from __future__ import annotations

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/nightly.yml"
REGATE = "Stop when nightly-next-one stopped waiting for this prebuild"


def job(text: str, name: str) -> str:
    start = text.index(f"\n  {name}:\n")
    nxt = re.search(r"\n  [A-Za-z0-9_-]+:\n", text[start + 1:])
    return text[start:start + 1 + nxt.start()] if nxt else text[start:]


def resolve_aliases(text: str, step: str) -> str:
    """Expand `*name` scalar aliases with the `&name VALUE` they point to, so an `if: *left-slot` reads as its
    condition (cmux#84142 moved the repeated `${{ !env.LEFT_SLOT }}` into one anchor to shrink nightly.yml)."""
    anchors = dict(re.findall(r"&([A-Za-z0-9_-]+) ([^\n]+)", text))
    return re.sub(r"\*([A-Za-z0-9_-]+)$", lambda m: anchors.get(m.group(1), m.group(0)), step, flags=re.M)


def anchor_step(text: str, anchor: str) -> str:
    start = text.index(f"- &{anchor}\n")
    nxt = re.search(r"\n      - ", text[start + 1:])
    return text[start:start + 1 + nxt.start()]


class PrebuildRegate(unittest.TestCase):
    def setUp(self) -> None:
        self.text = WORKFLOW.read_text()
        self.prebuild = job(self.text, "nightly-next-prebuild")

    def test_the_gate_runs_again_right_before_the_bundle_step(self) -> None:
        self.assertIn(REGATE, self.prebuild)
        regate = self.prebuild.index(REGATE)
        bundle = self.prebuild.index("- *x46\n")
        self.assertLess(regate, bundle, "the second gate must run before the tree wait")
        between = self.prebuild[regate:bundle]
        self.assertIn("run: bash scripts/ci/nightly-steps/prebuild-gate.sh", between)
        self.assertNotRegex(between, r"\n      - (?!\*x46)", "no step sits between the second gate and the bundle step")
        self.assertEqual(self.prebuild.count("scripts/ci/nightly-steps/prebuild-gate.sh"), 2, "the first gate stays too")

    def test_left_slot_skips_the_bundle_pack_and_upload(self) -> None:
        self.assertIn("!env.LEFT_SLOT", anchor_step(self.text, "x46"))
        for name in ("Pack the prebuilt app", "Upload the prebuilt app"):
            step = self.prebuild[self.prebuild.index(f"- name: {name}"):]
            self.assertIn("!env.LEFT_SLOT", resolve_aliases(self.text, step.split("\n      - ", 1)[0]), name)

    def test_the_gate_writes_left_slot(self) -> None:
        source = (ROOT / "scripts/ci/nightly_prebuild.py").read_text()
        self.assertIn('handle.write("LEFT_SLOT=1\\n")', source)


if __name__ == "__main__":
    unittest.main()
