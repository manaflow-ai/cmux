#!/usr/bin/env python3
"""A change that moves a wire file's source runs the wire file check on its landing head.

#87995, #87048 and #88782 each changed what acpmux speaks and left cmux-tui/spec/wire/acpmux.json, the compat surface
or the feature table behind. The steps that check them are not land gates, and #87048's file routed none of them.
"""

from __future__ import annotations

import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import ci_steps  # noqa: E402

STEP = "wire-files-landing"
A = "cmux-tui/crates/acpmux/"
# The files of each pull request that moved the wire.
CULPRITS = {
    "#87995": [A + "spec/acpmux-protocol.json", A + "src/protocol/params.rs"],
    "#87048": [A + "src/server/requests/initialize.rs", A + "src/hub/auto_resume.rs"],
    "#88782": [A + "src/capabilities.rs", A + "src/hub_carrier_pipe_host.rs"],
}


class WireFilesLandingTest(unittest.TestCase):
    def setUp(self) -> None:
        self.table = ci_steps.load()

    def test_each_culprit_runs_it_at_its_landing_head(self) -> None:
        for name, paths in CULPRITS.items():
            with self.subTest(name):
                self.assertIn(STEP, ci_steps.controller_land_gates(self.table, paths))

    def test_other_changes_do_not_pay_for_it(self) -> None:
        for path in ("docs/x.md", "cmux-tui/Cargo.lock", A + "src/hub/auto_resume.rs", A + "src/agent.rs"):
            with self.subTest(path):
                self.assertNotIn(STEP, ci_steps.controller_land_gates(self.table, [path]))

    def test_it_judges_only_what_the_change_adds(self) -> None:
        self.assertIn(f"new_red_only.sh {STEP} -- ", self.table.steps[STEP].run)


if __name__ == "__main__":
    unittest.main()
