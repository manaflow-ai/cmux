"""step_owners places a log whose runner job-hook steps ("Set up runner", "Complete runner") share a second with the
step beside them (refused with "does not map one to one onto its steps")."""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import failed_steps_log as fsl  # noqa: E402


class RunnerHookSteps(unittest.TestCase):
    """A self-hosted runner's job hooks are steps of the jobs API ("Set up
    runner", "Complete runner") that no workflow names; their `Run '/opt/runner/hook.sh'` headers share a second with the
    step beside them. The log was refused ("does not map one to one onto its steps") and every red of its job with it."""

    def test_a_log_with_the_hook_steps_places_each_line_by_its_step(self):
        def step(n, name, conclusion, start, end):
            return {"number": n, "name": name, "status": "completed", "conclusion": conclusion,
                    "started_at": f"2026-12-06T11:55:{start:02d}Z", "completed_at": f"2026-12-06T11:55:{end:02d}Z"}
        job = {"steps": [step(1, "Set up job", "success", 12, 13), step(2, "Set up runner", "success", 13, 13),
                         step(3, "Run actions/checkout@v4", "success", 13, 19), step(4, "fleet config", "success", 19, 20),
                         step(5, "sweeps", "failure", 20, 30), step(6, "Post Run actions/checkout@v4", "success", 30, 30),
                         step(7, "Complete runner", "success", 30, 31), step(8, "Complete job", "success", 31, 31)]}
        log = "\n".join([
            "2026-12-06T11:55:12.1000000Z Current runner version: '2.338.2'",
            "2026-12-06T11:55:13.1000000Z Complete job name: tests",
            "2026-12-06T11:55:13.3000000Z ##[group]Run '/opt/runner/fork-guard.sh'",
            "2026-12-06T11:55:13.3100000Z hook ran",
            "2026-12-06T11:55:13.4000000Z ##[group]Run actions/checkout@v4",
            "2026-12-06T11:55:18.0000000Z checkout done",
            "2026-12-06T11:55:19.2000000Z ##[group]Run curl release",
            "2026-12-06T11:55:20.6000000Z ##[group]Run sweeps",
            "2026-12-06T11:55:20.7000000Z the sweep's own line",
            "2026-12-06T11:55:29.0000000Z ##[error]test_x.py: T.test_y",
            "2026-12-06T11:55:29.5000000Z ##[error]Process completed with exit code 1.",
            "2026-12-06T11:55:30.0100000Z Post job cleanup.",
            "2026-12-06T11:55:30.2000000Z ##[group]Run '/opt/runner/job-completed.sh'",
            "2026-12-06T11:55:31.0000000Z Cleaning up orphan processes"])

        class Names(dict):
            headers = {3: ("Run actions/checkout@v4", True, True), 4: ("Run curl", False, True),
                       5: ("Run sweeps", True, True), 6: ("Post job cleanup.", True, True)}
        names = Names({3: False, 4: True, 5: True, 6: False})
        owners = fsl.step_owners(job, log, step_names=names)
        self.assertNotIn(fsl.AMBIGUOUS, {status for _, _, status in owners})
        self.assertEqual({"the sweep's own line"},
                         {line.split("Z ", 1)[1] for line, _, status in owners
                          if status == fsl.FAILED and "own line" in line})


    def test_a_header_with_a_masked_secret_still_fits_its_step(self):
        """cmux-infra#966's 'tests' (job 146258575090): the runner printed `Authorization: ***` in the header of a step
        whose script reads `Authorization: Bearer $GH_TOKEN`; no header fit, and the log was refused."""
        self.assertTrue(fsl._header_fits('Run curl -H "Authorization: ***" "https://x"',
                                         'Run curl -H "Authorization: Bearer $GH_TOKEN" "https://x"', True))
        self.assertFalse(fsl._header_fits('Run curl -H "Authorization: ***" "https://y"',
                                          'Run curl -H "Authorization: Bearer $GH_TOKEN" "https://x"', True))
        self.assertFalse(fsl._header_fits("Run ***", "Run ", True))
        self.assertFalse(fsl._header_fits("Run set -e", "Run set -x", True))


if __name__ == "__main__":
    unittest.main()
