#!/usr/bin/env python3
"""Detector: NIGHTLY's &ci-infra-scripts overlay takes scripts/ci from cmux-infra (ci-infra/stable), never the workspace.

#79754 (2026-12-10) made the overlay copy $GITHUB_WORKSPACE/scripts/ci and .github/ci-infra.pin onto the checkouts.
That copy is the pinned scripts/ci tree (pin 12b552dc, hundreds of cmux-infra commits behind ci-infra/stable) and it
has no nightly-steps/ at all, so the overlay was a no-op: decide's sparse checkout has no .github/ci-infra.pin, the
step exited early, and `bash scripts/ci/nightly-steps/inline-01-read-the-node-pins.sh` died on exit 127
(nightly-next runs 48681289163, 48681446450). RFD 0284: CI reads cmux-infra at ci-infra/stable.
"""
from __future__ import annotations

import re
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WF = ROOT / ".github/workflows/nightly.yml"


def overlay_script() -> str:
    doc = yaml.safe_load(WF.read_text(encoding="utf-8"))
    for job in doc["jobs"].values():
        for step in job.get("steps", []) or []:
            if isinstance(step, dict) and str(step.get("name", "")).startswith("Run cmux-infra's CI scripts"):
                return step["run"]
    raise AssertionError("the &ci-infra-scripts step is gone from nightly.yml")


class OverlaySourceOutsideWorkspace(unittest.TestCase):
    def test_source_is_ci_infra_stable_not_the_workspace(self) -> None:
        run = overlay_script()
        self.assertIn("ci-infra/stable", run, "the overlay must read cmux-infra's ci-infra/stable")
        self.assertNotRegex(
            run,
            r'src="\$GITHUB_WORKSPACE/scripts/ci"',
            "copying the workspace's own scripts/ci onto itself overlays nothing",
        )
        self.assertNotIn(".github/ci-infra.pin", run, "a sparse checkout (decide) has no pin file; RFD 0284 drops it")

    def test_nightly_steps_called_in_tree_are_covered(self) -> None:
        text = WF.read_text(encoding="utf-8")
        called = sorted(set(re.findall(r"bash (?:\./)?scripts/ci/nightly-steps/([\w.-]+\.sh)", text)))
        missing = [c for c in called if not (ROOT / "scripts/ci/nightly-steps" / c).exists()]
        if missing:
            # Those scripts exist only in cmux-infra: the overlay must fetch them.
            self.assertIn("fetch", overlay_script(), f"nightly.yml calls {missing[:3]} that only cmux-infra carries")


if __name__ == "__main__":
    unittest.main()
