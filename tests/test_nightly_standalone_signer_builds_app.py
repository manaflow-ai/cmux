#!/usr/bin/env python3
"""The one-Mac slot publisher must still produce an app when it runs nightly-next-one on its own.

The standalone publisher runs only nightly-next-one (nightly-next-build reads as skipped, no prebuilt app arrives), so
the job's own Release build is its only source of an app. On 2026-12-13 one pull request dropped that compile from
nightly-next-one and added an unconditional stop: every slot run stopped at "Stop when no prebuilt app arrived" for
about 3 hours and every publish fell back to the slower GitHub builder-plus-signer path. A test that only pinned the
step's `if:` text was edited along with it. This test evaluates every step's `if:` against the contexts the two
paths really run with, so a change that leaves the slot path without an app goes red here instead of shipping.
"""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tests"))

import cmux_next_expr  # noqa: E402
import workflow_jobs  # noqa: E402

WORKFLOW = ROOT / ".github/workflows/nightly.yml"
JOB = "nightly-next-one"
RELEASE_ID = "app-release-build"

# What nightly-one-mac.sh hands hq's nom_runner.py for a slot run: the actor and runner name it sets, the builder
# job it never runs, and no prebuilt app.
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
    "needs.nightly-next-build.result": "skipped",
}
# The GitHub signer: nightly-next-build ran (its app failed to arrive here), so the signer must stop, not compile.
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
    def test_the_slot_publisher_compiles_its_app(self):
        steps = _steps()
        ids = [step.get("id") for step in steps]
        self.assertIn(RELEASE_ID, ids, f"{JOB} lost its Release build: the one-Mac slot publisher has no other app")
        index = ids.index(RELEASE_ID)
        self.assertTrue(_runs(steps[index], STANDALONE),
                        f"{JOB}'s Release build is skipped on the one-Mac slot publisher: it would publish no app")
        stop = _first_stop_before(steps, index, STANDALONE)
        self.assertIsNone(stop, f"{stop!r} ends the slot publisher's run before its Release build")

    def test_the_actions_signer_stops_instead_of_compiling(self):
        steps = _steps()
        ids = [step.get("id") for step in steps]
        index = ids.index(RELEASE_ID) if RELEASE_ID in ids else len(steps)
        self.assertIsNotNone(_first_stop_before(steps, index, ACTIONS_SIGNER),
                             "with no prebuilt app the Actions signer must stop before compiling")


if __name__ == "__main__":
    unittest.main()
