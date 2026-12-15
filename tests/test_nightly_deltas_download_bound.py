#!/usr/bin/env python3
"""Every artifact download in a nightly delta job has its own bound (timeout-minutes).

rc/v2.0.0 run 49401538246 (2026-12-15): generate-nightly-deltas (universal) sat 33 min in "Download published
variant" (05:46:05Z to 06:19:16Z) on a signer runner, while arm64 and x86_64 took 2 to 2.5 min for the same step,
and NEXT nightly run 49472809056's nightly-next-one waited behind it for that runner. x86_64's optional "Download
the prebuilt deltas" took 29 min. A delta job holds a signer runner, so a stalled download must end in minutes.
"""
from __future__ import annotations

from pathlib import Path
import unittest

import yaml

ROOT = Path(__file__).resolve().parents[1]
JOBS = yaml.safe_load((ROOT / ".github/workflows/nightly.yml").read_text())["jobs"]
DELTA_JOBS = ("generate-nightly-deltas",)
MAX_MINUTES = 15


class DeltaDownloadBoundTests(unittest.TestCase):
    def test_every_download_in_a_delta_job_is_bounded(self):
        for job in DELTA_JOBS:
            steps = JOBS[job]["steps"]
            downloads = [s for s in steps if "download-artifact" in str(s.get("uses") or "")]
            self.assertTrue(downloads, job)
            for step in downloads:
                with self.subTest(job=job, step=step.get("name")):
                    bound = step.get("timeout-minutes")
                    self.assertIsInstance(bound, int, f"{job}: {step.get('name')} has no timeout-minutes")
                    self.assertLessEqual(bound, MAX_MINUTES)


if __name__ == "__main__":
    unittest.main()
