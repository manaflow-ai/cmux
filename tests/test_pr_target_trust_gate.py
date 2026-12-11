#!/usr/bin/env python3
"""A privileged run never trusts a name: a fork picks its own branch name and PR title.

A pull_request_target job runs with the base repository's tokens, secrets and runners, even for a fork's pull
request. A fork can name its head branch `lane/anything` and title its pull request anything, so a job `if:` that
reads the head branch, the title or the author login decides nothing about where the code came from. merge
freeze's agent gate let a fork with a `lane/` head branch start its check on an owned secret runner.

This guard refuses, in every workflow that pull_request_target or workflow_run triggers, a job or step `if:` that
reads a name a fork chooses outside an `&&` group that also holds the repository check:
- pull_request_target: github.head_ref, the pull request's head.ref, its title, its author login, github.actor or
  github.triggering_actor, without SAME_REPOSITORY_GATE (tests/test_ci_fork_runner_routing.py) or the bare
  `github.event.pull_request.head.repo.full_name == github.repository`;
- workflow_run: workflow_run.head_branch (or its title, commit message or actor) without
  `github.event.workflow_run.head_repository.full_name == github.repository`.
A step's read is also covered when its job's `if:` holds the check at the top level. A check in an `||` beside the
read covers nothing.

Inside the gate a job may still narrow by author or branch (bots, an owner login, a `lane/` prefix): a fork can
never pass on a name alone.
"""
from __future__ import annotations

import re
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]

WORKFLOWS = ROOT / ".github" / "workflows"
GUARD = "[deterministic guard]"

PR_REPO_CHECK = "github.event.pull_request.head.repo.full_name == github.repository"
# The literal of tests/test_ci_fork_runner_routing.py SAME_REPOSITORY_GATE.
SAME_REPOSITORY_GATE = "github.event_name != 'pull_request_target' || " + PR_REPO_CHECK
RUN_REPO_CHECK = "github.event.workflow_run.head_repository.full_name == github.repository"
WORKFLOW_RUN_GATE = "github.event_name != 'workflow_run' || " + RUN_REPO_CHECK

# Jobs that read a name as the data they act on, not to decide whom to trust. Each names why a fork may pass.
NOT_A_TRUST_DECISION = {
    # Adds the `thunderdome` label to a pull request whose title names it, fork pull requests included by design
    # (its header); a convenience label nothing reads to hold or land, set on a GitHub-hosted runner for a fork.
    ("thunderdome-label.yml", "label"): "labels by title; the label gates nothing",
}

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


class Node:
    """One node of a GitHub Actions expression: `or`, `and`, `not` or an `atom` (a comparison or call)."""

    def __init__(self, kind: str, text: str, children: list["Node"] | None = None):
        self.kind, self.text, self.children = kind, " ".join(text.split()), children or []


class Parser:
    def __init__(self, text: str):
        self.text, self.at = text, 0

    def space(self) -> None:
        while self.at < len(self.text) and self.text[self.at] == " ":
            self.at += 1

    def peek(self, token: str) -> bool:
        self.space()
        return self.text.startswith(token, self.at)

    def parse(self, kind: str = "or") -> Node:
        part, token = ("and", "||") if kind == "or" else ("unary", "&&")
        start = self.at
        children = [self.unary() if part == "unary" else self.parse(part)]
        while self.peek(token):
            self.at += 2
            children.append(self.unary() if part == "unary" else self.parse(part))
        return children[0] if len(children) == 1 else Node(kind, self.text[start:self.at].strip(), children)

    def unary(self) -> Node:
        self.space()
        start = self.at
        if self.peek("!") and not self.text.startswith("!=", self.at):
            self.at += 1
            child = self.unary()
            return Node("not", self.text[start:self.at], [child])
        if self.peek("("):
            self.at += 1
            node = self.parse()
            self.space()
            if self.peek(")"):
                self.at += 1
            return node
        return self.atom()

    def atom(self) -> Node:
        start, depth, quote = self.at, 0, False
        while self.at < len(self.text):
            char = self.text[self.at]
            if char == "'":
                quote = not quote
            elif not quote:
                if char == "(":
                    depth += 1
                elif char == ")":
                    if depth == 0:
                        break
                    depth -= 1
                elif depth == 0 and self.text.startswith(("&&", "||"), self.at):
                    break
            self.at += 1
        return Node("atom", self.text[start:self.at])


def parse(text: str) -> Node:
    return Parser(strip_expression(text)).parse()


def gated(node: Node, gates: tuple[str, ...]) -> bool:
    return any(child.text in gates for child in node.children) if node.kind == "and" else node.text in gates


def ungated_reads(condition: str, pattern: "re.Pattern[str]", gates: tuple[str, ...]) -> list[str]:
    """The name reads in CONDITION that no enclosing `&&` group ANDs with the repository check."""
    found: list[str] = []

    def walk(node: Node, covered: bool) -> None:
        covered = covered or gated(node, gates)
        if node.kind == "atom":
            if not covered:
                found.extend(pattern.findall(node.text))
            return
        for child in node.children:
            walk(child, covered)

    walk(parse(condition), False)
    return sorted(set(found))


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
        if not isinstance(job, dict) or (name, job_name) in NOT_A_TRUST_DECISION:
            continue
        job_if = job.get("if")
        reads = [("if", job_if)] + [
            (f"step {step.get('name') or step.get('id') or index} if", step.get("if"))
            for index, step in enumerate(job.get("steps") or []) if isinstance(step, dict)]
        for pattern, gates, label in checks:
            job_gated = job_if is not None and gated(parse(str(job_if)), gates)
            for where, condition in reads:
                if condition is None or job_gated:
                    continue
                found = ungated_reads(str(condition), pattern, gates)
                if found:
                    out.append(f"{name}: job {job_name} {where} reads {', '.join(found)} outside an `&&` with {label}: "
                               "a fork chooses that name")
    return out


def all_violations() -> list[str]:
    out = []
    for path in sorted(WORKFLOWS.glob("*.y*ml")):
        doc = yaml.safe_load(path.read_text(encoding="utf-8"))
        if isinstance(doc, dict):
            out.extend(violations(path.name, doc))
    return out


def workflow(on: str, job_if: str) -> dict:
    return yaml.safe_load(f"on:\n  {on}:\njobs:\n  a:\n    if: \"{job_if}\"\n    runs-on: ubuntu-24.04\n"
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

    def test_a_gate_in_the_reads_own_and_group_covers_it(self):
        job_if = ("${{ github.event.workflow_run.event == 'pull_request' || "
                  f"({RUN_REPO_CHECK} && github.event.workflow_run.head_branch == 'main') }}}}")
        self.assertEqual(violations("w.yml", workflow("workflow_run", job_if)), [])
        uncovered = ("${{ (" + RUN_REPO_CHECK + " && github.event.workflow_run.event == 'push') || "
                     "github.event.workflow_run.head_branch == 'main' }}")
        self.assertEqual(len(violations("w.yml", workflow("workflow_run", uncovered))), 1)

    def test_a_negated_gate_covers_nothing(self):
        job_if = f"${{{{ !({PR_REPO_CHECK}) && startsWith(github.head_ref, 'lane/') }}}}"
        self.assertEqual(len(violations("w.yml", workflow("pull_request_target", job_if))), 1)

    def test_a_plain_pull_request_workflow_is_not_checked(self):
        doc = workflow("pull_request", "${{ startsWith(github.head_ref, 'lane/') }}")
        self.assertEqual(violations("w.yml", doc), [])

    def test_a_step_name_read_needs_the_job_gate(self):
        doc = yaml.safe_load(
            "on:\n  pull_request_target:\njobs:\n  a:\n    runs-on: ubuntu-24.04\n    steps:\n"
            "      - if: startsWith(github.head_ref, 'lane/')\n        run: true\n")
        self.assertEqual(len(violations("w.yml", doc)), 1)


if __name__ == "__main__":
    unittest.main()
