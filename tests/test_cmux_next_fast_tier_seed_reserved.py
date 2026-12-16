"""The fast-tier seed workflow names a live runner for its cache job."""
# guard-inputs: .github/workflows/cmux-next-fast-tier-seed.yml
from __future__ import annotations

import sys
import json
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tests"))
import workflow_jobs  # noqa: E402
SEED = ".github/workflows/cmux-next-fast-tier-seed.yml"
SMALL = "blacksmith-6vcpu-macos-26"


class FastTierSeedReservesItsLabel(unittest.TestCase):
    def test_the_seed_runs_on_the_label_it_reserves(self):
        # #68244 retired every blacksmith-* runs-on label (.github/live-runner-labels.txt, Leo 2026-11-29: "generally
        # don't keep teh nonsense labels around anymore anywhere"): the seed's matrix now names the shared Mac runners
        # per pool, and no blacksmith label it could hold is left for a pull request job to take.
        workflow = workflow_jobs.document(ROOT / SEED)
        due = workflow_jobs.jobs(workflow)["due"]
        runners = {pool["runner"] for pool in json.loads(workflow_jobs.effective_env(workflow, due)["SEED_POOLS"])}
        live = {line.strip() for line in (ROOT / ".github/live-runner-labels.txt").read_text().splitlines()
                if line.strip() and not line.startswith("#")}
        self.assertTrue(runners, "the seed names no runner")
        self.assertLessEqual(runners, live)
        self.assertNotIn(SMALL, json.dumps(workflow))
        self.assertEqual(Path(SEED).name, "cmux-next-fast-tier-seed.yml")


if __name__ == "__main__":
    unittest.main()
