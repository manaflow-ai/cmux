#!/usr/bin/env python3
"""A required merge gate never queues behind the PR backlog it gates.

main's ruleset requires "CLA Assistant", "CLA policy guard" and "backend migrations applied"
(scripts/ci/required_status_checks.py mirrors the list). Their jobs ran on GitHub-hosted ubuntu-24.04 or an
overflow provider through the CI_TRUSTED_RUNNER selector, the same pools as every PR job. On 2026-11-20 #47869's
required CLA policy guard jobs 136180710145 and 136182264409 sat queued with no runner from 08:41Z, and GitHub
refused the merge on base-branch policy.

So every job behind a required check leads with a label no other job asks for, `cmux-need-gate`. The
fleet reconciler serves it with one-job VMs only (no cloud identity, deleted after the job), ahead of every PR
label, under its own cap sized to the gates' volume and with runners kept warm, so a required check starts
however deep the PR backlog is. The label is written out as a literal: the `vars.CI_GATE_SKIP_FLEET` switch and
the CI_TRUSTED_RUNNER selector behind it were frozen to the label they resolved to (the switch was unset), so no
variable picks a gate job's runner.

The two CLA workflows are pinned byte for byte by scripts/ci/validate-cla-policy.rb, which runs from the base
branch, so they move in steps: the validator first admits the gate selector (CLA_GATE_RUNNER_EXPRESSION) and
the gate runner guard, then cla-policy-guard.yml moves (a guard-only change), then cla.yml moves to the bytes
the validator already pins (a policy change). STAGED holds a job until its step lands; a staged job that already
leads with the label fails here so the list only shrinks.

This test is the pattern's detector: a job that reports a required check off the label, a required check no
listed job reports, or any other job on the label, fails.
"""
from __future__ import annotations

import re
import sys
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
from required_status_checks import REQUIRED_CHECKS  # noqa: E402
from owned_linux_spill import unrung  # noqa: E402  (attempt 1's label; the Namespace re-run is owned_linux_spill's)

GATE_LABEL = "cmux-need-gate"
FORK_BRANCH = "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || "
GATE_OPERAND = "vars.CI_GATE_SKIP_FLEET != '1' && '" + GATE_LABEL + "' || "
GATE_VALUE = FORK_BRANCH + "'" + GATE_LABEL + "' }}"
# The two CLA jobs keep the gate's old name: scripts/ci/validate-cla-policy.rb runs from base and pins cla.yml and
# cla-policy-guard.yml byte for byte, so their label moves only in a reviewed CLA policy PR (a successor pin on main,
# then a trusted exact-head review). The owned pool serves this name too (owned_elastic_runners served_labels()).
CLA_GATE_LABEL = "cmux-gcp-gate-jit-x64"
CLA_PINNED = {("cla.yml", "CLAAssistant"), ("cla-policy-guard.yml", "validate")}
CLA_GATE_VALUE = FORK_BRANCH + "'" + CLA_GATE_LABEL + "' }}"
FORK_HEAD_OPERAND = ("startsWith(github.event_name, 'pull_request') && "
                     "github.event.pull_request.head.repo.full_name != github.repository && 'ubuntu-24.04' || ")
# The pull_request-only form of that operand (ci-web.yml's Web status runs under ci.yml's pull_request event).
FORK_PR_OPERAND = FORK_HEAD_OPERAND.replace("startsWith(github.event_name, 'pull_request')",
                                            "github.event_name == 'pull_request'", 1)
# (workflow file, job) -> the required check it reports, or the required check it gates (a job the reporting
# job needs: the check cannot start before it ends).
GATE_JOBS = {
    ("cla.yml", "CLAAssistant"): "CLA Assistant",
    ("cla-policy-guard.yml", "validate"): "CLA policy guard",
    ("backend-migrations.yml", "gate"): "backend migrations applied",
    ("backend-migrations.yml", "gate-no-change"): "backend migrations applied",
    ("backend-migrations.yml", "plan"): "backend migrations applied",
    ("backend-migrations.yml", "apply-staging"): "backend migrations applied",
    ("backend-migrations.yml", "apply-production"): "backend migrations applied",
    ("merge-group-policy-checks.yml", "cla-assistant"): "CLA Assistant",
    ("merge-group-policy-checks.yml", "cla-policy-guard"): "CLA policy guard",
    # ci.yml's `web` call of ci-web.yml reports its `Web status` job as `web / Web status` (#76797).
    ("ci-web.yml", "web-status"): "web / Web status",
}
# Jobs whose move waits on a validator that runs from base (see the module docstring), with the step that moves
# them. Each still uses the exact selector the validator admits today.
STAGED: dict[tuple[str, str], str] = {}
# Jobs behind a required check that need no one-job VM lead with cmux-linux, the persistent pool, instead: the
# merge-group bridge only echoes (no token, no checkout, permissions {}). On 2026-11-21 the gate JIT label started
# nothing from about 14:40Z while about 300 persistent runners sat idle, so its jobs queued for hours. They take the
# one own-branch Linux label with no switch or Blacksmith fallback behind it (Leo: "one label (`runs-on:
# cmux-linux`) for every own-branch Linux job, with the pickers ... deleted now"); only the fleet-wide
# CI_OVERFLOW_LINUX switch every cmux-linux job carries stays ahead of it.
POOL_LABEL = "cmux-linux"
POOL_VALUE = FORK_BRANCH + "vars.CI_OVERFLOW_LINUX || '" + POOL_LABEL + "' }}"
POOL_JOBS = {
    ("merge-group-policy-checks.yml", "cla-assistant"),
    ("merge-group-policy-checks.yml", "cla-policy-guard"),
    # backend-migrations' `backend migrations applied` once the plan succeeded and found no migration change: one
    # echo, permissions {}. 2026-11-25 21:22-21:50Z: 96 of 127 queued gate-label jobs were that echo (~14 min waits).
    ("backend-migrations.yml", "gate-no-change"),
    # Web status only reads its needs' results (one python step, no token): the persistent pool.
    ("ci-web.yml", "web-status"),
}
CLA_SELECTOR = (FORK_BRANCH + "contains(fromJSON('[\"ubuntu-24.04\",\"blacksmith-2vcpu-ubuntu-2404\","
                "\"blacksmith-4vcpu-ubuntu-2404\"]'), vars.CI_TRUSTED_RUNNER) && vars.CI_TRUSTED_RUNNER || "
                "'blacksmith-4vcpu-ubuntu-2404' }}")


def load(name: str) -> dict:
    return yaml.safe_load((WORKFLOWS / name).read_text(encoding="utf-8")) or {}


def runs_on(job: dict) -> str:
    value = job.get("runs-on", "")
    return unrung(" ".join(value) if isinstance(value, list) else str(value))


def all_jobs():
    for path in sorted(WORKFLOWS.glob("*.y*ml")):
        for job_id, job in (load(path.name).get("jobs") or {}).items():
            if isinstance(job, dict):
                yield path.name, job_id, job


class RequiredGateLabelTest(unittest.TestCase):
    def test_every_required_check_has_a_listed_gate_job(self) -> None:
        # A required check added to the ruleset (and its mirror) needs its jobs listed here.
        self.assertEqual(set(GATE_JOBS.values()), set(REQUIRED_CHECKS))

    def test_every_job_reporting_a_required_check_is_listed(self) -> None:
        # A new workflow or job that reports a required name would gate merges from wherever it runs.
        reporting = {(name, job_id) for name, job_id, job in all_jobs() if job.get("name") in REQUIRED_CHECKS}
        self.assertTrue(reporting, "no job reports a required check")
        self.assertLessEqual(reporting, set(GATE_JOBS))

    def test_expression_named_required_gate_runs_without_migration_changes(self) -> None:
        # GitHub does not evaluate an expression name when a skippable job is skipped. Keep the required
        # fallback name, while ensuring the no-migration path reaches the gate and reports it.
        gate = load("backend-migrations.yml")["jobs"]["gate"]
        self.assertIn("${{", gate["name"])
        self.assertIn("'backend migrations applied'", gate["name"])
        self.assertNotIn("needs.plan.outputs.migrations != 'true'", str(gate["if"]))

    def test_the_migrations_gate_is_on_the_pool_only_when_the_plan_found_nothing(self) -> None:
        # Exactly one of the two jobs runs: gate (one-job VM, secrets) on every plan answer but a successful plan
        # that found no migration change, gate-no-change (persistent pool, no permissions, one echo) on that one.
        # An empty output (a plan that failed before writing one) or 'true' never reaches the pool job.
        jobs = load("backend-migrations.yml")["jobs"]
        no_change = "needs.plan.result == 'success' && needs.plan.outputs.migrations == 'false'"
        pool, gate = jobs["gate-no-change"], jobs["gate"]
        pool_if, gate_if = str(pool["if"]), str(gate["if"])
        self.assertTrue(pool_if.startswith("${{ !cancelled() && ") and pool_if.endswith(" && " + no_change + " }}"), pool_if)
        self.assertTrue(gate_if.startswith("always() && ") and gate_if.endswith(" && !(" + no_change + ")"), gate_if)
        # The same skip conditions (ignored edits and labels, closed fix-cause labels) in both.
        self.assertEqual(pool_if[len("${{ !cancelled() && "): -len(no_change + " }}")],
                         gate_if[len("always() && "): -len("!(" + no_change + ")")])
        self.assertEqual(pool["name"], gate["name"])
        self.assertEqual(pool["permissions"], {})
        self.assertNotIn("environment", pool)
        for step in pool["steps"]:
            self.assertNotIn("uses", step)
            self.assertNotIn("secrets.", str(step))

    def test_every_gate_job_leads_with_the_gate_label(self) -> None:
        for (name, job_id), check in sorted(GATE_JOBS.items()):
            if (name, job_id) in STAGED:
                continue
            with self.subTest(workflow=name, job=job_id, check=check):
                value = runs_on(load(name)["jobs"][job_id])
                want = (POOL_VALUE if (name, job_id) in POOL_JOBS else
                        CLA_GATE_VALUE if (name, job_id) in CLA_PINNED else GATE_VALUE)
                # A pull_request_target workflow sends a fork head to GitHub-hosted first (test_ci_fork_runner_routing
                # test_a_pull_request_target_fork_head_takes_github_hosted_first); the label after it is unchanged.
                self.assertIn(value, {want, *(want.replace(FORK_BRANCH, FORK_BRANCH + operand, 1)
                                              for operand in (FORK_HEAD_OPERAND, FORK_PR_OPERAND))})

    def test_a_staged_job_keeps_the_admitted_selector_until_its_step(self) -> None:
        for (name, job_id), step in sorted(STAGED.items()):
            with self.subTest(workflow=name, job=job_id):
                value = runs_on(load(name)["jobs"][job_id])
                self.assertNotIn(GATE_LABEL, value, f"moved: drop it from STAGED ({step})")
                self.assertEqual(value, CLA_SELECTOR)

    def test_the_cla_validator_admits_the_gate_selector_and_guard(self) -> None:
        # The staged moves can land only once the base validator admits them.
        validator = (ROOT / "scripts" / "ci" / "validate-cla-policy.rb").read_text(encoding="utf-8")
        gate_selector = CLA_SELECTOR.replace(FORK_BRANCH, FORK_BRANCH + GATE_OPERAND.replace(GATE_LABEL, CLA_GATE_LABEL), 1)
        self.assertIn(gate_selector.replace('"', '\\"'), validator)
        self.assertIn("CLA_GATE_RUNNER_EXPRESSIONS = [CLA_GATE_RUNNER_EXPRESSION, CLA_GATE_ONLY_RUNNER_EXPRESSION,\n"
                      "  CLA_NEED_GATE_ONLY_RUNNER_EXPRESSION].freeze", validator)
        # The provider-agnostic gate label is admitted in the gate family (same step guard) before the CLA jobs move.
        self.assertIn("CLA_NEED_GATE_ONLY_RUNNER_EXPRESSION = \"${{ github.repository_owner != 'manaflow-ai' && "
                      "'ubuntu-24.04' || '#{CLA_NEED_GATE_LABEL}' }}\".freeze", validator)
        self.assertIn('CLA_NEED_GATE_LABEL = "cmux-need-gate".freeze', validator)
        self.assertIn("CLA_RUNNERS = ([CLA_RUNNER] + CLA_BLACKSMITH_RUNNERS + [CLA_TRUSTED_RUNNER_EXPRESSION] + "
                      "CLA_GATE_RUNNER_EXPRESSIONS +\n  [CLA_OWNED_GATE_RUNNER_EXPRESSION]).freeze", validator)
        # GCP CI is at zero (2026-12-04): the CLA jobs move to the owned one-job runners, whose names carry -oc-
        # (containers) or -el- (elastic runners); the validator admits that selector and guard before they move.
        self.assertIn('CLA_OWNED_GATE_LABEL = "cmux-owned-ci-x64".freeze', validator)
        self.assertIn('CLA_OWNED_ONE_JOB_RUNNER_INFIXES = ["-oc-", "-el-"].freeze', validator)
        self.assertIn('CLA_GATE_RUNNER_PREFIX = "cmux-gha-runner-gt-".freeze', validator)

    def test_only_gate_jobs_ask_for_the_gate_label(self) -> None:
        # The label stays reserved: a PR or build job on it would put the backlog back in front of the gates.
        # The exact label, not a prefix: cmux-need-gate-control and -queue are their own classes.
        found = {(name, job_id) for name, job_id, job in all_jobs()
                 if re.search(r"(?<![\w-])" + re.escape(GATE_LABEL) + r"(?![\w-])", runs_on(job))}
        self.assertEqual(found, set(GATE_JOBS) - set(STAGED) - POOL_JOBS - CLA_PINNED)

    def test_no_gate_job_reads_a_variable_for_its_runner(self) -> None:
        # A gate job's runner is a literal: a variable in front of it could move a required check back behind the
        # PR backlog, or a trusted-token job onto a shared runner. The overflow switch is the one exception.
        for name, job_id in sorted(set(GATE_JOBS) - set(STAGED)):
            with self.subTest(workflow=name, job=job_id):
                value = runs_on(load(name)["jobs"][job_id]).replace("vars.CI_OVERFLOW_LINUX || ", "", 1)
                self.assertNotRegex(value, r"vars\.|fromJSON")


if __name__ == "__main__":
    unittest.main()
