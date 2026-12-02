"""The cmux-tui build jobs that timed out on lane-host runners ask for a pool VM (docs/ci/cmux-next-workflow-notes/
2026-11-29-lane-host-heavy.md): bare `cmux-fleet-linux-x64` also starts on fs-agent-lane lhr runners, which starve a long build
to its timeout."""
import re
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
HEAVY = {"cloud-journey-pr.yml": ("journey", "seed"), "cloudflare-relay.yml": ("cloudflare-relay",),
         "migrate-journey-pr.yml": ("migrate",)}


class LaneHostHeavyJobs(unittest.TestCase):
    def test_each_heavy_job_asks_for_a_pool_vm(self):
        for name, ids in HEAVY.items():
            jobs = yaml.safe_load((ROOT / ".github/workflows" / name).read_text(encoding="utf-8"))["jobs"]
            for job_id in ids:
                with self.subTest(f"{name}#{job_id}"):
                    runs_on = str(jobs[job_id]["runs-on"])
                    self.assertIn("""fromJSON('["cmux-fleet-linux-x64","cmux-has-netem"]')""", runs_on)
                    self.assertNotRegex(runs_on, r"'cmux-fleet-linux-x64' }}")


if __name__ == "__main__":
    unittest.main()
