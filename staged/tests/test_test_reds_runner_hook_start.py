#!/usr/bin/env python3
"""A job the runner hook could not start (controller 503, no machine) is infra, no verdict (hq#53221)."""
import importlib.util
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[1]
# tests/script_module.py, loaded by path: one module object per script file across test files.
_script_module_spec = importlib.util.spec_from_file_location(
    "_script_module", __import__("pathlib").Path(__file__).resolve().parents[1] / "tests" / "script_module.py")
_script_module = importlib.util.module_from_spec(_script_module_spec)
_script_module_spec.loader.exec_module(_script_module)
reds = _script_module.load(ROOT / "scripts/ci/test_reds.py", "test_reds")


class RunnerHookStartInfra(unittest.TestCase):
    """hq#53221: a job the runner hook could not start (controller 503, no machine) is infra, never the PR's red."""

    log = ("##[error]cmux runner-hook: the controller refused the job's lease: controller answered 503: ci-step source "
           "not ready: try again\n##[error]Process completed with exit code 1.")

    def job(self, step):
        return {"conclusion": "failure", "steps": [{"name": step, "conclusion": "failure", "status": "completed"}]}

    def test_a_503_on_initialize_containers_is_infra(self):
        self.assertIn("runner hook", reds.lost_runner(self.job("Initialize containers"), (), self.log))

    def test_no_machine_took_the_job_is_infra(self):
        log = "cmux runner-hook: no machine took the job within 600 s; the job is re-run as infra"
        self.assertTrue(reds.lost_runner(self.job("Set up job"), (), log))

    def test_a_later_steps_failure_keeps_its_verdict(self):
        self.assertIsNone(reds.lost_runner(self.job("Run tests"), (), self.log))

    def test_a_log_without_the_refusal_keeps_its_verdict(self):
        self.assertIsNone(reds.lost_runner(self.job("Initialize containers"), (), "boom"))


if __name__ == "__main__":
    unittest.main()
