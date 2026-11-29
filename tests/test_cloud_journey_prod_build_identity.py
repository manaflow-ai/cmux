#!/usr/bin/env python3
"""The journey's cmux-tui builds take their identity from the checkout, and the ancestry gate's fetch skips submodules.

Run 46208847580 (and again 46239865553, after #66489 dropped #66198's lines): the gate's feat-cmux-next fetch recursed
into the ghostty submodule ("upload-pack: not our ref"), the runner's git-mirror fallback emptied the checkout's refs,
and cmux-build-identity's build.rs panicked on `git rev-parse HEAD`. Both builds pin CMUX_TUI_BUILD_COMMIT from their
actions/checkout step, so git state a later fetch disturbs cannot fail the build.
"""
from pathlib import Path
import unittest

WORKFLOW = Path(__file__).resolve().parents[1] / ".github/workflows/cloud-journey-prod.yml"


class BuildIdentityTest(unittest.TestCase):
    def setUp(self):
        self.lines = [l.strip() for l in WORKFLOW.read_text().splitlines()]

    def test_gate_fetch_skips_submodules(self):
        fetches = [l for l in self.lines if l.startswith("fetch ") and "feat-cmux-next" not in l]
        gate = [l for l in self.lines if l.startswith("fetch --quiet --no-tags")]
        self.assertTrue(gate, "the ancestry gate's fetch line is missing")
        for line in gate + fetches:
            self.assertIn("--no-recurse-submodules", line)

    def test_both_builds_pin_the_checkout_commit(self):
        for step in ("journey-checkout", "preclaim-checkout"):
            self.assertIn(f"id: {step}", self.lines)
            self.assertIn(f"CMUX_TUI_BUILD_COMMIT: ${{{{ steps.{step}.outputs.commit }}}}", self.lines)


if __name__ == "__main__":
    unittest.main()
