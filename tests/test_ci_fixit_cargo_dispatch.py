#!/usr/bin/env python3
"""The cmux-tui base build hands a cargo compile red to fixit-handoff (check=cargo): a Linux cross leg on a
feat-cmux-next push that failed with a rustc `error[E` runs fixit_handoff.py's cargo check under fixit-compile, and
cmux-tui-artifacts.yml dispatches fixit-handoff.yml from a job of its own. The build jobs stay read-only; only the
dispatch job holds actions: write, behind the FIXIT_HANDOFF kill switch.

Run: python3 -I tests/test_ci_fixit_cargo_dispatch.py"""
from __future__ import annotations

import json
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"
KILL_SWITCH = "(vars.FIXIT_HANDOFF || '1') != '0'"
FEAT_PUSH = ("github.event_name == 'push'", "refs/heads/feat-cmux-next")


def load(name: str) -> dict:
    return yaml.safe_load((WORKFLOWS / name).read_text())


def on(wf: dict) -> dict:
    return wf.get("on") or wf[True]


class CargoDispatchTest(unittest.TestCase):
    def test_build_leg_signals_a_compile_red(self) -> None:
        wf = load("cmux-tui-build-package.yml")
        self.assertIn("fixit_nofix", on(wf)["workflow_call"]["outputs"])
        self.assertIn("jobs.build.outputs.fixit_nofix", on(wf)["workflow_call"]["outputs"]["fixit_nofix"]["value"])
        build = wf["jobs"]["build"]
        self.assertEqual(build["permissions"], {"contents": "read"})
        self.assertIn("steps.fixit-nofix.outputs.nofix", build["outputs"]["fixit_nofix"])
        steps = {s.get("id"): s for s in build["steps"] if s.get("id")}
        cross = steps["linux-cross"]
        self.assertEqual(cross["name"], "Build cmux-tui (Linux cross)")
        self.assertIn('tee "$RUNNER_TEMP/cmux-tui-linux-cross.log"', cross["run"])
        handoff = steps["fixit-nofix"]
        for part in ("failure()", "steps.linux-cross.outcome == 'failure'", KILL_SWITCH, *FEAT_PUSH):
            self.assertIn(part, handoff["if"])
        self.assertTrue(handoff["continue-on-error"])
        run = handoff["run"]
        self.assertIn("cmux-tui-linux-cross.log", run)
        self.assertIn("error\\[E", run)
        # The same check fixit_handoff.py bisects with (CHECKS["cargo"]), under fixit-compile so it writes the record.
        self.assertIn("fixit_compile.py run --kind cargo", run)
        self.assertIn("cargo check --locked -p cmux-tui-lib --lib --tests", run)
        self.assertIn("fixit_handoff.py signal", run)
        # Only a true is written, so a green leg of the matrix never blanks a red leg's output.
        self.assertIn("grep -x 'nofix=true'", run)
        # The step comes after the build it reads.
        order = [s.get("id") for s in build["steps"]]
        self.assertLess(order.index("linux-cross"), order.index("fixit-nofix"))

    def test_artifacts_dispatch_from_a_job_of_their_own(self) -> None:
        jobs = load("cmux-tui-artifacts.yml")["jobs"]
        dispatch = jobs["fixit-handoff"]
        self.assertEqual(dispatch["permissions"], {"actions": "write"})
        self.assertEqual(sorted(dispatch["needs"]), ["build", "build-linux"])
        for part in ("!cancelled()", KILL_SWITCH, *FEAT_PUSH, "needs.build-linux.outputs.fixit_nofix == 'true'",
                     "needs.build.outputs.fixit_nofix == 'true'"):
            self.assertIn(part, dispatch["if"])
        steps = json.dumps(dispatch["steps"])
        self.assertIn("gh workflow run fixit-handoff.yml", steps)
        self.assertIn("--ref feat-cmux-next", steps)
        self.assertIn("-f check=cargo", steps)
        for job in ("build-linux", "build"):
            self.assertEqual(jobs[job]["uses"], "./.github/workflows/cmux-tui-build-package.yml")
            self.assertNotIn("actions", jobs[job]["permissions"])


if __name__ == "__main__":
    unittest.main()
