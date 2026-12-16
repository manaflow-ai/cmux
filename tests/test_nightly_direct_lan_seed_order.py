#!/usr/bin/env python3
"""The shared Nightly prebuild seeds LAN independently of GitHub artifact availability."""
import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

import yaml

import sys
sys.path.insert(0, str(Path(__file__).resolve().parent))
import workflow_jobs  # noqa: E402

ROOT = Path(__file__).resolve().parents[1]


class NightlyDirectLanSeedOrder(unittest.TestCase):
    def test_both_build_producers_seed_before_remote_upload(self):
        workflow = yaml.safe_load((ROOT / ".github/workflows/nightly.yml").read_text())
        for job in ("nightly-next-prebuild", "nightly-next-build"):
            with self.subTest(job=job):
                steps = workflow["jobs"][job]["steps"]
                seed = next(step for step in steps if step.get("name") == "Seed the direct LAN handoff")
                pack = next(step for step in steps if step.get("id") == "prebuild-pack")
                upload = next(step for step in steps if step.get("id") == "up_app")
                retry = next(step for step in steps if step.get("id") == "up_app_retry")
                self.assertLess(steps.index(pack), steps.index(seed))
                release = next(step for step in steps if step.get("id") == "release-prebuild-tree")
                self.assertLess(steps.index(seed), steps.index(release))
                self.assertLess(steps.index(release), steps.index(upload))
                self.assertEqual(upload["with"]["path"], "prebuilt-app-handoff/")
                self.assertLess(steps.index(upload), steps.index(retry))
                self.assertIn("steps.prebuild-pack.outcome == 'success'", seed["if"])
                self.assertIn("!env.LEFT_SLOT", seed["if"])
                self.assertTrue(seed["continue-on-error"])
                self.assertEqual(seed["env"]["ARTIFACT_ID"], "1")
                for name in ("EXPECTED_SHA256", "ARTIFACT_PROVIDER_DIGEST"):
                    self.assertEqual(seed["env"][name], "${{ steps.prebuild-pack.outputs.sha256 }}")
                self.assertNotIn("steps.up_app", str(seed))
                self.assertIn("steps.up_app.outcome == 'failure'", retry["if"])
                self.assertEqual(upload["with"], retry["with"])
                self.assertIn("steps.prebuild-pack.outcome == 'success'", release["if"])
                self.assertIn("!env.LEFT_SLOT", release["if"])
                self.assertTrue(release["continue-on-error"])

    def test_prebuild_releases_only_its_own_tree_before_upload(self):
        jobs = workflow_jobs.jobs(ROOT / ".github/workflows/nightly.yml")
        for job in ("nightly-next-build", "nightly-next-prebuild"):
            with self.subTest(job=job), tempfile.TemporaryDirectory() as tmp:
                steps = jobs[job]["steps"]
                checkout = next(s["with"] for s in steps
                                if s.get("name") == "Checkout publication tooling at the workflow commit")
                release = next(s for s in steps if s.get("id") == "release-prebuild-tree")
                root = Path(tmp)
                tooling = root / checkout["path"]
                tooling.mkdir()
                self.assertEqual(checkout["sparse-checkout"], "scripts")
                (tooling / "scripts").symlink_to(ROOT / "scripts")
                env = {"HOME": tmp, "PATH": os.environ["PATH"], "GITHUB_JOB": job,
                       "PUBLISH_TOOLING": workflow_jobs.effective_env(None, jobs[job])["PUBLISH_TOOLING"].replace("${{ github.workspace }}", tmp)}
                lease = root / "Library/Caches/cmux-nightly-next/one-job/build.lease"
                lease.parent.mkdir(parents=True)
                # A late release after another worker has taken the tree must leave its lease intact.
                for owner, tracking in (("producer", "producer"), ("next", "producer"), ("", "")):
                    original = json.dumps({"tracking": owner})
                    lease.write_text(original)
                    subprocess.run(["bash", "-e", "-c", release["run"]], cwd=root, check=True, timeout=10,
                                   env={**env, "RUNNER_TRACKING_ID": tracking})
                    self.assertEqual(lease.read_text(), "" if owner == "producer" else original)


if __name__ == "__main__":
    unittest.main()
