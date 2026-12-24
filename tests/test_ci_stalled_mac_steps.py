#!/usr/bin/env python3
"""Once a Mac is reported stalled (CMUX_MACHINE_STALLED, scripts/ci/overmac-shell.py), its job starts no other test step."""
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]


class StalledMacSteps(unittest.TestCase):
    def test_steps_that_run_after_a_failure_stop_on_a_stalled_mac(self):
        jobs = yaml.safe_load((ROOT / ".github/workflows/cmux-next.yml").read_text(encoding="utf-8"))["jobs"]
        checked = 0
        for job in jobs.values():
            if "overmac-shell.py" not in str(job.get("defaults")):
                continue
            for step in job["steps"]:
                if "run" in step and "shell" not in step and "!cancelled()" in str(step.get("if")):
                    self.assertIn("env.CMUX_MACHINE_STALLED != '1'", step["if"], step.get("name"))
                    checked += 1
        self.assertGreaterEqual(checked, 6)


if __name__ == "__main__":
    unittest.main()
