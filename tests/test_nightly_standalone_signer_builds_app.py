#!/usr/bin/env python3
"""Every nightly-next-one run signs an app nightly-next-build compiled; the signer job never compiles.

RFD 0217, Leo: "signer only signs, compile anywhere". The one-Mac slot publisher (hq nightly-one-mac.sh) runs
nightly-next-build and then nightly-next-one, and its take hands the second job the first job's checked archive, as
the Actions path does. On 2026-12-13 a pull request stopped every slot run at "Stop when no prebuilt app arrived"
while the slot publisher still ran nightly-next-one alone; a test that only pinned the step's `if:` text was edited
along with it. These evaluate every step's `if:` against the contexts both paths run with: with the prebuilt app
both install it and reach no stop, without it both stop, and no step in the job compiles the app.
"""
from __future__ import annotations

import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tests"))

import cmux_next_expr  # noqa: E402
import workflow_jobs  # noqa: E402

WORKFLOW = ROOT / ".github/workflows/nightly.yml"
JOB = "nightly-next-one"
RELEASE_ID = "app-release-build"
RELEASE_NAME = "Build nightly app (Release)"
INSTALL = "Install the prebuilt app"

# What nightly-one-mac.sh hands hq's nom_runner.py for a slot run: the actor and runner name it sets and the builder
# job it ran just before.
SHARED = {
    "inputs.nightly_next_unsigned_run": "",
    "needs.decide.outputs.track": "nightly-next",
    "needs.decide.outputs.push_like": "true",
    "needs.decide.outputs.should_publish": "true",
    "needs.decide.outputs.fast_build": "",
    "needs.decide.outputs.build_only": "",
    "needs.resolve-nightly-cmux-tui-client.outputs.tree_pending": "",
    "needs.nightly-next-build.outputs.app_sha256": "",
    "steps.nightly-product.outputs.hit": "",
    "github.ref": "refs/heads/nightly-next",
    "github.event_name": "push",
}
STANDALONE = {
    **SHARED,
    "github.actor": "nightly-one-mac",
    "runner.name": "nightly-one-mac-ultra1",
    "runner.environment": "self-hosted",
    "needs.nightly-next-build.result": "success",
}
# The GitHub signer: nightly-next-build ran on a builder Mac.
ACTIONS_SIGNER = {
    **SHARED,
    "github.actor": "cmux-release",
    "runner.name": "signer-mac-1",
    "runner.environment": "self-hosted",
    "needs.nightly-next-build.result": "success",
}


def _steps():
    return [step for step in workflow_jobs.jobs(WORKFLOW)[JOB]["steps"] if isinstance(step, dict)]


def _runs(step: dict, context: dict) -> bool:
    condition = step.get("if")
    if condition is None:
        return True
    if isinstance(condition, bool):
        return condition
    return bool(cmux_next_expr.evaluate(str(condition), context))


def _always_fails(step: dict) -> bool:
    """A step whose script ends the job unconditionally: a top-level `exit <nonzero>` line."""
    run = step.get("run")
    if not isinstance(run, str):
        return False
    return any(line.strip().startswith("exit ") and line.strip() != "exit 0"
               for line in run.splitlines() if line and not line[0].isspace())


def _first_stop_before(steps: list, index: int, context: dict):
    for step in steps[:index]:
        if _always_fails(step) and _runs(step, context):
            return step.get("name")
    return None


class NightlyStandaloneSignerBuildsAppTest(unittest.TestCase):
    def test_only_the_prebuilt_signer_skips_the_tree_dispatch_mint(self):
        jobs = workflow_jobs.jobs(WORKFLOW)
        for name in (JOB, "nightly-next-build", "nightly-next-prebuild", "build-nightly-app"):
            steps = {s.get("id"): s for s in jobs[name]["steps"] if isinstance(s, dict)}
            for prebuilt in ("", "0", "1"):
                with self.subTest(job=name, prebuilt=prebuilt):
                    ctx = {**(ACTIONS_SIGNER if prebuilt == "1" else STANDALONE), "github.job": name,
                           "vars.CMUX_BOT_APP_ID": "1", "env.CMUX_PREBUILT_APP": prebuilt,
                           "steps.nightly-product.outputs.hit": "true" if prebuilt == "1" else ""}
                    self.assertEqual(_runs(steps["tree-dispatch-token"], ctx), not (name == JOB and prebuilt == "1"))
                    self.assertTrue(_runs(steps["install_client"], ctx))

    def test_prebuilt_client_keeps_its_pin_without_dispatch_credentials(self):
        bundle = next(s for s in _steps() if s.get("id") == "install_client")
        script = "scripts/ci/nightly-steps/app-bundle-cmux-tui-client.sh"
        self.assertEqual(bundle["run"], f"bash {script}")
        command = ["bash", str(ROOT / script)]
        with tempfile.TemporaryDirectory() as tmp:
            version = Path(tmp) / "build-universal/Build/Products/Release/cmux.app/Contents/Resources/bin/cmux-tui.version"
            version.parent.mkdir(parents=True)
            output = Path(tmp) / "output"
            env = {"PATH": os.defpath, "CMUX_PREBUILT_APP": "1", "GITHUB_OUTPUT": str(output)}
            missing = subprocess.run(command, cwd=tmp, env=env, capture_output=True, text=True)
            self.assertNotEqual(missing.returncode, 0)
            self.assertIn("the prebuilt app has no", missing.stderr)
            version.write_text("commit=" + "a" * 40 + "\nkey=fixture\n")
            subprocess.run(command, cwd=tmp, env=env, check=True, capture_output=True)
            self.assertEqual(output.read_text(), "commit=" + "a" * 40 + "\nkey=fixture\ntree=exact\n")

    def test_the_signer_job_has_no_release_build(self):
        compiles = [s.get("name") for s in _steps() if s.get("id") == RELEASE_ID or s.get("name") == RELEASE_NAME]
        self.assertEqual(compiles, [], f"{JOB} compiles the app: the signer only signs (RFD 0217)")

    def test_both_paths_install_the_prebuilt_app_and_reach_no_stop(self):
        steps = _steps()
        index = [s.get("name") for s in steps].index(INSTALL)
        for name, context in (("slot", STANDALONE), ("actions", ACTIONS_SIGNER)):
            with self.subTest(path=name):
                took = {**context, "steps.nightly-product.outputs.hit": "true", "env.CMUX_PREBUILT_APP": "1"}
                self.assertTrue(_runs(steps[index], took), f"the {name} path skips {INSTALL!r}")
                stop = _first_stop_before(steps, len(steps), took)
                self.assertIsNone(stop, f"{stop!r} ends the {name} path's run with the prebuilt app in hand")

    def test_both_paths_stop_without_a_prebuilt_app(self):
        steps = _steps()
        index = [s.get("name") for s in steps].index(INSTALL)
        for name, context in (("slot", STANDALONE), ("actions", ACTIONS_SIGNER)):
            with self.subTest(path=name):
                self.assertIsNotNone(_first_stop_before(steps, index, context),
                                     f"with no prebuilt app the {name} path must stop before {INSTALL!r}")


if __name__ == "__main__":
    unittest.main()
