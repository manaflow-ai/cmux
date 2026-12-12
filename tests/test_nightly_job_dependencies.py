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


if __name__ == "__main__":
    unittest.main()
