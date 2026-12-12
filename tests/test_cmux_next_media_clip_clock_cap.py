"""The What's New clips' clock reads the tour job's real cap.

The clip step stops the clips 12 min before the tour job's timeout-minutes. It read that cap with PyYAML,
which the glaeda minis' python3 does not have, so the read failed silently and the cap fell back to 120 of
180 min: run 46220164293 (job 141213039221) logged "Job cap 120 min" and stopped at 05:14Z in the before
app's reload, an hour before its time, and every before was lost.
"""
import re
import subprocess
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/cmux-next-media.yml"


def clip_step_run() -> str:
    steps = yaml.safe_load(WORKFLOW.read_text())["jobs"]["tour"]["steps"]
    return next(s["run"] for s in steps if s.get("id") == "clips")


def cap_lines(run: str) -> str:
    start = run.index("cap=$(")
    end = run.index("TOUR_DEADLINE=", start)
    return run[start:end]


class ClipClockReadsTheTourCap(unittest.TestCase):
    def test_the_step_reads_the_cap_the_job_sets(self):
        job_cap = yaml.safe_load(WORKFLOW.read_text())["jobs"]["tour"]["timeout-minutes"]
        script = cap_lines(clip_step_run()) + 'echo "$cap"\n'
        done = subprocess.run(["bash", "-c", script], cwd=ROOT, capture_output=True, text=True, check=True, stdin=subprocess.DEVNULL)
        self.assertEqual(done.stdout.strip().splitlines()[-1], str(job_cap))
        self.assertNotIn("::warning", done.stdout)

    def test_the_cap_read_needs_no_python_module_the_minis_lack(self):
        self.assertNotRegex(cap_lines(clip_step_run()), r"\bimport\b[^\n]*\byaml\b")

    def test_a_missing_cap_says_so(self):
        lines = cap_lines(clip_step_run()).replace(".github/workflows/cmux-next-media.yml", "/dev/null")
        done = subprocess.run(["bash", "-c", lines + 'echo "$cap"\n'], cwd=ROOT, capture_output=True, text=True,
                              check=True, stdin=subprocess.DEVNULL)
        self.assertIn("::warning", done.stdout)
        self.assertEqual(done.stdout.strip().splitlines()[-1], "120")


if __name__ == "__main__":
    unittest.main()
