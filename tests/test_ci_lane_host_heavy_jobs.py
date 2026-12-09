"""The cmux-tui build jobs that timed out on lane-host runners ask for a pool VM (docs/ci/cmux-next-workflow-notes/
2026-11-29-lane-host-heavy.md): bare `cmux-fleet-linux-x64` also starts on fs-agent-lane lhr runners, which starve a long build
to its timeout. A job that runs docker asks for one too: an lhr runner is a container with no docker (2026-11-29
backend.yml deploy-development, "Unable to locate executable file: docker", runs 46261470087, 46264312851, 46270327448)."""
import glob
import re
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
HEAVY = {"cloud-journey-pr.yml": ("journey", "seed"), "cloudflare-relay.yml": ("cloudflare-relay",),
         "migrate-journey-pr.yml": ("migrate",)}
POOL_ASK = """fromJSON('["cmux-fleet-linux-x64","cmux-has-netem"]')"""
BARE = re.compile(r"'cmux-fleet-linux-x64' }}|^cmux-fleet-linux-x64$")
DOCKER_RUN = re.compile(r"(^|[\s;&|(])docker\s+(build|run|buildx|compose|push|pull|login|load|image)")


def uses_docker(job: dict) -> bool:
    return any("docker/" in str(s.get("uses", "")) or DOCKER_RUN.search(str(s.get("run", "")))
               for s in job.get("steps") or [] if isinstance(s, dict))


class LaneHostHeavyJobs(unittest.TestCase):
    def test_each_heavy_job_asks_for_a_pool_vm(self):
        for name, ids in HEAVY.items():
            jobs = yaml.safe_load((ROOT / ".github/workflows" / name).read_text(encoding="utf-8"))["jobs"]
            for job_id in ids:
                with self.subTest(f"{name}#{job_id}"):
                    runs_on = str(jobs[job_id]["runs-on"])
                    self.assertIn("""fromJSON('["cmux-fleet-linux-x64","cmux-has-netem"]')""", runs_on)
                    self.assertNotRegex(runs_on, r"'cmux-fleet-linux-x64' }}")

    def test_no_docker_job_runs_on_the_bare_fleet_label(self):
        seen = 0
        for path in sorted(glob.glob(str(ROOT / ".github/workflows/*.yml"))):
            jobs = (yaml.safe_load(Path(path).read_text(encoding="utf-8")) or {}).get("jobs") or {}
            for job_id, job in jobs.items():
                if not isinstance(job, dict) or not uses_docker(job):
                    continue
                seen += 1
                with self.subTest(f"{Path(path).name}#{job_id}"):
                    self.assertIsNone(BARE.search(str(job.get("runs-on", ""))),
                                      f"runs docker on bare cmux-fleet-linux-x64; ask for {POOL_ASK}")
        self.assertGreater(seen, 5, "the docker-step scan found the deploy jobs")


    def test_backend_staging_deploy_uses_ephemeral_docker_runner(self):
        jobs = yaml.safe_load((ROOT / ".github/workflows/backend.yml").read_text(encoding="utf-8"))["jobs"]
        runs_on = str(jobs["deploy-staging"]["runs-on"])
        self.assertIn("nscloud-ubuntu-24.04-amd64-8x32", runs_on)
        self.assertNotIn("cmux-has-netem", runs_on)

if __name__ == "__main__":
    unittest.main()
