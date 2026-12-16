#!/usr/bin/env python3
"""Every nightly-sim scenario keeps its expectation, with the step scripts of the tree under test.

nightly-sim walks nightly.yml with the real decide script and drives the real scripts of the steps in
scripts/nightly-sim/sim.py DRIVEN_SCRIPTS (the slot leave, and one-job.sh `paths`, which reads decide's variants).
cmux-infra's guards run this file over feat-cmux-next with a candidate scripts/ci laid over it, so a change to
scripts/ci/nightly-steps meets nightly.yml here before it reaches ci-stable and the NIGHTLY.

Why: cmux-infra 18fbf09826 (12-10 11:56Z, "nightly-next: publish an Intel build") made decide name
["arm64","x86_64"] for nightly-next while one-job.sh `paths` takes one thin variant; every GitHub-path NIGHTLY
then failed at "Point the signing steps at the build products" (runs 48651728122, 48656228646, 48671285121,
48675782291). Replayed here with that commit's decide.cjs and one-job.sh, the normal-publish scenario fails with
the same message. Linux, no token, about 12 s.

It runs lint.py too: cmux#79754 (12-10) turned the overlay into a copy of the job's own sparse scripts/ci, and
decide, whose sparse checkout lacked inline-01-read-the-node-pins.sh, died on exit 127 (runs 48679416459,
48681289163, 48681446450). nightly-sim passed that pull request: its script check read the whole tree, not each
job's checkout. lint.py's script-not-checked-out rule (cmux#79978) reads each job's sparse checkout and does not
count on the overlay, which falls back to that same checkout when it fails.
"""
from __future__ import annotations

import json
import os
import subprocess
import sys
import time
import unittest
from unittest.mock import patch
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SIM = ROOT / "scripts" / "nightly-sim" / "sim.py"


SCENARIO_BUDGET_SECONDS = 120


def output_tail(value, limit):
    # TimeoutExpired stores bytes even with text=True; preserve partial diagnostics.
    if isinstance(value, bytes):
        value = value.decode("utf-8", errors="replace")
    return (value or "")[-limit:]


class NightlySimScenarios(unittest.TestCase):
    def test_every_scenario_keeps_its_expectation(self):
        try:
            done = subprocess.run([sys.executable, str(SIM), "--json"], cwd=ROOT, capture_output=True, text=True,
                                  timeout=SCENARIO_BUDGET_SECONDS, stdin=subprocess.DEVNULL)
        except subprocess.TimeoutExpired as exc:
            self.fail(f"nightly scenarios exceeded {SCENARIO_BUDGET_SECONDS}s; a driven script sleeps or reads the network"
                      + "\n" + output_tail(exc.stdout, 6000) + "\n" + output_tail(exc.stderr, 3000))
        self.assertEqual(done.returncode, 0, done.stdout[-6000:] + done.stderr[-3000:])
        self.assert_signing_paths_ran(json.loads(done.stdout))

    def assert_signing_paths_ran(self, results):
        normal = [result for result in results if result["scenario"] == "normal-publish"]
        self.assertEqual(len(normal), 1, "the all-scenarios run must include normal-publish exactly once")
        calls = [call for run in normal[0]["runs"] for call in run["calls"]]
        self.assertTrue(any(call.startswith("nightly-next-one: step 'Point the signing steps at the build products' ran its real script in ")
                            and call.endswith(", exit 0") for call in calls), calls)

    def test_a_hung_scenario_has_a_named_bounded_failure(self):
        timeout = subprocess.TimeoutExpired("sim", SCENARIO_BUDGET_SECONDS, output=b"partial stdout",
                                            stderr=b"partial stderr")
        with patch.object(subprocess, "run", side_effect=timeout) as run:
            with self.assertRaisesRegex(AssertionError, r"(?s)nightly scenarios exceeded 120s.*partial stdout.*partial stderr"):
                self.test_every_scenario_keeps_its_expectation()
        self.assertEqual(run.call_args.kwargs["timeout"], SCENARIO_BUDGET_SECONDS)

    def test_the_workflow_lint_passes(self):
        # Every script a step starts exists in the tree (with a cmux-infra candidate laid over it, the candidate's
        # scripts/ci) and in the job's checkout; needs, outputs and step ids line up (scripts/nightly-sim/lint.py).
        done = subprocess.run([sys.executable, str(SIM.parent / "lint.py")], cwd=ROOT, capture_output=True, text=True,
                              timeout=300, stdin=subprocess.DEVNULL)
        self.assertEqual(done.returncode, 0, done.stdout[-6000:] + done.stderr[-3000:])

    def test_the_signing_paths_receipt_must_come_from_the_real_normal_publish_step(self):
        receipt = "nightly-next-one: step 'Point the signing steps at the build products' ran its real script in 0.1s, exit 0"

        def report(name, calls):
            return {"scenario": name, "runs": [{"calls": calls}]}

        self.assert_signing_paths_ran([report("normal-publish", [receipt])])
        for bad in ([],
                    [report("other-scenario", [receipt])],
                    [report("normal-publish", []), report("other-scenario", [receipt])],
                    [report("normal-publish", [receipt.replace("exit 0", "exit 1")])],
                    [report("normal-publish", [receipt.replace("nightly-next-one:", "nightly-next-other:")])]):
            with self.subTest(bad=bad), self.assertRaises(AssertionError):
                self.assert_signing_paths_ran(bad)

    def test_the_decide_feed_read_fails_fast(self):
        # decide reads the nightly-next feed through nightly_version.py (cmux#79982 brought that read here), which
        # retries a transit failure after 2, 5 and 10 s. The sim's feed base is unreachable, so with the default
        # delays every decide slept 17 s: sim.py went from about 10 s to 5 min and nightly-sim hit its 10-minute
        # bound on every pull request (runs 48722265488, 48722650397, 2026-12-11). The sim's decide must fail the
        # read at once, as an unreachable service does.
        sys.path.insert(0, str(SIM.parent))
        try:
            import sim
        finally:
            sys.path.pop(0)
        env = {**os.environ, "NO_PROXY": "*", "no_proxy": "*", **sim.Sim._decide_env(None, None, {}, None)}
        self.assertEqual(env["NO_PROXY"], "")
        self.assertEqual(env["no_proxy"], "")
        feed = env["NIGHTLY_NEXT_FEED_BASE"].rstrip("/") + "/appcast-arm64.xml"
        began = time.monotonic()
        done = subprocess.run([sys.executable, "scripts/ci/nightly_version.py", "published-source", "--feed", feed],
                              cwd=ROOT, env=env, capture_output=True, text=True, timeout=5, stdin=subprocess.DEVNULL)
        took = time.monotonic() - began
        self.assertNotEqual(done.returncode, 0, done.stdout)
        self.assertNotIn("trying again", done.stderr)
        self.assertLess(took, 5, f"the sim's decide feed read took {took:.1f}s: {done.stderr[-1500:]}")


if __name__ == "__main__":
    unittest.main()
