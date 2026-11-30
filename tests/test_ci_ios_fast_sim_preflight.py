#!/usr/bin/env python3
"""A Mac without an iOS 26 iPhone simulator hands the ios fast verdict to the retry Mac, in the same run.

cmux10s-mac-mini-glaeda-20 kept the sim-first label with no iOS 26 runtime and failed `pr pipeline / ios fast verdict`
on cmux#67616 four times (jobs 141591007192, 141603576921, 141626449123, 141634756719, 2026-11-30); each red cost a
rerun or an empty commit that could land on the same Mac. The ios-fast job's simulator preflight now moves the verdict
to ios-fast-elsewhere on retry_runs_on, which runs the same steps and posts the verdict."""
from __future__ import annotations

import os
from pathlib import Path
import subprocess
import tempfile
import unittest

import yaml

ROOT = Path(__file__).resolve().parents[1]
PREFLIGHT = ROOT / "scripts/ci/ios_fast_sim_preflight.sh"
GATE = "steps.simulator.outputs.moved != 'true'"


def pipeline() -> dict:
    return yaml.safe_load((ROOT / ".github/workflows/pr-pipeline.yml").read_text())


class Workflow(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.wf = pipeline()
        cls.jobs = cls.wf["jobs"]

    def test_the_retry_job_runs_the_same_steps_on_the_retry_mac(self) -> None:
        fast, other = self.jobs["ios-fast"], self.jobs["ios-fast-elsewhere"]
        self.assertEqual(fast["steps"], other["steps"])
        self.assertEqual(other["runs-on"], "${{ fromJSON(needs.ios-fast-runner.outputs.retry_runs_on) }}")
        self.assertEqual(other["needs"], ["ios-fast-runner", "ios-fast"])
        self.assertIn("needs.ios-fast.outputs.moved == 'true'", other["if"])
        self.assertIn("!cancelled()", other["if"])
        self.assertEqual(other["permissions"], fast["permissions"])
        self.assertEqual(other["timeout-minutes"], fast["timeout-minutes"])
        self.assertEqual(fast["outputs"]["moved"], "${{ steps.simulator.outputs.moved }}")
        self.assertEqual(other["outputs"]["verdict"], fast["outputs"]["verdict"])

    def test_the_preflight_precedes_every_paid_step_and_gates_them(self) -> None:
        steps = self.jobs["ios-fast"]["steps"]
        names = [step.get("name") for step in steps]
        at = names.index("Preflight the iOS simulator")
        self.assertEqual(names[at - 1], "Select Xcode")
        pre = steps[at]
        self.assertEqual(pre["id"], "simulator")
        self.assertEqual(pre["env"]["HAND_OFF"], "${{ github.job == 'ios-fast' }}")
        self.assertIn("ios_fast_sim_preflight.sh", pre["run"])
        for step in steps[at + 1:]:
            cond = step.get("if", "")
            # A step gated only on an earlier gated step's output skips with it.
            if any(ref in cond for ref in ("steps.xcf-key.", "steps.dd-key.", "steps.dd-restore.",
                                            "steps.xcf-fleet-restore.", "steps.xcf-r2-restore.")):
                continue
            with self.subTest(step=step.get("name")):
                self.assertIn(GATE, cond)

    def test_the_posted_verdict_prefers_the_retry_macs(self) -> None:
        value = self.wf.get("on", self.wf.get(True))["workflow_call"]["outputs"]["ios_fast_verdict"]["value"]
        self.assertTrue(value.startswith("${{ jobs.ios-fast-elsewhere.outputs.verdict || jobs.ios-fast.outputs.verdict"))


class Preflight(unittest.TestCase):
    def run_preflight(self, plan: str, *, sim_ok: bool, hand_off: bool) -> tuple[int, str, str]:
        with tempfile.TemporaryDirectory() as tmp:
            fake = Path(tmp) / "sim.py"
            fake.write_text(f"raise SystemExit({0 if sim_ok else 1})\n")
            out = Path(tmp) / "out"
            out.write_text("")
            env = {**os.environ, "PLAN": plan, "HAND_OFF": "true" if hand_off else "false",
                   "SIM_UDID": str(fake), "GITHUB_OUTPUT": str(out), "RUNNER_NAME": "mini-20"}
            done = subprocess.run(["bash", str(PREFLIGHT)], env=env, capture_output=True, text=True, cwd=ROOT)
            return done.returncode, out.read_text(), done.stdout + done.stderr

    def test_a_mac_without_the_simulator_hands_off(self) -> None:
        code, out, log = self.run_preflight('{"tests":["CmuxMobileShellTests"]}', sim_ok=False, hand_off=True)
        self.assertEqual((code, out), (0, "moved=true\n"))
        self.assertIn("mini-20", log)

    def test_the_retry_mac_without_it_fails(self) -> None:
        code, out, log = self.run_preflight('{"tests":["CmuxMobileShellTests"]}', sim_ok=False, hand_off=False)
        self.assertEqual(code, 1)
        self.assertNotIn("moved=true", out)
        self.assertIn("::error", log)

    def test_a_mac_with_the_simulator_stays(self) -> None:
        self.assertEqual(self.run_preflight('{"tests":["X"]}', sim_ok=True, hand_off=True)[:2], (0, "moved=false\n"))

    def test_no_kit_tests_need_no_simulator(self) -> None:
        self.assertEqual(self.run_preflight('{"tests":[],"app":true}', sim_ok=False, hand_off=True)[:2],
                         (0, "moved=false\n"))


if __name__ == "__main__":
    unittest.main()
