#!/usr/bin/env python3
"""scripts/measure/fleet_step_verdict.py and the fleet workflows that read a step's client log with it.

Chat move Nightly readback run 48796016727 (2026-12-11): step edbec6ea8476148ea91f3782 failed with "lease lost:
worker-a stopped renewing the step's lease" (the worker stopped answering). The client exits 1 for any failed
step, and the workflow called that "a product step failed", so a lost host became a product base red. A host or
lease fault now ends the step green and fails a separate "infra fault" step naming the host and the cause.
"""
import importlib.util
import re
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
SCRIPT = ROOT / "scripts/measure/fleet_step_verdict.py"
WORKFLOWS = ("chat-move-nightly-readback", "acpmux-harness-parity-nightly", "cloud-move-matrix", "mac-move-matrix")

LEASE_LOST = (
    "cmux-ci: step edbec6ea8476148ea91f3782 failed on worker-a: lease lost: worker-a stopped renewing the "
    "step's lease at 2026-12-11T14:03:30Z after 5m4s of running (worker unreachable or down); a step that ran is not "
    "run again from zero\n"
    "cmux-ci: revoked the step's sign-in session (a step still running loses it; a re-attached wait delivers none)\n"
    "fleet step edbec6ea8476148ea91f3782 exited 1; report: none\n"
)


def load():
    spec = importlib.util.spec_from_file_location("fleet_step_verdict", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class Verdict(unittest.TestCase):
    def setUp(self):
        self.assertTrue(SCRIPT.is_file(), f"{SCRIPT} is missing")
        self.v = load()

    def test_lease_lost_is_a_host_fault_naming_host_and_cause(self):
        fault = self.v.host_fault(LEASE_LOST)
        self.assertIsNotNone(fault)
        self.assertEqual(fault["host"], "worker-a")
        self.assertEqual(fault["step"], "edbec6ea8476148ea91f3782")
        self.assertTrue(fault["cause"].startswith("lease lost: worker-a stopped renewing"), fault)
        line = self.v.describe(fault)
        self.assertIn("worker-a", line)
        self.assertIn("lease lost", line)
        self.assertNotIn("product", line)

    def test_other_controller_host_faults(self):
        for err in ("worker lost", "lease lost: worker went away",
                    "step workspace cleanup failed: permission denied"):
            fault = self.v.host_fault(f"cmux-ci: step {'a' * 24} failed on worker-b: {err}\n")
            self.assertEqual((fault or {}).get("host"), "worker-b", err)

    def test_product_failures_stay_product(self):
        for text in ("", "fleet step abc exited 1\n",
                     f"cmux-ci: step {'b' * 24} failed on worker-a: exit status 1\n",
                     "CMR FAIL a move lost the chat (lease lost in the app's own words)\n"):
            self.assertIsNone(self.v.host_fault(text), text)

    def test_cli_exit_codes(self):
        import subprocess
        import sys
        with tempfile.TemporaryDirectory() as d:
            lost, product = Path(d, "lost.log"), Path(d, "product.log")
            lost.write_text(LEASE_LOST)
            product.write_text(f"cmux-ci: step {'c' * 24} failed on worker-a: exit status 1\n")
            r = subprocess.run([sys.executable, "-I", str(SCRIPT), str(product), str(lost)],
                               capture_output=True, text=True, timeout=30)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn("worker-a", r.stdout)
            r = subprocess.run([sys.executable, "-I", str(SCRIPT), str(product), str(Path(d, "absent.log"))],
                               capture_output=True, text=True, timeout=30)
            self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
            self.assertEqual(r.stdout, "")


class Workflows(unittest.TestCase):
    """Each fleet workflow that names a failed step a product failure first asks the verdict script."""

    def test_each_workflow_reports_a_host_fault_as_infra(self):
        for name in WORKFLOWS:
            text = (ROOT / ".github/workflows" / f"{name}.yml").read_text()
            with self.subTest(workflow=name):
                self.assertIn("/scripts/measure/fleet_step_verdict.py", text, "not in the sparse checkout")
                self.assertRegex(text, r"python3 -I scripts/measure/fleet_step_verdict\.py ")
                self.assertRegex(text, r"(?m)^\s+- name: \"?infra fault: a fleet host lost the step")
                self.assertRegex(text, r"host_fault=")
                # The infra step fails the job, with the host and cause in its annotation.
                step = re.search(r"- name: \"?infra fault: a fleet host lost the step.*?(?=\n      - |\Z)", text, re.S)
                self.assertIsNotNone(step)
                self.assertIn("::error title=infra fault::", step.group(0))
                self.assertIn("exit 3", step.group(0))


if __name__ == "__main__":
    unittest.main()
