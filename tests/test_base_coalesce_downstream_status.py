#!/usr/bin/env python3
"""A job downstream of a base-coalesce gate that can skip says how it treats that skip.

GitHub's implicit `success()` (a job `if:` with no status function) is false when any job in the needs chain was
skipped, not only the direct needs. base-coalesce.yml's gate job runs on feat-cmux-next pushes only, so on a pull
request or a workflow_dispatch it is skipped, and every job below it whose `if:` has no status function is skipped
with it, even when its direct need (plan) succeeded.

#78325 put ios-review-gate.yml's plan under the coalesce gate; plan says `!cancelled()` and ran, but lint and
gate-products-fleet (needs: plan, no status function) were skipped on every dispatch and pull request, and report
failed closed: "the guideline lint left no result, so the build is unjudged" (run 48460843771, 2026-12-10 03:41Z,
first red commit 4b0f24866a80).
"""
from __future__ import annotations

import re
import unittest
from pathlib import Path

import yaml

WORKFLOWS = Path(__file__).resolve().parents[1] / ".github/workflows"
GATE = "./.github/workflows/base-coalesce.yml"
STATUS = re.compile(r"\b(always|cancelled|success|failure)\(\)")


def needs_of(job: dict) -> list[str]:
    needs = job.get("needs") or []
    return [needs] if isinstance(needs, str) else list(needs)


def unguarded(workflow: dict) -> list[tuple[str, str]]:
    """(job, gate) pairs: JOB sits below GATE, a coalesce gate that can skip, and its `if:` names no status function."""
    jobs = workflow.get("jobs") or {}
    gates = {name for name, job in jobs.items()
             if isinstance(job, dict) and job.get("uses") == GATE and "if" in job}
    found = []
    for name, job in jobs.items():
        if not isinstance(job, dict) or name in gates:
            continue
        seen, todo = set(), needs_of(job)
        while todo:
            need = todo.pop()
            if need in seen or need not in jobs:
                continue
            seen.add(need)
            todo.extend(needs_of(jobs[need]))
        for gate in sorted(seen & gates):
            if not STATUS.search(str(job.get("if", ""))):
                found.append((name, gate))
    return found


class CoalesceDownstreamStatus(unittest.TestCase):
    def test_detector_flags_the_78325_shape(self):
        workflow = yaml.safe_load("""
jobs:
  coalesce: {if: "github.event_name == 'push'", uses: ./.github/workflows/base-coalesce.yml}
  plan: {needs: coalesce, if: "!cancelled() && needs.coalesce.outputs.run != 'false'"}
  lint: {needs: plan, if: "github.event_name != 'pull_request'"}
  report: {needs: [plan, lint], if: "!cancelled() && needs.plan.result == 'success'"}
""")
        self.assertEqual(unguarded(workflow), [("lint", "coalesce")])

    def test_every_job_below_a_skippable_coalesce_gate_names_a_status_function(self):
        bad = []
        for path in sorted(WORKFLOWS.glob("*.yml")):
            text = path.read_text(encoding="utf-8")
            if GATE not in text:
                continue
            for job, gate in unguarded(yaml.safe_load(text)):
                bad.append(f"{path.name}: job {job} needs {gate} (skipped off feat-cmux-next pushes) and its if: has "
                           "no status function, so it is skipped whenever the gate is; start it with "
                           "`!cancelled() && needs.<its direct need>.result == 'success' &&`")
        self.assertEqual(bad, [], "\n".join(bad))


if __name__ == "__main__":
    unittest.main()
