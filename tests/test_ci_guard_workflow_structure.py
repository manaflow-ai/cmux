#!/usr/bin/env python3
"""Structural contracts for the reusable Linux guard workflow."""

import json
import re
from pathlib import Path

import yaml


ROOT = Path(__file__).resolve().parents[1]
GUARD_WORKFLOW = ROOT / ".github" / "workflows" / "ci-guards.yml"
CI_WORKFLOW = ROOT / ".github" / "workflows" / "ci.yml"

REUSABLE_GUARD_COMMANDS = [
    "python3 tests/test_ci_guard_workflow_structure.py",
    "python3 tests/test_app_host_test_products.py",
    "python3 tests/test_reuse_app_host_products.py",
    "python3 tests/test_e2e_warm_derived_data.py",
    "python3 tests/test_seed_derived_data.py",
    "python3 tests/test_seed_decide.py",
    "python3 tests/test_ci_product_publication.py",
]


def workflow_job_block(job_name: str) -> str:
    lines = GUARD_WORKFLOW.read_text(encoding="utf-8").splitlines()
    marker = f"  {job_name}:"
    for index, line in enumerate(lines):
        if line != marker:
            continue
        body = [line]
        for following in lines[index + 1 :]:
            if (
                following.startswith("  ")
                and not following.startswith("    ")
                and following.strip()
            ):
                break
            body.append(following)
        return "\n".join(body)
    raise AssertionError(f"{job_name} job not found")


def test_reusable_guard_structure_step_runs_each_suite_as_separate_command() -> None:
    workflow = yaml.safe_load(GUARD_WORKFLOW.read_text(encoding="utf-8"))
    step = next(
        step
        for step in workflow["jobs"]["workflow-guard-tests"]["steps"]
        if step.get("name") == "Validate reusable guard workflow structure"
    )
    commands = [line.strip() for line in step["run"].splitlines() if line.strip()]

    assert commands == REUSABLE_GUARD_COMMANDS


def test_cli_guard_matrix_runs_independent_slow_contracts_in_parallel() -> None:
    block = workflow_job_block("workflow-guard-cli-scripts")

    assert "name: workflow-guard-cli-scripts / ${{ matrix.group }}" in block
    assert "group: [tui-resolution, profiling]" in block
    assert (
        "- name: Validate cmux-tui client commit resolution\n"
        "        if: ${{ matrix.group == 'tui-resolution' }}"
    ) in block
    assert (
        "- name: Validate cmux profiling support scripts\n"
        "        if: ${{ matrix.group == 'profiling' }}"
    ) in block


def test_agent_chat_uses_a_pinned_local_compiler_and_runs_tests_once() -> None:
    workflow = yaml.safe_load(GUARD_WORKFLOW.read_text(encoding="utf-8"))
    steps = workflow["jobs"]["workflow-guard-tests"]["steps"]
    chat_steps = [step for step in steps if step.get("working-directory") == "agent-chat"]
    assert [step["name"] for step in chat_steps] == [
        "Type-check agent-chat",
        # 8822e0897f27 (cx-034r) deleted the agent-chat unit tests; the step runs the behavior tests.
        "Run agent-chat tests",
    ]
    assert all(step["if"] == "${{ !cancelled() && matrix.group == 'preflight-agent-chat' }}" for step in chat_steps)
    assert chat_steps[0]["run"].splitlines() == [
        "bun install --frozen-lockfile",
        "./node_modules/.bin/tsc --noEmit",
    ]
    assert chat_steps[1]["run"] == "bun run test"

    package = json.loads((ROOT / "agent-chat/package.json").read_text(encoding="utf-8"))
    assert re.fullmatch(r"\d+\.\d+\.\d+", package["devDependencies"]["typescript"])
    assert package["scripts"]["check"] == "./node_modules/.bin/tsc --noEmit && bun run test"


def test_python_syntax_check_uses_the_cheap_quality_lane() -> None:
    workflow = yaml.safe_load(GUARD_WORKFLOW.read_text(encoding="utf-8"))
    step = next(
        step
        for step in workflow["jobs"]["workflow-guard-tests"]["steps"]
        if step.get("name") == "Validate Python test harness syntax"
    )
    assert step["if"] == "${{ !cancelled() && matrix.group == 'quality-determinism' }}"
def test_ci_group_has_one_authoritative_dag_owner() -> None:
    workflow = yaml.safe_load(GUARD_WORKFLOW.read_text(encoding="utf-8"))
    job = workflow["jobs"]["workflow-guard-tests"]
    assert any(item.get("group") == "ci" for item in job["strategy"]["matrix"]["exclude"])
    assert all("fast-guard" not in str(step) for step in job["steps"])
    assert all("test_ci_fast_guard_status" not in str(step) for step in job["steps"])

    ci = yaml.safe_load(CI_WORKFLOW.read_text(encoding="utf-8"))
    fast = ci["jobs"]["fast-guards"]
    assert fast["name"] == "CI fast guards"
    # It starts beside routing and static checks: its one need is ci-infra-overlay, which lays cmux-infra's
    # ci-stable scripts/ci its guards run (RFD 0284 step 2, #78543); no guard, route or build job gates it.
    # Or none at all, when it lays ci-stable itself (.github/actions/ci-infra-lay, RFD 0284).
    assert fast.get("needs") in (None, [], "ci-infra-overlay", ["ci-infra-overlay"]), fast.get("needs")
    assert any(
        step.get("run", "").startswith("scripts/ci/guards-local.sh --no-stamp --jobs 8")
        for step in fast["steps"]
    )
    assert "fast-guards" in ci["jobs"]["macos-admission-gate"]["needs"]
    assert "fast-guards" in ci["jobs"]["linux-preflight"]["needs"]
    assert "fast-guards" in ci["jobs"]["ci-status"]["needs"]
    assert "fast-guards" in ci["jobs"]["ci-timing"]["needs"]
    assert ci["jobs"]["guards"]["permissions"] == {"contents": "read"}


def test_a_red_guard_does_not_skip_the_rest_of_its_group() -> None:
    # A step's default condition is success(): one red guard skipped every
    # later guard of its group, so a run named one failure and hid the rest
    # (cmux#22135: one release-notary failure hid 47 of its 65 guards).
    workflow = yaml.safe_load(GUARD_WORKFLOW.read_text(encoding="utf-8"))
    steps = workflow["jobs"]["workflow-guard-tests"]["steps"]
    grouped = [step for step in steps if "matrix.group" in str(step.get("if", ""))]
    assert len(grouped) > 100
    stops = [step["name"] for step in grouped if not str(step["if"]).startswith("${{ !cancelled() && ")]
    assert stops == [], f"these guard steps stop at the first red guard: {stops[:5]}"


if __name__ == "__main__":
    for name, value in sorted(globals().items()):
        if name.startswith("test_") and callable(value):
            value()
    print("PASS: reusable guard workflow structure")
