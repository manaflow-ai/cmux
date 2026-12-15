"""The classic nightly keeps independent work off the merge-to-publish path."""

import unittest

from test_classic_nightly_job_conditions import load, needs_of


class NightlyJobDependencies(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.jobs = load("nightly.yml")["jobs"]

    def test_signing_queue_check_can_overlap_the_build(self):
        self.assertEqual(needs_of(self.jobs["pick-classic-sign-runner"]), ["decide"])

    def test_prepare_checks_availability_after_the_build_releases_its_runner(self):
        self.assertIn("build-nightly-app", needs_of(self.jobs["pick-classic-prepare-runner"]))

    def test_consumers_keep_their_direct_dependencies(self):
        for job, required in {
            "prepare-nightly-variant": {"build-nightly-app", "pick-classic-sign-runner", "pick-classic-prepare-runner"},
            "build-sign-notarize-nightly": {"decide", "build-nightly-app", "prepare-nightly-variant", "pick-classic-sign-runner"},
            "verify-signed-nightly": {"decide", "build-nightly-app", "prepare-nightly-variant", "pick-classic-sign-runner"},
            "publish-nightly": {"decide", "build-nightly-app", "build-sign-notarize-nightly", "verify-signed-nightly"},
        }.items():
            with self.subTest(job=job):
                self.assertFalse(required.difference(needs_of(self.jobs[job])))


    def test_remote_daemon_attestation_is_off_build_nightly_app_and_off_publish_path(self):
        build_steps = [s.get("name", "") for s in self.jobs["build-nightly-app"]["steps"]]
        self.assertNotIn("Attest immutable SSH daemon assets", build_steps)
        self.assertNotIn("Pause before attesting again", build_steps)
        self.assertNotIn("Attest immutable SSH daemon assets (again)", build_steps)

        job = self.jobs["attest-nightly-remote-daemon"]
        self.assertEqual(needs_of(job), ["decide", "build-nightly-app"])
        self.assertTrue(job.get("continue-on-error"))
        self.assertNotIn("macos", str(job.get("runs-on", "")).lower())
        for step in job["steps"]:
            run = str(step.get("run", ""))
            self.assertNotIn("sleep 900", run)
            self.assertNotIn("gh_budget_wait", run)
        for name, consumer in self.jobs.items():
            self.assertNotIn("attest-nightly-remote-daemon", needs_of(consumer), name)

if __name__ == "__main__":
    unittest.main()
