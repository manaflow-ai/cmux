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
# A step that runs a repo script which calls docker needs docker just as much: tailnet-stable-node-move.yml's
# move job ran stable-node-vm-move.sh (`docker info`, `docker create`, ...) on the bare fleet label and failed
# "cannot reach docker" on every run from 2026-12-01 (run 47988168440). The scan follows each script path a
# `run:` names and reads its non-comment lines.
SCRIPT_DOCKER = re.compile(r"^(?!\s*#).*(^|[\s;&|(=\[])(sudo\s+(-n\s+)?)?docker\s+"
                           r"(info|run|create|exec|cp|start|build|buildx|compose|pull|push|load|image|network|volume|ps)\b",
                           re.M)
SCRIPT_REF = re.compile(r"(?:^|[\s\"'/$}])((?:[\w.-]+/)+[\w.-]+\.(?:sh|bash|py))\b")


def uses_docker(job: dict) -> bool:
    return any("docker/" in str(s.get("uses", "")) or DOCKER_RUN.search(str(s.get("run", "")))
               for s in job.get("steps") or [] if isinstance(s, dict))


def docker_scripts(job: dict) -> list[str]:
    """The repo scripts the job's run steps name that call docker, each as "path: line"."""
    found = []
    for step in job.get("steps") or []:
        if not isinstance(step, dict):
            continue
        for ref in SCRIPT_REF.finditer(str(step.get("run", ""))):
            path = ROOT / ref.group(1)
            if not path.is_file():
                continue
            hit = SCRIPT_DOCKER.search(path.read_text(encoding="utf-8", errors="replace"))
            if hit:
                found.append(f"{ref.group(1)}: {hit.group(0).strip()[:100]}")
    return found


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

    def test_no_job_on_the_bare_fleet_label_runs_a_script_that_calls_docker(self):
        scanned = 0
        for path in sorted(glob.glob(str(ROOT / ".github/workflows/*.yml"))):
            jobs = (yaml.safe_load(Path(path).read_text(encoding="utf-8")) or {}).get("jobs") or {}
            for job_id, job in jobs.items():
                if not isinstance(job, dict) or not BARE.search(str(job.get("runs-on", ""))):
                    continue
                scanned += 1
                with self.subTest(f"{Path(path).name}#{job_id}"):
                    self.assertEqual(docker_scripts(job), [],
                                     "the bare fleet label has no docker: drop the script's docker use, or, for a "
                                     f"job that runs no pull request code with secrets, ask for {POOL_ASK}")
        self.assertGreater(scanned, 5, "the scan found the bare fleet label's jobs")

    def test_the_script_scan_sees_docker_behind_a_script(self):
        job = {"steps": [{"run": "bash cmux-tui/crates/cmux-tailnet-front/testing/stable-node-vm-move.sh a b"}]}
        self.assertEqual(docker_scripts(job), [])  # the script runs every node as a process now
        self.assertTrue(SCRIPT_DOCKER.search("x\nif docker info >/dev/null; then\n"))
        self.assertTrue(SCRIPT_DOCKER.search("  sudo -n docker run --rm img\n"))
        self.assertFalse(SCRIPT_DOCKER.search("# headscale ran in docker run before\n"))
        self.assertFalse(SCRIPT_DOCKER.search("echo no docker here\n"))


if __name__ == "__main__":
    unittest.main()
