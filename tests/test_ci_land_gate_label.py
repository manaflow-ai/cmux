#!/usr/bin/env python3
"""A job on the path to a status that land waits on starts on the reserved gate label, never behind cmux-linux's backlog.

Leo, 2026-12-06, on CI: do it properly so nothing lags 30+ minutes behind (the pull request quotes him).

land-judge lands a feat-cmux-next pull request on `cmux-next/fast-gates`, and when that status is missing or stale it
dispatches cmux-next-fast-gates.yml with pr=N and waits for the run's `post` job. Every job of that run named
cmux-linux, the persistent pool's one FIFO label. On 2026-12-06 that label held about 683 queued jobs (oldest 88 min):
#73582's dispatch (run 47675818148, 16:53Z) waited 54 min for `resolve` to start, then its `post` queued on cmux-linux
again at 17:53Z; #72796's (47676721009) waited 48 min for `resolve` and its gates queued again; #73683's (47678897208)
`resolve` had not started 40 min in. land stopped each with checks_running ("dispatched at HEAD N s ago"). CLA policy
guard jobs on `cmux-need-gate` started 3 s to 4.5 min after queueing over the same hour.

The gate label is first-served on every owned host (cmux#75067 moved pr-router's land-tier route and posts there for
the same reason on 2026-12-05). So on a dispatch, `post` and every job it needs lead with that label right after the
fork branches. A pull request event (workflow_call from pr-router) keeps its pool route: it gates nothing land waits on.
This test is the detector: a job added to post's needs that does not lead with the label on a dispatch, or a
pr-router job marked "land waits on it" off the label, fails.
"""
from __future__ import annotations

import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"
GATE_LABEL = "cmux-need-gate"
FORK = ("${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || github.event_name == 'pull_request' && "
        "github.event.pull_request.head.repo.full_name != github.repository && 'ubuntu-24.04' || ")
DISPATCH_LEAD = FORK + "github.event_name == 'workflow_dispatch' && '" + GATE_LABEL + "' || "
# Leo, 2026-12-08: "we should just throw em to namespace/blacksmith adn whatever". A secret-free job on the path reads
# the hosted gate switch on every event instead (vars.CI_GATE_LINUX, a Blacksmith or Namespace label; unset, the fleet's
# cmux-linux), so it never queues behind the gate label's one-job fleet runners. A job holding a secret keeps the gate
# label: tests/test_ci_overflow_holds_no_secret.py keeps it off third-party runners.
HOSTED_SWITCH = FORK + "vars.CI_GATE_LINUX || vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}"
# A job holding a CI secret takes the same switch, with the gate label as the fleet's last resort on attempt 1 and
# Namespace on a re-run. Leo, 2026-12-08: "I think it's fine to go to blacksmith or namespace at the least".
GATE_SWITCH_TAIL = ("vars.CI_GATE_LINUX || vars.CI_OVERFLOW_LINUX || github.run_attempt == 1 && '" + GATE_LABEL
                    + "' || 'nscloud-ubuntu-24.04-amd64-")


# A base push or a dispatch reads the idle-core base label after the gate switch (RFD 0208, cmux#79855): the gate
# switch still wins while it is set.
BASE_PUSH_RUNG = "(github.event_name == 'push' || github.event_name == 'workflow_dispatch') && vars.CI_BASE_LINUX || "


def without_base_rung(runs_on: str) -> str:
    return runs_on.replace("vars.CI_GATE_LINUX || " + BASE_PUSH_RUNG, "vars.CI_GATE_LINUX || ")


def hosted(runs_on: str) -> bool:
    runs_on = without_base_rung(runs_on)
    return runs_on == HOSTED_SWITCH or (runs_on.startswith(FORK) and GATE_SWITCH_TAIL in runs_on)


def jobs(name: str) -> dict:
    return (yaml.safe_load((WORKFLOWS / name).read_text(encoding="utf-8")) or {}).get("jobs") or {}


def needs(job: dict) -> list[str]:
    value = job.get("needs") or []
    return [value] if isinstance(value, str) else list(value)


def status_path(all_jobs: dict, last: str) -> set[str]:
    seen: set[str] = set()
    todo = [last]
    while todo:
        name = todo.pop()
        if name in seen:
            continue
        seen.add(name)
        todo.extend(needs(all_jobs[name]))
    return seen


class LandGateLabelTest(unittest.TestCase):
    def test_a_fast_gates_dispatch_runs_its_status_path_on_the_gate_label(self) -> None:
        all_jobs = jobs("cmux-next-fast-gates.yml")
        path = status_path(all_jobs, "post")
        # The run's spine: a dispatch with none of these posts nothing.
        self.assertTrue({"resolve", "fast-gates", "post"} <= path, sorted(path))
        off = {name: all_jobs[name].get("runs-on") for name in sorted(path)
               if not str(all_jobs[name].get("runs-on", "")).startswith(DISPATCH_LEAD)
               and not hosted(str(all_jobs[name].get("runs-on", "")))}
        self.assertEqual(off, {}, "a dispatch's path to cmux-next/fast-gates must lead with " + GATE_LABEL
                         + " or read the hosted gate switch on every event")

    def test_the_secret_free_spine_reads_the_hosted_gate_switch(self) -> None:
        all_jobs = jobs("cmux-next-fast-gates.yml")
        self.assertEqual(without_base_rung(str(all_jobs["compile-route"].get("runs-on"))), HOSTED_SWITCH)
        for name in ("resolve", "post"):
            self.assertTrue(hosted(str(all_jobs[name].get("runs-on"))), name)

    def test_a_pull_request_event_keeps_its_pool_route(self) -> None:
        # Only the dispatch (land's wait) takes the reserved label; the per-push pull request runs stay off it.
        for name, job in jobs("cmux-next-fast-gates.yml").items():
            runs_on = str(job.get("runs-on", ""))
            if GATE_LABEL in runs_on and not hosted(runs_on):
                self.assertTrue(runs_on.startswith(DISPATCH_LEAD), name)
                self.assertEqual(runs_on.count(GATE_LABEL), 1, name)
                self.assertTrue(runs_on.endswith("'cmux-linux' }}"), name)

    def test_pr_router_land_status_jobs_lead_with_the_gate_label(self) -> None:
        text = (WORKFLOWS / "pr-router.yml").read_text(encoding="utf-8")
        marked = [line for line in text.splitlines() if "land waits on it" in line and "runs-on:" in line]
        self.assertTrue(marked)
        for line in marked:
            # The hosted switch (Blacksmith), then the gate label on attempt 1, Namespace on a re-run.
            self.assertIn(GATE_SWITCH_TAIL, line)


if __name__ == "__main__":
    unittest.main()
