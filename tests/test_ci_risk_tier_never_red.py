"""Every step of the agent `risk evidence` job is continue-on-error, so the check never goes red.

Leo, 2026-11-30: "dude stop having the risk evidence gate" (cmux#69412 made the grade, label and takeback steps
warn; this keeps the rest, the classifier checkout fallback and the base history fetch among them, from failing it).
"""

from __future__ import annotations

import unittest
from pathlib import Path

import yaml

WORKFLOW = Path(__file__).resolve().parents[1] / ".github" / "workflows" / "risk-tier.yml"


class RiskEvidenceNeverRed(unittest.TestCase):
    def test_every_evidence_step_is_continue_on_error(self) -> None:
        steps = yaml.safe_load(WORKFLOW.read_text())["jobs"]["evidence"]["steps"]
        self.assertTrue(steps)
        red = [s.get("name") or s.get("run") or s.get("uses") for s in steps if s.get("continue-on-error") is not True]
        self.assertEqual(red, [], f"steps that can turn risk evidence red: {red}")


if __name__ == "__main__":
    unittest.main()
