#!/usr/bin/env python3
"""A stalled Release compile cannot hold nightly-next's push slot.

The signer's timeout-minutes (300) covers Apple's notarization wait and the publish lease's wait, so a compile that
stalled in it held nightly-next's push slot, and every nightly behind it, for up to five hours. Run 43673773157 on
2026-11-15: "Build nightly app (Release)" on the second signer Mac ran 80+ minutes against 6-19 minute one-job builds
on the signer mini. The signer takes the builder's app or stops; only nightly-next-build compiles (RFD 0217).
"""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tests"))

import workflow_jobs  # noqa: E402

WORKFLOW = ROOT / ".github/workflows/nightly.yml"
STEP = "Build nightly app (Release)"
# Two cold builds (app-build-release.sh retries once on a compilation cache failure) fit; hours do not.
MAX_MINUTES = 90


class NightlyNextBuildStepBoundTest(unittest.TestCase):
    def test_the_signer_stops_without_a_prebuilt_app_and_never_compiles(self):
        steps = workflow_jobs.jobs(WORKFLOW)["nightly-next-one"]["steps"]
        stop = next(s for s in steps if s.get("name", "").startswith("Stop when no prebuilt app arrived"))
        self.assertFalse(stop.get("continue-on-error"))
        self.assertIn("exit 1", stop["run"])
        self.assertEqual(stop["if"], "(inputs.nightly_next_unsigned_run == '') && "
                         "steps.nightly-product.outputs.hit != 'true' && !env.LEFT_SLOT")
        self.assertEqual([s for s in steps if s.get("name") == STEP], [])

    def test_the_builder_release_build_is_bounded(self):
        job = workflow_jobs.jobs(WORKFLOW)["nightly-next-build"]
        steps = [step for step in job["steps"] if isinstance(step, dict) and step.get("name") == STEP]
        self.assertEqual(len(steps), 1, f"nightly-next-build has one {STEP!r} step")
        bound = steps[0].get("timeout-minutes")
        self.assertIsInstance(bound, int, f"nightly-next-build {STEP!r} needs its own literal timeout-minutes")
        self.assertGreater(bound, 0)
        self.assertLessEqual(bound, MAX_MINUTES)
        self.assertLessEqual(bound, int(job["timeout-minutes"]))


if __name__ == "__main__":
    unittest.main()
