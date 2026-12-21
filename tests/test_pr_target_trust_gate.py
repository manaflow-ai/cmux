#!/usr/bin/env python3
"""A privileged run never trusts a name: a fork picks its own branch name and PR title.

A pull_request_target job runs with the base repository's tokens, secrets and runners, even for a fork's pull
request. A fork can name its head branch `lane/anything` and title its pull request anything, so a job `if:` that
reads the head branch, the title or the author login decides nothing about where the code came from. merge
freeze's agent gate let a fork with a `lane/` head branch start its check on an owned secret runner.

This guard refuses, in every workflow that pull_request_target or workflow_run triggers:
- a job whose `if:` (or one of its steps' `if:`) reads github.head_ref, the pull request's head.ref, its title,
  its author login, github.actor or github.triggering_actor, unless the job's `if:` holds the same-repository
  check as a top-level `&&` operand: SAME_REPOSITORY_GATE (tests/test_ci_fork_runner_routing.py) or the bare
  `github.event.pull_request.head.repo.full_name == github.repository`;
- a workflow_run job whose `if:` reads workflow_run.head_branch (or its title or actor) without
  `github.event.workflow_run.head_repository.full_name == github.repository` the same way.

Inside the gate a job may still narrow by author or branch (bots, an owner login, a `lane/` prefix): a fork can
never pass on a name alone.
"""
from __future__ import annotations

import re
import sys
import unittest
from pathlib import Path

try:
    import yaml
except ImportError:
    sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci" / "_vendor"))
    import yaml  # noqa: E402

ROOT = Path(__file__).resolve().parents[1]
_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


def _safe_load_yaml(stream):
    return yaml.load(stream, Loader=_YAML_SAFE_LOADER)

WORKFLOWS = ROOT / ".github" / "workflows"
GUARD = "[deterministic guard]"

PR_REPO_CHECK = "github.event.pull_request.head.repo.full_name == github.repository"
# The literal of tests/test_ci_fork_runner_routing.py SAME_REPOSITORY_GATE.
SAME_REPOSITORY_GATE = "github.event_name != 'pull_request_target' || " + PR_REPO_CHECK
RUN_REPO_CHECK = "github.event.workflow_run.head_repository.full_name == github.repository"
WORKFLOW_RUN_GATE = "github.event_name != 'workflow_run' || " + RUN_REPO_CHECK

# Values a fork's author chooses: branch names, titles, logins.
PR_NAME_READ = re.compile(
    r"github\.head_ref\b|github\.event\.pull_request\.head\.ref\b|github\.event\.pull_request\.title\b"
    r"|github\.event\.pull_request\.user\.login\b|github\.actor\b|github\.triggering_actor\b")
RUN_NAME_READ = re.compile(
    r"github\.event\.workflow_run\.head_branch\b|github\.event\.workflow_run\.display_title\b"
    r"|github\.event\.workflow_run\.head_commit\.message\b|github\.event\.workflow_run\.actor\b"
    r"|github\.event\.workflow_run\.triggering_actor\b|github\.actor\b|github\.triggering_actor\b")


def strip_expression(text: str) -> str:
    text = " ".join(str(text).split())
    if text.startswith("${{") and text.endswith("}}"):
        text = text[3:-2].strip()
    return text


def strip_parens(text: str) -> str:
    """Drop parentheses that wrap the whole expression."""
    text = text.strip()
    while text.startswith("(") and text.endswith(")"):
        depth = 0
        for index, char in enumerate(text):
            depth += char == "("
            depth -= char == ")"
            if depth == 0 and index < len(text) - 1:
                return text
        text = text[1:-1].strip()
    return text


def split_top(text: str) -> list[str]:
    """TEXT split at its top-level `&&` (outside parentheses and quotes)."""
    parts, depth, quote, start, index = [], 0, False, 0, 0
    while index < len(text):
        char = text[index]
        if char == "'":
            quote = not quote
        elif not quote and char == "(":
            depth += 1
        elif not quote and char == ")":
            depth -= 1
        elif not quote and depth == 0 and text.startswith("&&", index):
            parts.append(text[start:index])
            start = index + 2
            index += 1
        index += 1
    parts.append(text[start:])
    return parts


def conjuncts(text: str) -> list[str]:
    """The top-level `&&` operands of an expression, nested `&&` groups flattened, without wrapping parentheses."""
    text = strip_parens(strip_expression(text))
    parts = split_top(text)
    if len(parts) == 1:
        return [" ".join(text.split())]
    return [part for operand in parts for part in conjuncts(operand)]


def holds_gate(condition: str, gates: tuple[str, ...]) -> bool:
    return any(part in gates for part in conjuncts(condition))


def triggers(doc: dict) -> set[str]:
    on = doc.get(True, doc.get("on"))
    if isinstance(on, str):
        return {on}
    return set(on or [])


def violations(name: str, doc: dict) -> list[str]:
    on = triggers(doc)
    checks = []
    if "pull_request_target" in on:
        checks.append((PR_NAME_READ, (PR_REPO_CHECK, SAME_REPOSITORY_GATE), f"`{SAME_REPOSITORY_GATE}`"))
    if "workflow_run" in on:
        checks.append((RUN_NAME_READ, (RUN_REPO_CHECK, WORKFLOW_RUN_GATE), f"`{RUN_REPO_CHECK}`"))
    out = []
    for job_name, job in (doc.get("jobs") or {}).items():
        if not isinstance(job, dict):
            continue
        job_if = job.get("if")
        reads = [("if", job_if)] + [
            (f"step {step.get('name') or step.get('id') or index} if", step.get("if"))
            for index, step in enumerate(job.get("steps") or []) if isinstance(step, dict)]
        for pattern, gates, label in checks:
            for where, condition in reads:
                if condition is None:
                    continue
                found = sorted(set(pattern.findall(str(condition))))
                if not found:
                    continue
                if (job_if is not None and holds_gate(str(job_if), gates)) or holds_gate(str(condition), gates):
                    continue
                out.append(f"{name}: job {job_name} {where} reads {', '.join(found)} without {label} "
                           "as a top-level && operand: a fork chooses that name")
    return out


def all_violations() -> list[str]:
    out = []
    for path in sorted(WORKFLOWS.glob("*.y*ml")):
        doc = _safe_load_yaml(path.read_text(encoding="utf-8"))
        if isinstance(doc, dict):
            out.extend(violations(path.name, doc))
    return out


def workflow(on: str, job_if: str) -> dict:
    return _safe_load_yaml(f"on:\n  {on}:\njobs:\n  a:\n    if: \"{job_if}\"\n    runs-on: ubuntu-24.04\n"
                          "    steps:\n      - run: true\n")


class PullRequestTargetTrustGateTest(unittest.TestCase):
    def test_no_privileged_job_trusts_a_name(self):
        errors = all_violations()
        self.assertEqual(errors, [], GUARD + " " + "\n".join(errors))

    def test_a_branch_prefix_alone_is_refused(self):
        doc = workflow("pull_request_target",
                       "${{ github.event_name == 'pull_request_target' && "
                       "startsWith(github.event.pull_request.head.ref, 'lane/') }}")
        self.assertEqual(len(violations("w.yml", doc)), 1)

    def test_head_ref_title_and_login_are_refused(self):
        for read in ("startsWith(github.head_ref, 'lane/')", "contains(github.event.pull_request.title, 'x')",
                     "github.event.pull_request.user.login == 'owner'", "github.actor == 'owner'"):
            with self.subTest(read=read):
                self.assertEqual(len(violations("w.yml", workflow("pull_request_target", read))), 1)

    def test_a_repo_check_inside_an_or_is_refused(self):
        doc = workflow("pull_request_target",
                       f"${{{{ {PR_REPO_CHECK} || startsWith(github.event.pull_request.head.ref, 'lane/') }}}}")
        self.assertEqual(len(violations("w.yml", doc)), 1)

    def test_the_gate_anded_passes(self):
        for job_if in (
            f"${{{{ ({SAME_REPOSITORY_GATE}) && (github.event.pull_request.user.type == 'Bot' || "
            "startsWith(github.event.pull_request.head.ref, 'lane/')) }}",
            f"${{{{ startsWith(github.head_ref, 'lane/') && {PR_REPO_CHECK} }}}}",
        ):
            with self.subTest(job_if=job_if):
                self.assertEqual(violations("w.yml", workflow("pull_request_target", job_if)), [])

    def test_workflow_run_head_branch_needs_the_head_repository(self):
        bare = "${{ github.event.workflow_run.head_branch == 'main' }}"
        self.assertEqual(len(violations("w.yml", workflow("workflow_run", bare))), 1)
        gated = f"${{{{ ({WORKFLOW_RUN_GATE}) && github.event.workflow_run.head_branch == 'main' }}}}"
        self.assertEqual(violations("w.yml", workflow("workflow_run", gated)), [])

    def test_a_plain_pull_request_workflow_is_not_checked(self):
        doc = workflow("pull_request", "${{ startsWith(github.head_ref, 'lane/') }}")
        self.assertEqual(violations("w.yml", doc), [])

    def test_a_step_name_read_needs_the_job_gate(self):
        doc = _safe_load_yaml(
            "on:\n  pull_request_target:\njobs:\n  a:\n    runs-on: ubuntu-24.04\n    steps:\n"
            "      - if: startsWith(github.head_ref, 'lane/')\n        run: true\n")
        self.assertEqual(len(violations("w.yml", doc)), 1)


if __name__ == "__main__":
    unittest.main()
