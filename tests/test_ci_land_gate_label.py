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

import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tests"))
import workflow_jobs  # noqa: E402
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
# cmux#79871 (2026-12-12): a job holding a long-lived secret (App keys, pool tokens) never reads an overflow variable
# or a vendor label (tests/test_secret_jobs_owned_only_overflow.py). On the path land waits on, such a job still leads
# with the gate label on attempt 1, then the fleet's cmux-linux: owned runners only, never behind cmux-linux's backlog
# first.
OWNED_GATE_TAIL = "github.run_attempt == 1 && '" + GATE_LABEL + "' || 'cmux-linux' }}"
VENDOR_OR_OVERFLOW = ("vars.CI_GATE_LINUX", "vars.CI_OVERFLOW_LINUX", "nscloud-", "blacksmith-")
# The fleet's last resort: cmux-linux alone, or a label set every member of which is a fleet label led by it.
FLEET_ENDINGS = ("'cmux-linux' }}", "fromJSON('[\"cmux-linux\",\"cmux-m\"]') }}")


def hosted(runs_on: str) -> bool:
    return runs_on == HOSTED_SWITCH or (runs_on.startswith(FORK) and GATE_SWITCH_TAIL in runs_on)


def owned_gate(runs_on: str, lead: str = FORK) -> bool:
    """A secret-holding job's route: the gate label on attempt 1, else cmux-linux, never a vendor or overflow label."""
    return (runs_on == lead + OWNED_GATE_TAIL
            and not any(word in runs_on for word in VENDOR_OR_OVERFLOW))


def jobs(name: str) -> dict:
    return workflow_jobs.jobs(WORKFLOWS / name)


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
        off = {name: workflow_jobs.runs_on(all_jobs[name]) for name in sorted(path)
               if not workflow_jobs.runs_on(all_jobs[name]).startswith(DISPATCH_LEAD)
               and not hosted(workflow_jobs.runs_on(all_jobs[name]))
               and not owned_gate(workflow_jobs.runs_on(all_jobs[name]))}
        self.assertEqual(off, {}, "a dispatch's path to cmux-next/fast-gates must lead with " + GATE_LABEL
                         + ", read the hosted gate switch on every event, or (holding a secret) take " + GATE_LABEL
                         + " on attempt 1 and owned cmux-linux after")

    def test_the_secret_free_spine_reads_the_hosted_gate_switch(self) -> None:
        all_jobs = jobs("cmux-next-fast-gates.yml")
        self.assertEqual(workflow_jobs.runs_on(all_jobs["compile-route"]), HOSTED_SWITCH)
        self.assertTrue(hosted(workflow_jobs.runs_on(all_jobs["resolve"])), "resolve")

    def test_the_status_post_holds_a_secret_and_leads_with_the_gate_label_on_owned_runners(self) -> None:
        # post writes the status with an App key (cmux#79871): the gate label first, never a vendor runner.
        self.assertTrue(owned_gate(workflow_jobs.runs_on(jobs("cmux-next-fast-gates.yml")["post"])), "post")

    def test_a_pull_request_event_keeps_its_pool_route(self) -> None:
        # Only the dispatch (land's wait) takes the reserved label; the per-push pull request runs stay off it.
        for name, job in jobs("cmux-next-fast-gates.yml").items():
            runs_on = workflow_jobs.runs_on(job)
            if GATE_LABEL in runs_on and not hosted(runs_on) and not owned_gate(runs_on):
                self.assertTrue(runs_on.startswith(DISPATCH_LEAD), name)
                self.assertEqual(runs_on.count(GATE_LABEL), 1, name)
                self.assertTrue(runs_on.endswith(FLEET_ENDINGS), name)

    def test_pr_router_land_status_jobs_lead_with_the_gate_label(self) -> None:
        text = (WORKFLOWS / "pr-router.yml").read_text(encoding="utf-8")
        marked = [line for line in text.splitlines() if "land waits on it" in line and "runs-on:" in line]
        self.assertTrue(marked)
        lead = "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || "
        for line in marked:
            # These hold a secret (cmux#79871): the gate label on attempt 1, owned cmux-linux on a re-run.
            runs_on = line.split("runs-on:", 1)[1].split("}}", 1)[0].strip() + " }}"
            self.assertTrue(owned_gate(runs_on, lead), line)


if __name__ == "__main__":
    unittest.main()
