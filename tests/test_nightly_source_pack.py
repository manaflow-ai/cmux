#!/usr/bin/env python3
"""The one-job nightly source shelf is populated before the long Release build."""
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
    def test_one_job_source_is_packed_and_uploaded_before_release(self) -> None:
        workflow = yaml.safe_load(inline_scripts(WORKFLOW.read_text(encoding="utf-8")))
        steps = workflow["jobs"]["nightly-next-one"]["steps"]
        names = [str(step.get("name") or "") for step in steps]
        pack = names.index("Pack the one-job build source for the shelf")
        upload = names.index("Upload the one-job build source for the shelf")
        release = names.index("Build nightly app (Release)")

        self.assertLess(pack, release)
        self.assertLess(upload, release)
        self.assertEqual(steps[pack].get("id"), "one-source-pack")
        self.assertEqual(steps[upload].get("id"), "one-source-upload")
        self.assertIn("nightly-source.sh pack", steps[pack].get("run", ""))
        self.assertIn("needs.resolve-nightly-cmux-tui-client.outputs.build_sha", steps[pack].get("run", ""))
        self.assertEqual(
            (steps[upload].get("with") or {}).get("name"),
            "nightly-source-${{ needs.resolve-nightly-cmux-tui-client.outputs.build_sha }}",
        )
        self.assertEqual((steps[upload].get("with") or {}).get("if-no-files-found"), "error")


if __name__ == "__main__":
    unittest.main()
