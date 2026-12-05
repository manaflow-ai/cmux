#!/usr/bin/env python3
"""The queue janitor watchdog watches the sweep's label from off it, and recovers it.

ci-queue-janitor.yml's scheduled sweep runs on the one-job repair VM cmux-owned-repair-jit-x64; a dispatch with the
boolean input on_fleet runs one sweep on cmux-fleet-linux-x64 instead. The repository variable that used to move it
(CI_QUEUE_JANITOR_ON_FLEET, cmux#47877) is gone: no Linux runs-on reads a variable (goal linux-pickers-gone). The
watchdog (ci-queue-janitor-watchdog.yml) alerts when no sweep has published a snapshot: it must name the label the
scheduled sweep waits on, run off that label (a watchdog on the label it watches waits with the sweep), name no
Blacksmith label, and dispatch the on_fleet sweep, which runs on a label it can reach.
"""

from __future__ import annotations

import importlib.util
import re
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"
JANITOR = WORKFLOWS / "ci-queue-janitor.yml"
WATCHDOG = WORKFLOWS / "ci-queue-janitor-watchdog.yml"
RETIRED = "CI_QUEUE_JANITOR_ON_FLEET"


def _routing():
    spec = importlib.util.spec_from_file_location("fork_routing", ROOT / "tests" / "test_ci_fork_runner_routing.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


ROUTING = _routing()


def evaluate(value: str, on_fleet: bool = False) -> str:
    """What a workflow value yields in manaflow-ai for a run with this on_fleet input (a plain string as is)."""
    expression = re.fullmatch(r"\$\{\{(.*)\}\}", str(value).strip(), re.DOTALL)
    if expression is None:
        return str(value)
    context = {"github.repository_owner": "manaflow-ai", "inputs.on_fleet": on_fleet}
    return str(ROUTING.evaluate_runs_on(ROUTING.parse_expression(expression.group(1)), context))


def sweep_runs_on() -> str:
    return yaml.safe_load(JANITOR.read_text(encoding="utf-8"))["jobs"]["sweep"]["runs-on"]


def watch_job() -> dict:
    return yaml.safe_load(WATCHDOG.read_text(encoding="utf-8"))["jobs"]["watch"]


class WatchdogFollowsTheSweep(unittest.TestCase):
    def test_it_watches_the_label_the_scheduled_sweep_runs_on(self) -> None:
        self.assertEqual(watch_job()["env"]["LABEL"], evaluate(sweep_runs_on()))
        self.assertEqual(evaluate(sweep_runs_on()), "cmux-owned-repair-jit-x64")
        # Not vacuous: the input moves one sweep to the label the watchdog runs on.
        self.assertEqual(evaluate(sweep_runs_on(), on_fleet=True), "cmux-fleet-linux-x64")

    def test_it_runs_off_the_label_it_watches_and_off_blacksmith(self) -> None:
        runs_on = watch_job()["runs-on"]
        self.assertNotIn("blacksmith", runs_on.lower())
        self.assertNotEqual(evaluate(runs_on), watch_job()["env"]["LABEL"])
        # The recovery sweep runs where the watchdog itself was served.
        self.assertEqual(evaluate(runs_on), evaluate(sweep_runs_on(), on_fleet=True))

    def test_its_runs_on_holds_no_variable_a_reused_machine_could_take(self) -> None:
        self.assertEqual(ROUTING.runner_label_errors(watch_job()["runs-on"]), [])
        self.assertNotIn("vars.", watch_job()["runs-on"])
        self.assertNotIn("vars.", sweep_runs_on())

    def test_it_may_dispatch_the_recovery_sweep(self) -> None:
        self.assertEqual(watch_job()["permissions"]["actions"], "write")
        self.assertIn("gh workflow run ci-queue-janitor.yml --ref main -f on_fleet=true -f dry_run=false",
                      WATCHDOG.read_text(encoding="utf-8"))

    def test_the_recovery_text_names_no_retired_lever(self) -> None:
        text = WATCHDOG.read_text(encoding="utf-8")
        self.assertNotIn(RETIRED, text)
        # CI_REPAIR_SKIP_FLEET no longer moves the sweep (docs/ci-runners.md), so the alert must not offer it.
        self.assertNotIn("CI_REPAIR_SKIP_FLEET", text)


if __name__ == "__main__":
    unittest.main()
