#!/usr/bin/env python3
"""guard_attribution.py turns a red guard into a named culprit and a fix.

The cases pin the parts that must stay right without a GitHub run: reading
the failed steps and assertions out of a real fast guard log, reading the
repository variables out of the check's log and diffing them, finding the
first failing commit, the mechanical fixes, the comments (one per PR, log
text fenced so it cannot break out), the tracking issue lifecycle, and the
workflow's trust split (a PR's code never runs; only `report` can write).
"""

from __future__ import annotations

import json
import os
import re
import subprocess
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path
from unittest import mock
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind (Local Network prompt): tools/test_python_http_server_no_lookup.py

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))

import guard_attribution as ga  # noqa: E402
import run_ci_guards  # noqa: E402
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)


# Trimmed from run 36199352592, a PR's "CI fast guards" job log.
CI_LOG = textwrap.dedent("""\
    2026-09-25T23:01:55.1Z ##[group]Run scripts/ci/guards-local.sh --no-stamp --jobs 8
    2026-09-25T23:01:55.1Z cmux guards: 1 groups, 57 steps, head cd0cdece70e0, base 028a1860776a, 8 workers
    2026-09-25T23:02:16.6Z   FAIL    0.4s  workflow-guard-tests / ci: Validate macOS jobs select a pinned Xcode
    2026-09-25T23:02:16.6Z ##[group]Validate macOS jobs select a pinned Xcode
    2026-09-25T23:02:16.6Z FAIL: cmux-terminal-client-xcframework.yml job build never runs scripts/select-ci-xcode.sh, so it builds with the image's default Xcode
    2026-09-25T23:02:16.6Z ##[endgroup]
    2026-09-25T23:02:37.3Z   FAIL    0.9s  workflow-guard-tests / ci: Validate fork runner routing
    2026-09-25T23:02:37.3Z ##[group]Validate fork runner routing
    2026-09-25T23:02:37.3Z FF....FF.......
    2026-09-25T23:02:37.3Z ======================================================================
    2026-09-25T23:02:37.3Z FAIL: test_every_fork_exercised_runner_has_a_hosted_path (__main__.ForkRunnerRoutingTests.test_every_fork_exercised_runner_has_a_hosted_path) (workflow='x.yml', line=41)
    2026-09-25T23:02:37.3Z No fork PR may queue forever on organization-only capacity.
    2026-09-25T23:02:37.3Z ----------------------------------------------------------------------
    2026-09-25T23:02:37.3Z Traceback (most recent call last):
    2026-09-25T23:02:37.3Z   File "/home/runner/work/cmux/cmux/tests/test_ci_fork_runner_routing.py", line 845, in test_every
    2026-09-25T23:02:37.3Z     self.assertTrue(
    2026-09-25T23:02:37.3Z AssertionError: False is not true : x.yml:41 has no GitHub-hosted macOS fork branch
    2026-09-25T23:02:37.3Z
    2026-09-25T23:02:37.3Z ======================================================================
    2026-09-25T23:02:37.3Z FAIL: test_no_workflow_falls_back_to_blacksmith_outside_manaflow_ai (__main__.ForkRunnerRoutingTests.test_no_workflow_falls_back_to_blacksmith_outside_manaflow_ai)
    2026-09-25T23:02:37.3Z Scheduled, dispatched and push-only workflows need a fork branch too.
    2026-09-25T23:02:37.3Z ----------------------------------------------------------------------
    2026-09-25T23:02:37.3Z Traceback (most recent call last):
    2026-09-25T23:02:37.3Z   File "/home/runner/work/cmux/cmux/tests/test_ci_fork_runner_routing.py", line 921, in test_no
    2026-09-25T23:02:37.3Z     self.assertEqual(errors, [], "\\n" + "\\n".join(errors))
    2026-09-25T23:02:37.3Z AssertionError: Lists differ: ["x.yml:41:[491 chars] }}"] != []
    2026-09-25T23:02:37.3Z
    2026-09-25T23:02:37.3Z First extra element 0:
    2026-09-25T23:02:37.3Z "x.yml:41: blacksmith-6vcpu-macos-15 is selectable outside manaflow-ai; start the expression with the owner fork branch"
    2026-09-25T23:02:37.3Z
    2026-09-25T23:02:37.3Z ----------------------------------------------------------------------
    2026-09-25T23:02:37.3Z Ran 14 tests in 0.703s
    2026-09-25T23:02:37.3Z
    2026-09-25T23:02:37.3Z FAILED (failures=2)
    2026-09-25T23:02:37.3Z ##[endgroup]
    2026-09-25T23:03:35.7Z failed: workflow-guard-tests / ci: Validate macOS jobs select a pinned Xcode; workflow-guard-tests / ci: Validate fork runner routing
    2026-09-25T23:03:35.7Z cmux guards: 55 steps passed, 2 failed, 0 skipped (Linux only) in 79.5s
    2026-09-25T23:03:35.7Z ##[error]Process completed with exit code 1.
    """)

# guards-local.sh output on a dev machine: ::group:: instead of ##[group].
LOCAL_LOG = textwrap.dedent("""\
    cmux guards: 1 groups, 57 steps, head 90e8953b0bb8, base 90e8953b0bb8, 8 workers
      FAIL    0.3s  workflow-guard-tests / ci: Validate runner label policy
    ::group::Validate runner label policy
    ...F.
    ======================================================================
    FAIL: test_every_runner_variable_a_workflow_reads_is_reported (__main__.TheReportSeesEveryRunnerVariable.test_every_runner_variable_a_workflow_reads_is_reported)
    ----------------------------------------------------------------------
    Traceback (most recent call last):
      File "tests/test_runner_label_policy.py", line 212, in test_every_runner_variable_a_workflow_reads_is_reported
        self.assertEqual(missing, set(), f"add to CMUX_CI_RUNNER_VARIABLES in {HEALTH_REPORT_WORKFLOW.name}")
    AssertionError: Items in the first set but not the second:
    'CI_SEED_KEEP_LOCAL_RUNNERS' : add to CMUX_CI_RUNNER_VARIABLES in ci-health-report.yml

    ----------------------------------------------------------------------
    Ran 5 tests in 0.1s

    FAILED (failures=1)
    ::endgroup::
    cmux guards: 56 steps passed, 1 failed, 0 skipped (Linux only) in 60.0s
    """)

# The variable check's step header as GitHub prints it: a multi-line value
# continues on lines without a timestamp.
VARS_LOG = textwrap.dedent("""\
    2026-09-25T23:06:57.9Z ##[group]Run python3 scripts/ci/check_repo_variables.py
    2026-09-25T23:06:57.9Z python3 scripts/ci/check_repo_variables.py
    2026-09-25T23:06:57.9Z shell: /usr/bin/bash -e {0}
    2026-09-25T23:06:57.9Z env:
    2026-09-25T23:06:57.9Z   GITHUB_REPO_NAME: manaflow-ai/cmux
    2026-09-25T23:06:57.9Z   CI_OWNED_POOL_SLOTS: {"glaeda-std-xcode-26.6": 42}
    2026-09-25T23:06:57.9Z   CMUX_CI_XCODE_APP_PR: /Applications/Xcode_26.6.app
    2026-09-25T23:06:57.9Z   CMUX_CI_RUNNER_VARIABLES: CI_PR_POOL_ORDER=
    LINUX_RUNNER=blacksmith-4vcpu-ubuntu-2404
    MACOS_RUNNER_PR={pr}

    2026-09-25T23:06:57.9Z ##[endgroup]
    2026-09-25T23:06:58.0Z {result}
    """)


def fake_tree(root: Path, *, with_exemptions: bool = True) -> ga.Tree:
    workflows = root / ".github/workflows"
    workflows.mkdir(parents=True)
    block = "          CMUX_CI_RUNNER_VARIABLES: |\n            LINUX_RUNNER=${{ vars.LINUX_RUNNER }}\n" \
            "            WINDOWS_RUNNER=${{ vars.WINDOWS_RUNNER }}\n        run: true\n"
    (workflows / "ci-health-report.yml").write_text("jobs:\n  r:\n    steps:\n      - env:\n" + block)
    (workflows / "ci-repo-variables.yml").write_text("jobs:\n  r:\n    steps:\n      - env:\n" + block)
    (workflows / "new.yml").write_text(
        "jobs:\n  a:\n    runs-on: ${{ vars.MACOS_RUNNER_NEW || 'macos-15' }}\n"
        "  b:\n    runs-on: ubuntu-24.04\n    env:\n      KEEP: ${{ vars.CI_FOO_RUNNERS }}\n")
    (root / "tests").mkdir()
    exemptions = 'NON_LABEL_RUNNER_VARIABLES = {"CI_SEED_KEEP_LOCAL_RUNNERS"}\n' if with_exemptions else ""
    (root / "tests/test_runner_label_policy.py").write_text("import re\n" + exemptions)
    return ga.Tree(root)


REPORT_FAILURE = ga.TestFailure(
    "TheReportSeesEveryRunnerVariable.test_every_runner_variable_a_workflow_reads_is_reported",
    "AssertionError: Items in the first set but not the second:\n'CI_FOO_RUNNERS'\n'MACOS_RUNNER_NEW' : "
    "add to CMUX_CI_RUNNER_VARIABLES in ci-health-report.yml",
)


class ReadingTheLog(unittest.TestCase):
    def test_ci_log_steps_tests_and_assertions(self) -> None:
        steps = ga.parse_guard_log(CI_LOG)
        self.assertEqual([s.step for s in steps],
                         ["Validate macOS jobs select a pinned Xcode", "Validate fork runner routing"])
        xcode, routing = steps
        self.assertEqual(xcode.tests[0].test, "")
        self.assertIn("never runs scripts/select-ci-xcode.sh", xcode.tests[0].message)
        self.assertEqual(len(routing.tests), 2)
        self.assertEqual(routing.tests[0].test,
                         "ForkRunnerRoutingTests.test_every_fork_exercised_runner_has_a_hosted_path "
                         "(workflow='x.yml', line=41)")
        self.assertTrue(routing.tests[0].message.startswith("AssertionError: False is not true"))
        self.assertNotIn("Traceback", routing.tests[0].message)
        self.assertIn("start the expression with the owner fork branch", routing.tests[1].message)

    def test_local_output_reads_the_same(self) -> None:
        (step,) = ga.parse_guard_log(LOCAL_LOG)
        self.assertEqual(step.step, "Validate runner label policy")
        self.assertIn("'CI_SEED_KEEP_LOCAL_RUNNERS' : add to CMUX_CI_RUNNER_VARIABLES", step.tests[0].message)

    def test_summary_line_names_failed_steps(self) -> None:
        self.assertEqual(ga.failed_steps_summary(CI_LOG),
                         {"Validate macOS jobs select a pinned Xcode", "Validate fork runner routing"})
        self.assertIsNone(ga.failed_steps_summary("nothing here\n"))


class RepositoryVariables(unittest.TestCase):
    def test_values_from_the_step_header_and_their_diff(self) -> None:
        green = ga.variable_values(ga.parse_step_env(VARS_LOG.replace("{pr}", "blacksmith-6vcpu-macos-26").replace("{result}", "repository variables: ok")))
        self.assertEqual(green["MACOS_RUNNER_PR"], "blacksmith-6vcpu-macos-26")
        self.assertEqual(green["CI_OWNED_POOL_SLOTS"], '{"glaeda-std-xcode-26.6": 42}')
        self.assertEqual(green["CI_PR_POOL_ORDER"], "")
        self.assertNotIn("GITHUB_REPO_NAME", green)
        red_log = VARS_LOG.replace("{pr}", "glaeda-std-xcode-26.6").replace(
            "{result}", "##[error]MACOS_RUNNER_PR is an owned label; use the picker")
        red = ga.variable_values(ga.parse_step_env(red_log))
        self.assertEqual(ga.variable_changes(red, green),
                         [{"name": "MACOS_RUNNER_PR", "old": "blacksmith-6vcpu-macos-26", "new": "glaeda-std-xcode-26.6"}])
        self.assertEqual(ga.error_annotations(red_log), ["MACOS_RUNNER_PR is an owned label; use the picker"])

    def test_the_issue_says_what_changed_and_how_to_restore_it(self) -> None:
        report = {"kind": "repo-variables", "run_url": "u", "errors": ["MACOS_RUNNER_PR is an owned label"],
                  "changes": [{"name": "MACOS_RUNNER_PR", "old": "blacksmith-6vcpu-macos-26", "new": "glaeda-std"}],
                  "green_run_url": "g", "state": "red", "branch": "main"}
        body = ga.render_issue(report, {}, {})
        self.assertIn("gh variable set MACOS_RUNNER_PR --repo manaflow-ai/cmux --body blacksmith-6vcpu-macos-26", body)
        self.assertEqual(ga.headline(report), "culprit: CI repository variables red, changed MACOS_RUNNER_PR")


class FirstFailingCommit(unittest.TestCase):
    def probe_for(self, broken_at: dict[str, int], commits: list[str], calls: list | None = None):
        def probe(sha: str, steps: set[str]) -> dict[str, bool]:
            if calls is not None:
                calls.append(sha)
            return {step: commits.index(sha) < broken_at[step] for step in steps}
        return probe

    def test_the_only_commit_needs_no_run(self) -> None:
        calls: list[str] = []
        verdict = ga.first_failing(["c1"], {"s"}, self.probe_for({"s": 0}, ["c1"], calls), True)
        self.assertEqual(verdict["s"]["sha"], "c1")
        self.assertEqual(calls, [])

    def test_each_commit_in_a_batch_is_run_until_each_step_fails(self) -> None:
        commits = ["c1", "c2", "c3", "c4"]
        calls: list[str] = []
        verdict = ga.first_failing(commits, {"a", "b"}, self.probe_for({"a": 1, "b": 2}, commits, calls), True)
        self.assertEqual((verdict["a"]["sha"], verdict["b"]["sha"]), ("c2", "c3"))
        self.assertEqual(calls, ["c1", "c2", "c3"])

    def test_no_baseline_and_red_from_the_start_names_nobody(self) -> None:
        commits = ["c1", "c2"]
        verdict = ga.first_failing(commits, {"a"}, self.probe_for({"a": 0}, commits), False)
        self.assertIsNone(verdict["a"]["sha"])

    def test_a_step_that_passes_alone_everywhere_is_left_unattributed(self) -> None:
        commits = ["c1", "c2"]
        verdict = ga.first_failing(commits, {"a"}, self.probe_for({"a": 9}, commits), True)
        self.assertIsNone(verdict["a"]["sha"])

    def test_an_unrunnable_probe_is_never_read_as_a_pass(self) -> None:
        commits = [f"c{i}" for i in range(ga.MAX_LINEAR_COMMITS * 4)]
        verdict = ga.first_failing(commits, {"a"}, lambda sha, steps: {s: None for s in steps}, True)
        self.assertIsNone(verdict["a"]["sha"])
        self.assertIn("could not be run", verdict["a"]["method"])

    def test_a_long_range_is_halved(self) -> None:
        commits = [f"c{i}" for i in range(ga.MAX_BISECT_COMMITS * 3)]
        calls: list[str] = []
        verdict = ga.first_failing(commits, {"a"}, self.probe_for({"a": 77}, commits, calls), True)
        self.assertEqual(verdict["a"]["sha"], "c77")
        self.assertLessEqual(len(calls), 8)


class MechanicalFixes(unittest.TestCase):
    def test_label_goes_in_both_lists_and_a_name_list_is_exempted(self) -> None:
        with tempfile.TemporaryDirectory() as temp:
            tree = fake_tree(Path(temp))
            fix = ga.fix_runner_variable_report(REPORT_FAILURE, tree)
            self.assertIn("`MACOS_RUNNER_NEW` picks a `runs-on:` label", fix.hint)
            self.assertIn("`CI_FOO_RUNNERS` is read by no `runs-on:`", fix.hint)
            self.assertIn("NON_LABEL_RUNNER_VARIABLES", fix.hint)
            changed = fix.edit(tree)
            self.assertEqual(sorted(changed), sorted([ga.HEALTH_REPORT, ga.REPO_VARIABLES, ga.LABEL_POLICY_TEST]))
            for path in (ga.HEALTH_REPORT, ga.REPO_VARIABLES):
                self.assertEqual(ga.runner_block(tree.read(path)), [
                    "LINUX_RUNNER=${{ vars.LINUX_RUNNER }}", "MACOS_RUNNER_NEW=${{ vars.MACOS_RUNNER_NEW }}",
                    "WINDOWS_RUNNER=${{ vars.WINDOWS_RUNNER }}"])
            self.assertIn('NON_LABEL_RUNNER_VARIABLES = {"CI_FOO_RUNNERS", "CI_SEED_KEEP_LOCAL_RUNNERS"}',
                          tree.read(ga.LABEL_POLICY_TEST))
            self.assertEqual(fix.edit(tree), [])  # idempotent

    def test_without_the_exemption_set_a_name_list_gets_a_hint_only(self) -> None:
        with tempfile.TemporaryDirectory() as temp:
            tree = fake_tree(Path(temp), with_exemptions=False)
            failure = ga.TestFailure("t", "'CI_FOO_RUNNERS' : add to CMUX_CI_RUNNER_VARIABLES in ci-health-report.yml")
            fix = ga.fix_runner_variable_report(failure, tree)
            self.assertIsNone(fix.edit)
            self.assertIn("exemptions in `tests/test_runner_label_policy.py`", fix.hint)

    def test_the_repository_variable_list_is_synced_to_the_report(self) -> None:
        with tempfile.TemporaryDirectory() as temp:
            tree = fake_tree(Path(temp))
            report = tree.read(ga.HEALTH_REPORT)
            tree.write(ga.HEALTH_REPORT, ga.add_block_line(report, "MACOS_RUNNER_26"))
            failure = ga.TestFailure("Wiring.test_same_runner_variables_as_the_health_report", "Lists differ")
            fix = ga.fix_runner_variable_lists_equal(failure, tree)
            self.assertEqual(fix.edit(tree), [ga.REPO_VARIABLES])
            self.assertEqual(ga.runner_block(tree.read(ga.REPO_VARIABLES)), ga.runner_block(tree.read(ga.HEALTH_REPORT)))

    def test_an_unregistered_test_gets_the_registry_writer(self) -> None:
        failure = ga.TestFailure("", "Run python3 scripts/ci/validate_test_execution_registry.py --write, or paste")
        fix = ga.fix_test_registry(failure, ga.Tree(ROOT))
        self.assertEqual(fix.command, "python3 scripts/ci/validate_test_execution_registry.py --write")

    def test_the_real_seed_variable_is_a_name_list(self) -> None:
        self.assertFalse(ga.runs_on_label(ga.Tree(ROOT), "CI_SEED_KEEP_LOCAL_RUNNERS"))
        self.assertTrue(ga.runs_on_label(ga.Tree(ROOT), "MACOS_RUNNER_PR"))

    def test_a_commit_tree_is_read_only(self) -> None:
        head = subprocess.run(["git", "-C", str(ROOT), "rev-parse", "HEAD"], capture_output=True, text=True).stdout.strip()
        tree = ga.Tree(ROOT, head)
        self.assertIn("ci-guards.yml", tree.workflows())
        with self.assertRaises(RuntimeError):
            tree.write("x", "y")


class Comments(unittest.TestCase):
    def step(self, **extra) -> dict:
        base = {"step": "Validate runner label policy", "label": "workflow-guard-tests / ci",
                "tests": [{"test": "T.test_x", "message": "AssertionError: ```\n@everyone"}], "excerpt": "",
                "command": "python3 tests/test_runner_label_policy.py",
                "reproduce": ga.reproduce("Validate runner label policy"),
                "fix": {"hints": ["add it to `NON_LABEL_RUNNER_VARIABLES`."]}}
        base.update(extra)
        return base

    def test_log_text_stays_inside_its_fence(self) -> None:
        text = "\n".join(ga.render_step(self.step()))
        self.assertIn("````\nAssertionError: ```\n@everyone\n````", text)
        self.assertEqual(ga.code("a`b\nc @x"), "`a'b c @x`")

    def test_culprit_comment_names_the_fix_and_pings_author_and_merger(self) -> None:
        culprit = {"pr": 14724, "sha": "90e8953b0bb8", "author": "alice", "merger": "bob", "method": "the only commit"}
        report = {"workflow": ga.FAST_WORKFLOW, "run_url": "https://run", "kind": "fast-guards", "branch": "main",
                  "state": "red", "steps": [self.step(culprit=culprit)]}
        body = ga.render_culprit_comment(report, 14724, report["steps"], 900, None)
        self.assertTrue(body.startswith("<!-- cmux-guard-culprit pr=14724 steps="))
        self.assertIn("**This PR broke `CI fast guards` on main.**", body)
        self.assertIn("add it to `NON_LABEL_RUNNER_VARIABLES`.", body)
        self.assertIn("scripts/ci/guards-local.sh --step 'Validate runner label policy'", body)
        self.assertTrue(body.rstrip().endswith("Tracking: #900. @alice @bob"))
        self.assertEqual(ga.headline(report), "culprit: CI fast guards red since #14724 by @alice, merged by @bob")

    def test_pr_comment_marks_a_step_that_is_red_on_main(self) -> None:
        report = {"state": "red", "sha": "abc", "run_url": "u", "steps": [
            self.step(red_on_main={"culprit": {"pr": 14724, "author": "alice"}, "issue": 900}),
            self.step(step="Validate fork runner routing")]}
        body = ga.render_pr_comment(report)
        self.assertTrue(body.startswith(ga.PR_MARKER))
        self.assertIn("red on main too, not this PR", body)
        self.assertIn("since #14724 by @alice (#900)", body)
        self.assertIn("### `Validate fork runner routing`", body)
        self.assertIn("passes on `abc`", ga.render_pr_comment({"state": "green", "sha": "abc", "run_url": "u"}))

    def test_a_green_fast_guard_comment_does_not_read_as_green_ci(self) -> None:
        # #17074: "`CI fast guards` passes" was the only bot comment while its app-host tests were red.
        body = ga.render_pr_comment({"state": "green", "sha": "abc", "run_url": "u"})
        self.assertIn("covers only the fast guards, not CI", body)
        self.assertIn("`ci-status`", body)


class Robustness(unittest.TestCase):
    def test_commit_pull_lookup_paginates(self) -> None:
        gh = ga.GitHub("manaflow-ai/cmux", "token")
        first_page = [{"number": index} for index in range(ga.API_PAGE_SIZE)]
        second_page = [{"number": ga.API_PAGE_SIZE}]
        calls = []

        def get(path):
            calls.append(path)
            return first_page if path.endswith("page=1") else second_page

        gh.get = get  # type: ignore[method-assign]
        self.assertEqual(gh.commit_pulls("a" * 40), first_page + second_page)
        self.assertEqual(calls, [
            "repos/manaflow-ai/cmux/commits/" + ("a" * 40) + "/pulls?per_page=100&page=1",
            "repos/manaflow-ai/cmux/commits/" + ("a" * 40) + "/pulls?per_page=100&page=2",
        ])

    def test_commit_pull_lookup_rejects_an_unbounded_inventory(self) -> None:
        gh = ga.GitHub("manaflow-ai/cmux", "token")
        full_page = [{"number": index} for index in range(ga.API_PAGE_SIZE)]
        gh.get = lambda path: full_page  # type: ignore[method-assign]
        with self.assertRaisesRegex(RuntimeError, "more than 1000 pull requests"):
            gh.commit_pulls("b" * 40)

    def test_jobs_paginate_the_exact_workflow_attempt(self) -> None:
        gh = ga.GitHub("manaflow-ai/cmux", "token")
        calls = []
        first_page = [{"id": index, "name": "other"} for index in range(100)]

        def get(path):
            calls.append(path)
            if path.endswith("page=1"):
                return {"jobs": first_page}
            self.assertTrue(path.endswith("page=2"))
            return {"jobs": [{"id": 42, "name": ga.FAST_WORKFLOW}]}

        gh.get = get  # type: ignore[method-assign]
        self.assertEqual(gh.jobs(9, run_attempt=3)[-1]["id"], 42)
        self.assertEqual(calls, [
            "repos/manaflow-ai/cmux/actions/runs/9/attempts/3/jobs?per_page=100&page=1",
            "repos/manaflow-ai/cmux/actions/runs/9/attempts/3/jobs?per_page=100&page=2",
        ])

    def test_guard_conclusion_overrides_an_unrelated_ci_failure(self) -> None:
        gh = ga.GitHub("manaflow-ai/cmux", "token")
        gh.guard_job = lambda run: {"id": 42, "name": ga.FAST_WORKFLOW, "conclusion": "success"}  # type: ignore[method-assign]
        gh.comments = lambda number: [{"id": 1, "body": ga.PR_MARKER}]  # type: ignore[method-assign]
        run = {
            "id": 9,
            "run_attempt": 2,
            "name": "CI",
            "path": ".github/workflows/ci.yml",
            "event": "pull_request",
            "conclusion": "failure",
            "pull_requests": [{"number": 7, "base": {"repo": {
                "url": "https://api.github.com/repos/manaflow-ai/cmux",
            }} }],
        }
        selected = ga.authoritative_guard_run(gh, run)
        self.assertEqual(selected["conclusion"], "success")
        self.assertEqual(ga.analyze_pr(gh, selected, ROOT, "")["state"], "green")

    def test_cancelled_or_skipped_guard_has_no_verdict(self) -> None:
        gh = ga.GitHub("manaflow-ai/cmux", "token")
        run = {
            "id": 9,
            "run_attempt": 2,
            "name": "CI",
            "path": ".github/workflows/ci.yml",
            "event": "pull_request",
            "conclusion": "cancelled",
        }
        for conclusion in ("cancelled", "skipped"):
            with self.subTest(conclusion=conclusion):
                gh.guard_job = lambda run, conclusion=conclusion: {  # type: ignore[method-assign]
                    "id": 42, "name": ga.FAST_WORKFLOW, "conclusion": conclusion,
                }
                self.assertIsNone(ga.authoritative_guard_run(gh, run))

    def test_fast_guard_log_selection_excludes_unrelated_failed_jobs(self) -> None:
        gh = ga.GitHub("manaflow-ai/cmux", "token")
        paths = []
        gh.get = lambda path: (paths.append(path) or {  # type: ignore[method-assign]
            "jobs": [
                {"id": 1, "name": ga.FAST_WORKFLOW, "conclusion": "failure"},
                {"id": 2, "name": "Fast static checks", "conclusion": "failure"},
            ]
        })
        gh.request = lambda method, path, text=False: f"log:{path}"  # type: ignore[method-assign]
        self.assertEqual(
            gh.failed_log(9, run_attempt=4, job_name=ga.FAST_WORKFLOW),
            "log:repos/manaflow-ai/cmux/actions/jobs/1/logs",
        )
        self.assertEqual(paths, [
            "repos/manaflow-ai/cmux/actions/runs/9/attempts/4/jobs?per_page=100&page=1",
        ])

    def test_an_older_checkout_the_runner_cannot_plan_counts_as_unknown(self) -> None:
        with tempfile.TemporaryDirectory() as temp:
            runner = Path(temp) / "runner"
            (runner / "scripts/ci").mkdir(parents=True)
            script = runner / "scripts/ci/guards-local.sh"
            script.write_text("#!/bin/sh\necho 'ci-guards.yml has no step named x' >&2\nexit 2\n")
            script.chmod(0o755)
            self.assertEqual(ga.run_steps(runner, ROOT, {"a", "b"}), {"a": None, "b": None})

    def test_only_this_repositorys_pull_request_counts(self) -> None:
        fork = {"number": 3, "base": {"repo": {"name": "cmux", "url": "https://api.github.com/repos/someone/cmux"}}}
        ours = {"number": 9, "base": {"repo": {"name": "cmux", "url": "https://api.github.com/repos/manaflow-ai/cmux"}}}
        gh = ga.GitHub("manaflow-ai/cmux", "t")
        self.assertEqual(ga.pr_number(gh, {"pull_requests": [fork, ours]}), 9)

    def test_a_green_run_between_resets_what_the_issue_knows(self) -> None:
        # CI checks out one commit, so build the history here.
        with tempfile.TemporaryDirectory() as temp:
            repo = Path(temp)
            subprocess.run(["git", "init", "-q", str(repo)], check=True)
            shas = []
            for n in range(3):
                subprocess.run(["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q",
                                "--allow-empty", "-m", str(n)], check=True)
                shas.append(ga.git(repo, "rev-parse", "HEAD"))
            old, middle, red = shas
            runs = [{"conclusion": "success", "head_sha": middle}]
            self.assertTrue(ga.green_since(runs, repo, old, red))
            self.assertFalse(ga.green_since(runs, repo, middle, red))
            self.assertFalse(ga.green_since([{"conclusion": "failure", "head_sha": middle}], repo, old, red))

    def test_a_flood_of_fake_failures_stays_under_githubs_body_limit(self) -> None:
        steps = [{"step": f"s{i}", "tests": [{"test": "t", "message": "x" * 1400}] * 4, "excerpt": "",
                  "reproduce": "r", "fix": {}} for i in range(500)]
        body = ga.render_pr_comment({"state": "red", "sha": "a", "run_url": "u", "steps": steps})
        self.assertLess(len(body), 65536)
        self.assertIn("more failed steps in the run log", body)

    def test_only_a_verified_patch_becomes_a_fix_pr(self) -> None:
        report = {"branch": "main", "state": "red", "fix": {"patch": "diff\n", "verified": False, "steps": ["s"]}}
        self.assertEqual(ga.fix_patch(report), "")
        report["fix"]["verified"] = True
        self.assertEqual(ga.fix_patch(report), "diff\n")
        self.assertEqual(ga.fix_patch({**report, "branch": "pr"}), "")


class FakeGitHub:
    def __init__(self, issues=(), comments=None):
        self.issues, self.comment_map, self.calls = list(issues), comments or {}, 0

    def open_issues(self):
        return self.issues

    def comments(self, number):
        return self.comment_map.get(number, [])


class Reporting(unittest.TestCase):
    def red_report(self, known: bool = False) -> dict:
        culprit = {"pr": 14724, "sha": "90e8953b0bb8", "author": "alice", "merger": "alice", "method": "only"}
        return {"kind": "fast-guards", "workflow": ga.FAST_WORKFLOW, "branch": "main", "state": "red", "sha": "abc",
                "run_url": "u", "steps": [{"step": "S", "tests": [], "excerpt": "boom", "reproduce": "r",
                                           "culprit": culprit, "known": known, "fix": {"hints": ["h"]}}]}

    def writes(self, gh, report, fix_prs=None) -> list[str]:
        writer = ga.Writer(None, True)
        ga.report_main(writer, gh, "manaflow-ai/cmux", report, fix_prs or {})
        return [entry.splitlines()[0] for entry in writer.log]

    def test_first_red_opens_one_issue_and_comments_on_the_culprit(self) -> None:
        self.assertEqual(self.writes(FakeGitHub(), self.red_report()), [
            "--- would POST repos/manaflow-ai/cmux/issues",
            "--- would POST repos/manaflow-ai/cmux/issues/14724/comments"])

    def test_a_still_red_main_updates_the_issue_and_does_not_comment_again(self) -> None:
        issue = {"number": 900, "body": ga.ISSUE_MARKER.format(kind="fast-guards") + "\nold"}
        self.assertEqual(self.writes(FakeGitHub([issue]), self.red_report(known=True)),
                         ["--- would PATCH repos/manaflow-ai/cmux/issues/900"])

    def test_the_culprit_comment_is_edited_not_repeated(self) -> None:
        report = self.red_report()
        existing = ga.render_culprit_comment(report, 14724, report["steps"], 0, None)
        gh = FakeGitHub(comments={14724: [{"id": 5, "body": existing}]})
        self.assertEqual(self.writes(gh, report), ["--- would POST repos/manaflow-ai/cmux/issues"])

    def test_green_closes_the_issue(self) -> None:
        issue = {"number": 900, "body": ga.ISSUE_MARKER.format(kind="fast-guards")}
        green = {"kind": "fast-guards", "workflow": ga.FAST_WORKFLOW, "branch": "main", "state": "green", "sha": "d"}
        self.assertEqual(self.writes(FakeGitHub([issue]), green), [
            "--- would POST repos/manaflow-ai/cmux/issues/900/comments",
            "--- would PATCH repos/manaflow-ai/cmux/issues/900"])
        self.assertEqual(self.writes(FakeGitHub(), green), [])

    def test_the_issue_carries_its_state_for_the_next_run(self) -> None:
        body = ga.render_issue(self.red_report(), {"S": {"culprit": {"pr": 14724}}}, {})
        self.assertEqual(ga.issue_data({"body": body})["steps"]["S"]["culprit"]["pr"], 14724)

    def test_tree_workflows_batches_git_cat_file_and_analyze_overlaps_reads(self) -> None:
        import http.server
        import threading
        from unittest import mock

        with tempfile.TemporaryDirectory() as td:
            repo = Path(td)
            subprocess.run(["git", "-C", str(repo), "init", "-q", "-b", "main"], check=True)
            subprocess.run(["git", "-C", str(repo), "config", "maintenance.auto", "false"], check=True)
            wf = repo / ".github/workflows"
            wf.mkdir(parents=True)
            (wf / "a.yml").write_text("name: A\n", encoding="utf-8")
            (wf / "b.yaml").write_text("name: B\n", encoding="utf-8")
            (wf / "README.md").write_text("ignore\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(repo), "add", "."], check=True)
            subprocess.run(["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@e",
                            "commit", "-q", "-m", "init"], check=True)
            rev = subprocess.run(["git", "-C", str(repo), "rev-parse", "HEAD"],
                                 check=True, capture_output=True, text=True).stdout.strip()
            self.assertEqual(ga.Tree(repo, rev).workflows(), {"a.yml": "name: A\n", "b.yaml": "name: B\n"})

            # GitHub.request follows 302 redirects (e.g. job logs) without forwarding Authorization.
            blob_auths: list[str | None] = []

            class BlobHandler(http.server.BaseHTTPRequestHandler):
                protocol_version = "HTTP/1.1"
                def log_message(self, *a): pass
                def do_GET(self):
                    blob_auths.append(self.headers.get("Authorization"))
                    body = b"job log text\n"
                    self.send_response(200)
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)

            blob_srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), BlobHandler)
            threading.Thread(target=blob_srv.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True).start()
            self.addCleanup(blob_srv.shutdown)
            self.addCleanup(blob_srv.server_close)
            blob_url = f"http://127.0.0.1:{blob_srv.server_address[1]}/log"

            class ApiHandler(http.server.BaseHTTPRequestHandler):
                protocol_version = "HTTP/1.1"
                def log_message(self, *a): pass
                def do_GET(self):
                    self.send_response(302)
                    self.send_header("Location", blob_url)
                    self.send_header("Content-Length", "0")
                    self.end_headers()

            api_srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), ApiHandler)
            threading.Thread(target=api_srv.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True).start()
            self.addCleanup(api_srv.shutdown)
            self.addCleanup(api_srv.server_close)
            api_base = f"http://127.0.0.1:{api_srv.server_address[1]}"

            gh_client = ga.GitHub("o/r", "secret-tok", api=api_base)
            self.assertEqual(gh_client.request("GET", "repos/o/r/actions/jobs/1/logs", text=True), "job log text\n")
            self.assertEqual(blob_auths, [None])

            # analyze_fast_main overlaps open_issues() and main_runs().
            bar = threading.Barrier(2, timeout=5.0)
            class ParallelGH(FakeGitHub):
                def open_issues(self):
                    bar.wait()
                    return []
                def main_runs(self, workflow, extra=""):
                    bar.wait()
                    return []

            out = ga.analyze_fast_main(ParallelGH(), {"id": 1, "head_sha": rev, "conclusion": "failure"},
                                       repo, "", rev)
            self.assertEqual(out["state"], "red")

    def test_a_pr_report_is_the_guards_line_of_the_status_comment(self) -> None:
        report = {"branch": "pr", "state": "red", "pr": 7, "sha": "abc", "run_url": "u", "steps": []}
        writer = ga.Writer(None, True)
        ga.report_pr(writer, FakeGitHub(), "manaflow-ai/cmux", report)
        self.assertEqual(writer.log[0].splitlines()[0], "--- would POST repos/manaflow-ai/cmux/issues/7/comments")
        self.assertTrue(writer.log[0].splitlines()[1].startswith(ga.pr_status.MARKER))
        writer = ga.Writer(None, True)
        status = ga.pr_status.render({"bead": "Bead: `cx-abc1`", "guards": ga.PR_MARKER + "\nold"})
        gh = FakeGitHub(comments={7: [{"id": 3, "body": status, "user": {"login": ga.pr_status.BOT}}]})
        ga.report_pr(writer, gh, "manaflow-ai/cmux", {**report, "state": "green"})
        self.assertEqual(writer.log[0].splitlines()[0], "--- would PATCH repos/manaflow-ai/cmux/issues/comments/3")
        sections = ga.pr_status.parse(writer.log[0].split("\n", 1)[1])
        self.assertEqual(sections["bead"], "Bead: `cx-abc1`")
        self.assertIn("passes on `abc`", sections["guards"])
        # A guards comment from before the status comment is edited into one, not left beside it.
        writer = ga.Writer(None, True)
        gh = FakeGitHub(comments={7: [{"id": 4, "body": ga.PR_MARKER + "\nold", "user": {"login": ga.pr_status.BOT}}]})
        ga.report_pr(writer, gh, "manaflow-ai/cmux", {**report, "state": "green"})
        self.assertEqual(writer.log[0].splitlines()[0], "--- would PATCH repos/manaflow-ai/cmux/issues/comments/4")
        writer = ga.Writer(None, True)
        ga.report_pr(writer, FakeGitHub(), "manaflow-ai/cmux", {**report, "state": "green"})
        self.assertEqual(writer.log, [])  # never red here: nothing to say


class StepSelection(unittest.TestCase):
    def test_a_stateful_group_keeps_the_steps_before_the_one_asked_for(self) -> None:
        steps = [run_ci_guards.Step(n, r, {}, None) for n, r in
                 (("a", "echo x >> $GITHUB_ENV"), ("b", "true"), ("c", "true"))]
        stateless = [run_ci_guards.Step(n, "true", {}, None) for n in ("a", "b", "c")]
        units = [run_ci_guards.Unit("j1", "g", steps), run_ci_guards.Unit("j2", "g", stateless)]
        selected = run_ci_guards.select_steps(units, {"b"})
        self.assertEqual([[s.name for s in u.steps] for u in selected], [["a", "b"], ["b"]])
        self.assertEqual(run_ci_guards.select_steps(units, {"zzz"}), [])

    def test_a_stateful_group_drops_earlier_steps_that_hand_no_state(self) -> None:
        # release-notary: one submodule step, then ~95 plain checks before its red one. Re-running all of them on
        # the base outran the 25-minute job and left the guard group cancelled (run 43380647537).
        steps = [run_ci_guards.Step("init", "git submodule update --init x", {}, None)]
        steps += [run_ci_guards.Step(f"plain{i}", "true", {}, None) for i in range(95)]
        steps += [run_ci_guards.Step("red", "false", {}, None), run_ci_guards.Step("after", "true", {}, None)]
        selected = run_ci_guards.select_steps([run_ci_guards.Unit("j", "release-notary", steps)], {"red"})
        self.assertEqual([s.name for s in selected[0].steps], ["init", "red"])



class _FakePrismdGuardsServer:
    def __init__(self, sock_path: str) -> None:
        import socket as _socket
        import threading as _threading

        self._sock_path = sock_path
        self._stop = _threading.Event()
        self.ac_store: dict[str, bytes] = {}
        self.put_headers: list[dict[str, str]] = []
        self.requests: list[tuple[str, str]] = []
        self._sock = _socket.socket(_socket.AF_UNIX, _socket.SOCK_STREAM)
        self._sock.bind(sock_path)
        self._sock.listen(16)
        self._sock.settimeout(0.2)
        self._thread = _threading.Thread(target=self._serve, daemon=True)
        self._thread.start()

    def _read_request(self, conn) -> tuple[str, str, dict[str, str], bytes] | None:
        buf = b""
        while b"\r\n\r\n" not in buf:
            chunk = conn.recv(4096)
            if not chunk:
                return None
            buf += chunk
        head, rest = buf.split(b"\r\n\r\n", 1)
        lines = head.decode("utf-8", errors="replace").split("\r\n")
        parts = lines[0].split(" ")
        if len(parts) < 2:
            return None
        method, raw_path = parts[0], parts[1]
        headers: dict[str, str] = {}
        for ln in lines[1:]:
            if ":" in ln:
                k, v = ln.split(":", 1)
                headers[k.strip().lower()] = v.strip()
        content_len = int(headers.get("content-length", "0") or "0")
        while len(rest) < content_len:
            chunk = conn.recv(min(65536, content_len - len(rest)))
            if not chunk:
                break
            rest += chunk
        return method, raw_path, headers, rest[:content_len]

    def _serve(self) -> None:
        import socket as _socket

        while not self._stop.is_set():
            try:
                conn, _ = self._sock.accept()
            except _socket.timeout:
                continue
            except OSError:
                break
            with conn:
                conn.settimeout(2.0)
                try:
                    parsed = self._read_request(conn)
                except OSError:
                    continue
                if parsed is None:
                    continue
                method, raw_path, headers, req_body = parsed
                path = raw_path.split("?", 1)[0]
                self.requests.append((method, path))
                if (method, path) == ("POST", "/v1/ac/has"):
                    req_json = json.loads(req_body.decode("utf-8"))
                    keys = req_json.get("keys") or []
                    present = [k for k in keys if f"/v1/ac/{k}" in self.ac_store]
                    missing = [k for k in keys if f"/v1/ac/{k}" not in self.ac_store]
                    body = json.dumps({"present": present, "missing": missing}).encode("utf-8")
                    status = "200 OK"
                elif path.startswith("/v1/ac/"):
                    if method == "PUT":
                        self.ac_store[path] = req_body
                        self.put_headers.append(headers)
                        body = b'{"ok":true}'
                        status = "201 Created"
                    elif method == "GET":
                        if path in self.ac_store:
                            body = self.ac_store[path]
                            status = "200 OK"
                        else:
                            body = b'{"error":"miss"}'
                            status = "404 Not Found"
                    else:
                        body = b'{"error":"method not allowed"}'
                        status = "405 Method Not Allowed"
                else:
                    body = b'{"error":"not found"}'
                    status = "404 Not Found"
                resp = (
                    f"HTTP/1.1 {status}\r\nContent-Type: application/json\r\n"
                    f"Content-Length: {len(body)}\r\nConnection: close\r\n\r\n"
                ).encode("utf-8") + body
                try:
                    conn.sendall(resp)
                except OSError:
                    pass

    def close(self) -> None:
        self._stop.set()
        try:
            self._sock.close()
        except OSError:
            pass
        self._thread.join(timeout=2.0)
        try:
            os.unlink(self._sock_path)
        except OSError:
            pass


class PrismActionCache(unittest.TestCase):
    def test_diff_and_history_steps_fail_closed_uncached(self) -> None:
        base_kw = dict(
            head_sha="1" * 40,
            head_tree="2" * 40,
            base_sha="3" * 40,
            base_tree="4" * 40,
            parent_tree="5" * 40,
            today_key={"cmux_now_epoch": "1767225600"},
        )
        plain_unit = run_ci_guards.Unit("workflow-guard-tests", "ci", [])
        hist_unit = run_ci_guards.Unit("workflow-guard-history", None, [])
        submod_unit = run_ci_guards.Unit("workflow-guard-submodule-forward-only", None, [])

        plain_step = run_ci_guards.Step("Plain guard", "python3 scripts/g1.py", {}, None)
        self.assertIsNotNone(run_ci_guards._prism_guard_step_cache_key(plain_unit, plain_step, **base_kw))
        # History & submodule forward-only jobs fail closed
        self.assertIsNone(run_ci_guards._prism_guard_step_cache_key(hist_unit, plain_step, **base_kw))
        self.assertIsNone(run_ci_guards._prism_guard_step_cache_key(submod_unit, plain_step, **base_kw))
        # Diff/history-reading commands or env fail closed
        for bad_step in (
            run_ci_guards.Step("Diff", "git diff origin/main..HEAD", {}, None),
            run_ci_guards.Step("Log", "git log -n 5", {}, None),
            run_ci_guards.Step("Parent", "python3 check.py HEAD^1", {}, None),
            run_ci_guards.Step("EnvBase", "python3 check.py", {"BASE_SHA": "abc"}, None),
            run_ci_guards.Step("EnvEvent", "python3 check.py", {"GITHUB_EVENT_PATH": "/tmp/e.json"}, None),
        ):
            self.assertIsNone(
                run_ci_guards._prism_guard_step_cache_key(plain_unit, bad_step, **base_kw),
                f"expected fail-closed None for {bad_step.name}",
            )
        # Missing head_tree fails closed
        self.assertIsNone(
            run_ci_guards._prism_guard_step_cache_key(plain_unit, plain_step, **{**base_kw, "head_tree": ""})
        )

    def test_end_to_end_prismd_ac_hit_invalidation_and_opt_out(self) -> None:
        run_guards_py = Path(run_ci_guards.__file__).resolve()
        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            root = Path(tmp)
            repo = root / "repo"
            (repo / ".github" / "workflows").mkdir(parents=True)
            (repo / "scripts").mkdir(parents=True)

            s1_count = root / "s1.count"
            s2_count = root / "s2.count"
            (repo / "scripts/g1.py").write_text(
                f"import os\nwith open({str(s1_count)!r}, 'a') as f: f.write('x\\n')\n"
                "p = os.environ.get('CMUX_GUARD_CHECK_RESULTS')\n"
                "if p:\n    with open(p, 'w') as cf: cf.write('1\tsubcheck-a\\n')\n"
                "print('g1 ok')\n",
                encoding="utf-8",
            )
            (repo / "scripts/g2.py").write_text(
                f"with open({str(s2_count)!r}, 'a') as f: f.write('x\\n')\nprint('g2 ok')\n",
                encoding="utf-8",
            )
            wf_yaml = (
                "name: CI Guards\n"
                "jobs:\n"
                "  workflow-guard-tests:\n"
                "    strategy:\n"
                "      matrix:\n"
                "        group: [ci]\n"
                "    steps:\n"
                "      - name: Guard One\n"
                "        run: python3 scripts/g1.py\n"
                "      - name: Guard Two\n"
                "        run: python3 scripts/g2.py\n"
            )
            (repo / ".github/workflows/ci-guards.yml").write_text(wf_yaml, encoding="utf-8")

            subprocess.run(["git", "init", "-q", str(repo)], check=True, timeout=10)
            subprocess.run(["git", "-C", str(repo), "add", "."], check=True, timeout=10)
            subprocess.run(
                ["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "-m", "c1"],
                check=True,
                timeout=10,
            )

            sock = os.path.join(tmp, "prismd.sock")
            srv = _FakePrismdGuardsServer(sock)
            try:
                env = {
                    "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
                    "HOME": str(root),
                    "PRISM_DAEMON_SOCKET": sock,
                    "CMUX_NOW_EPOCH": "1767225600",
                }
                res1 = root / "res1.json"
                j1 = root / "j1.json"
                p1 = subprocess.run(
                    [sys.executable, str(run_guards_py), "--root", str(repo), "--results", str(res1), "--json", str(j1), "--no-stamp"],
                    env=env, capture_output=True, text=True, timeout=20, check=False,
                )
                self.assertEqual(p1.returncode, 0, p1.stdout + p1.stderr)
                self.assertEqual(len(s1_count.read_text().splitlines()), 1)
                self.assertEqual(len(s2_count.read_text().splitlines()), 1)
                self.assertEqual(len(srv.ac_store), 2)
                self.assertTrue(all(k.startswith("/v1/ac/ci-guards/") for k in srv.ac_store), list(srv.ac_store))
                self.assertTrue(all(h.get("x-prism-ttl-seconds") == "604800" for h in srv.put_headers))
                self.assertIn(("POST", "/v1/ac/has"), srv.requests)

                # Warm hit preserves subchecks & JSON cache tag without re-running scripts
                res2 = root / "res2.json"
                j2 = root / "j2.json"
                p2 = subprocess.run(
                    [sys.executable, str(run_guards_py), "--root", str(repo), "--results", str(res2), "--json", str(j2), "--no-stamp"],
                    env=env, capture_output=True, text=True, timeout=20, check=False,
                )
                self.assertEqual(p2.returncode, 0, p2.stdout + p2.stderr)
                self.assertIn("2 cached (prismd)", p2.stdout)
                self.assertEqual(len(s1_count.read_text().splitlines()), 1)
                self.assertEqual(len(s2_count.read_text().splitlines()), 1)
                r2 = json.loads(res2.read_text(encoding="utf-8"))
                self.assertTrue(r2.get("Guard One :: subcheck-a"))
                j2_data = json.loads(j2.read_text(encoding="utf-8"))
                self.assertTrue(all(st.get("cache") == "prismd" for st in j2_data["steps"]))

                # Opt-outs: --no-prism-cache, CMUX_PRISMD_DISABLE=1, PRISM_DAEMON_SOCKET=""
                for extra_args, env_override in (
                    (["--no-prism-cache"], {}),
                    ([], {"CMUX_PRISMD_DISABLE": "1"}),
                    ([], {"PRISM_DAEMON_SOCKET": ""}),
                ):
                    p_opt = subprocess.run(
                        [sys.executable, str(run_guards_py), "--root", str(repo), "--no-stamp", *extra_args],
                        env={**env, **env_override}, capture_output=True, text=True, timeout=20, check=False,
                    )
                    self.assertEqual(p_opt.returncode, 0, p_opt.stdout + p_opt.stderr)
                    self.assertNotIn("cached (prismd)", p_opt.stdout)
                self.assertEqual(len(s1_count.read_text().splitlines()), 4)

                # Dirty tree fails closed (no cached hit)
                (repo / "scripts/g2.py").write_text(
                    f"with open({str(s2_count)!r}, 'a') as f: f.write('x\\n')\nprint('g2 dirty')\n",
                    encoding="utf-8",
                )
                p_dirty = subprocess.run(
                    [sys.executable, str(run_guards_py), "--root", str(repo), "--no-stamp"],
                    env=env, capture_output=True, text=True, timeout=20, check=False,
                )
                self.assertEqual(p_dirty.returncode, 0, p_dirty.stdout + p_dirty.stderr)
                self.assertNotIn("cached (prismd)", p_dirty.stdout)
                self.assertEqual(len(s2_count.read_text().splitlines()), 5)

                # New commit invalidates cache key
                subprocess.run(["git", "-C", str(repo), "add", "scripts/g2.py"], check=True, timeout=10)
                subprocess.run(
                    ["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "-m", "c2"],
                    check=True,
                    timeout=10,
                )
                p_c2 = subprocess.run(
                    [sys.executable, str(run_guards_py), "--root", str(repo), "--no-stamp"],
                    env=env, capture_output=True, text=True, timeout=20, check=False,
                )
                self.assertEqual(p_c2.returncode, 0, p_c2.stdout + p_c2.stderr)
                self.assertNotIn("cached (prismd)", p_c2.stdout)
                self.assertEqual(len(s2_count.read_text().splitlines()), 6)
            finally:
                srv.close()

    def test_ci_stable_overlay_enables_prismd_ac_and_binds_overlay_digest(self) -> None:
        run_guards_py = Path(run_ci_guards.__file__).resolve()
        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            root = Path(tmp)
            repo = root / "repo"
            (repo / ".github" / "workflows").mkdir(parents=True)
            (repo / "scripts" / "ci").mkdir(parents=True)
            (repo / "tests").mkdir(parents=True)

            run_count = root / "g1.count"
            (repo / "scripts" / "ci" / "g1.py").write_text(
                f"with open({str(run_count)!r}, 'a') as f: f.write('v1\\n')\nprint('g1 v1')\n",
                encoding="utf-8",
            )
            (repo / "tests" / "t1.py").write_text("print('t1 v1')\n", encoding="utf-8")
            wf_yaml = (
                "name: CI Guards\n"
                "jobs:\n"
                "  workflow-guard-tests:\n"
                "    strategy:\n"
                "      matrix:\n"
                "        group: [ci]\n"
                "    steps:\n"
                "      - name: Guard Overlay\n"
                "        run: python3 scripts/ci/g1.py\n"
            )
            (repo / ".github/workflows/ci-guards.yml").write_text(wf_yaml, encoding="utf-8")

            subprocess.run(["git", "init", "-q", str(repo)], check=True, timeout=10)
            subprocess.run(["git", "-C", str(repo), "add", "."], check=True, timeout=10)
            subprocess.run(
                ["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "-m", "c1"],
                check=True,
                timeout=10,
            )

            # Simulate RFD 0284 ci-stable overlay: modified scripts/ci/ + untracked tests/
            (repo / "scripts" / "ci" / "g1.py").write_text(
                f"with open({str(run_count)!r}, 'a') as f: f.write('v2\\n')\nprint('g1 v2')\n",
                encoding="utf-8",
            )
            (repo / "tests" / "new_overlay_test.py").write_text("print('overlay')\n", encoding="utf-8")

            sock = os.path.join(tmp, "prismd.sock")
            srv = _FakePrismdGuardsServer(sock)
            try:
                env = {
                    "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
                    "HOME": str(root),
                    "PRISM_DAEMON_SOCKET": sock,
                    "CMUX_NOW_EPOCH": "1767225600",
                }
                # Cold overlay run executes once and populates prismd under overlay_digest.
                p1 = subprocess.run(
                    [sys.executable, str(run_guards_py), "--root", str(repo), "--no-stamp"],
                    env=env, capture_output=True, text=True, timeout=20, check=False,
                )
                self.assertEqual(p1.returncode, 0, p1.stdout + p1.stderr)
                self.assertEqual(len(run_count.read_text().splitlines()), 1)
                self.assertEqual(len(srv.ac_store), 1)

                # Warm overlay run hits prismd L1 without re-running g1.py.
                p2 = subprocess.run(
                    [sys.executable, str(run_guards_py), "--root", str(repo), "--no-stamp"],
                    env=env, capture_output=True, text=True, timeout=20, check=False,
                )
                self.assertEqual(p2.returncode, 0, p2.stdout + p2.stderr)
                self.assertIn("1 cached (prismd)", p2.stdout)
                self.assertEqual(len(run_count.read_text().splitlines()), 1)

                # Mutating overlaid scripts/ci/g1.py changes overlay_digest -> cache miss!
                (repo / "scripts" / "ci" / "g1.py").write_text(
                    f"with open({str(run_count)!r}, 'a') as f: f.write('v3\\n')\nprint('g1 v3')\n",
                    encoding="utf-8",
                )
                p3 = subprocess.run(
                    [sys.executable, str(run_guards_py), "--root", str(repo), "--no-stamp"],
                    env=env, capture_output=True, text=True, timeout=20, check=False,
                )
                self.assertEqual(p3.returncode, 0, p3.stdout + p3.stderr)
                self.assertNotIn("cached (prismd)", p3.stdout)
                self.assertEqual(len(run_count.read_text().splitlines()), 2)
                self.assertEqual(len(srv.ac_store), 2)

                # Symlink inside scripts/ci/ fails closed (no cache hit/write).
                os.symlink(str(repo / "tests" / "t1.py"), str(repo / "scripts" / "ci" / "link.py"))
                p_sym = subprocess.run(
                    [sys.executable, str(run_guards_py), "--root", str(repo), "--no-stamp"],
                    env=env, capture_output=True, text=True, timeout=20, check=False,
                )
                self.assertEqual(p_sym.returncode, 0, p_sym.stdout + p_sym.stderr)
                self.assertNotIn("cached (prismd)", p_sym.stdout)
                self.assertEqual(len(run_count.read_text().splitlines()), 3)
                self.assertEqual(len(srv.ac_store), 2)
            finally:
                srv.close()

    def test_write_stamp_clean_and_ci_stable_overlay_bound_and_fails_closed(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            root = Path(tmp)
            repo = root / "repo"
            cache_home = root / "xdg-cache"
            (repo / "scripts" / "ci").mkdir(parents=True)
            (repo / "tests").mkdir(parents=True)
            (repo / "src").mkdir(parents=True)
            (repo / "scripts" / "ci" / "g1.py").write_text("print('v1')\n", encoding="utf-8")
            (repo / "tests" / "t1.py").write_text("print('t1')\n", encoding="utf-8")
            (repo / "src" / "app.py").write_text("print('app')\n", encoding="utf-8")

            git_env = git_fixture_env.fixture_env()
            subprocess.run(
                ["git", "init", "-q", str(repo)],
                check=True, timeout=10, env=git_env,
            )
            subprocess.run(["git", "-C", str(repo), "add", "."], check=True, timeout=10, env=git_env)
            subprocess.run(
                ["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "-m", "c1"],
                check=True, timeout=10, env=git_env,
            )
            head_sha = subprocess.check_output(
                ["git", "-C", str(repo), "rev-parse", "HEAD"], text=True, timeout=10, env=git_env
            ).strip()
            tree_sha = subprocess.check_output(
                ["git", "-C", str(repo), "rev-parse", "HEAD^{tree}"], text=True, timeout=10, env=git_env
            ).strip()

            with mock.patch.object(run_ci_guards, "ROOT", repo), \
                    mock.patch.dict(os.environ, {"XDG_CACHE_HOME": str(cache_home)}):
                # 1. Clean tree: writes plain pass/<sha> and pass/tree-<tree> with no overlay_digest.
                self.assertEqual(run_ci_guards._prism_repo_overlay_digest(repo), "")
                clean_stamp = run_ci_guards.write_stamp(head_sha, ["ci"], [], 1.2)
                self.assertEqual(clean_stamp, cache_home / "cmux-guards" / "pass" / head_sha)
                self.assertTrue((cache_home / "cmux-guards" / "pass" / f"tree-{tree_sha}").is_file())
                clean_doc = json.loads(clean_stamp.read_text(encoding="utf-8"))
                self.assertNotIn("overlay_digest", clean_doc)

                # 2. Pure RFD 0284 ci-stable overlay under scripts/ci + tests: binds digest in filename & payload.
                (repo / "scripts" / "ci" / "g1.py").write_text("print('overlaid')\n", encoding="utf-8")
                (repo / "tests" / "overlay_new.py").write_text("print('new')\n", encoding="utf-8")
                ov_digest = run_ci_guards._prism_repo_overlay_digest(repo)
                self.assertIsNotNone(ov_digest)
                self.assertEqual(len(ov_digest), 64)
                ov_stamp = run_ci_guards.write_stamp(head_sha, ["ci"], [], 1.5, overlay_digest=ov_digest)
                self.assertEqual(ov_stamp.name, f"{head_sha}-overlay-{ov_digest[:16]}")
                ov_tree_stamp = cache_home / "cmux-guards" / "pass" / f"tree-{tree_sha}-overlay-{ov_digest[:16]}"
                self.assertTrue(ov_tree_stamp.is_file())
                ov_doc = json.loads(ov_stamp.read_text(encoding="utf-8"))
                self.assertEqual(ov_doc["overlay_digest"], ov_digest)
                self.assertEqual(ov_doc["sha"], head_sha)
                self.assertEqual(ov_doc["tree"], tree_sha)

                # 3. Symlink under scripts/ci or dirty file outside scripts/ci & tests fails closed (returns None).
                os.symlink(str(repo / "tests" / "t1.py"), str(repo / "scripts" / "ci" / "sym.py"))
                self.assertIsNone(run_ci_guards._prism_repo_overlay_digest(repo))
                (repo / "scripts" / "ci" / "sym.py").unlink()
                self.assertEqual(run_ci_guards._prism_repo_overlay_digest(repo), ov_digest)
                (repo / "src" / "app.py").write_text("print('dirty')\n", encoding="utf-8")
                self.assertIsNone(run_ci_guards._prism_repo_overlay_digest(repo))


if __name__ == "__main__":
    unittest.main()
