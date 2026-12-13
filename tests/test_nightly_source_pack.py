#!/usr/bin/env python3
"""The Nightly App Store shelf can check out one-job builds independently."""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/nightly.yml"
sys.path.insert(0, str(ROOT / "tests"))

from nightly_workflow_text import inline_scripts  # noqa: E402


class NightlySourcePackTests(unittest.TestCase):
    def test_shelf_checkout_does_not_depend_on_signing(self) -> None:
        jobs = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))["jobs"]
        resolver = "resolve-nightly-cmux-tui-client"
        shelf = jobs["check-nightly-app-store-shelf"]
        self.assertEqual(shelf["needs"], ["decide", resolver])

        steps = {step.get("id"): step for step in shelf["steps"]}
        self.assertIn(f"needs.{resolver}.outputs.source_artifact != ''", steps["nightly-source-get-first"]["if"])
        self.assertEqual(steps["shelf-checkout"]["if"], "steps.nightly-source.outputs.ok != 'true'")
        self.assertEqual(
            steps["shelf-checkout"]["with"]["ref"],
            f"${{{{ needs.{resolver}.outputs.build_sha }}}}",
        )

    def test_one_job_signer_does_not_publish_a_source_pack(self) -> None:
        workflow = inline_scripts(WORKFLOW.read_text(encoding="utf-8"))
        steps = yaml.safe_load(workflow)["jobs"]["nightly-next-one"]["steps"]
        for step in steps:
            with self.subTest(step=step.get("name")):
                self.assertNotIn("nightly-source.sh pack", step.get("run", ""))
                self.assertFalse((step.get("with", {}).get("name") or "").startswith("nightly-source-"))


if __name__ == "__main__":
    unittest.main()
