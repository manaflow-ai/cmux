"""workflow_jobs.without_ci_stable_overlay: a guard about a job's own steps reads them without the generated ci-stable
overlay step (`- &ci-infra-scripts`, RFD 0284), and never drops one that reads a secret."""

from __future__ import annotations

import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import workflow_jobs  # noqa: E402


class CiStableOverlay(unittest.TestCase):
    # Since cmux#79189 the step reads no secret: the ci-infra-overlay job fetches with the deploy key.
    OVERLAY = {"name": workflow_jobs.CI_STABLE_OVERLAY_NAME + " (vars.CI_INFRA_PIN freezes it)",
               "env": {"CI_INFRA_PIN": "${{ vars.CI_INFRA_PIN }}"}, "run": "true"}

    def test_reader_guards_see_the_same_steps_with_both_lays(self) -> None:
        work = {"run": "scripts/ci/check.sh"}
        for uses, options in (("actions/download-artifact@v4", {"pattern": "ci-infra-overlay-*", "path": "scripts/ci"}),
                              ("./.github/actions/ci-infra-lay", {"path": "scripts/ci"})):
            lay = {"name": workflow_jobs.CI_INFRA_LAY_STEP, "uses": uses, "with": options}
            with self.subTest(uses=uses):
                self.assertEqual(workflow_jobs.without_ci_infra_overlay([lay, work]), [work])

    def test_no_overlay_jobs_after_the_reusable_workflow_retires(self) -> None:
        workflows = Path(__file__).resolve().parents[1] / ".github" / "workflows"
        if (workflows / "ci-infra-overlay.yml").exists():
            self.skipTest("artifact consumers still supported during migration")
        # Read the raw jobs mapping. Filtering out the overlay would hide its reintroduction.
        offenders = [path.name for path in sorted(workflows.glob("*.y*ml"))
                     if "ci-infra-overlay" in workflow_jobs.jobs(path)]
        self.assertEqual(offenders, [], "use ./.github/actions/ci-infra-lay in reader jobs")

    def test_the_overlay_drops_out_of_order(self) -> None:
        work = {"name": "Build", "run": "make"}
        job = workflow_jobs.Job({"steps": [{"uses": "actions/checkout@x"}, self.OVERLAY, work]})
        self.assertEqual(workflow_jobs.without_ci_stable_overlay(job["steps"])[-1], work)
        self.assertEqual(workflow_jobs.job_without_ci_stable_overlay(job)["steps"][-1], work)

    def test_an_overlay_reading_a_secret_is_never_dropped(self) -> None:
        for secret in ("CI_INFRA_READ_TOKEN", "RELEASE_KEY"):
            leaky = {**self.OVERLAY, "env": {**self.OVERLAY["env"], "KEY": "${{ secrets.%s }}" % secret}}
            with self.subTest(secret=secret), self.assertRaises(AssertionError):
                workflow_jobs.without_ci_stable_overlay([leaky])


if __name__ == "__main__":
    unittest.main()
