#!/usr/bin/env python3
"""No job a fork's pull request can run lands on a host we own (RFD 0272).

Leo, 2026-12-04: "we can also do blacksmith. since they sponsor us. oh, and namespace too". A fork's code runs only
on a throwaway runner: Blacksmith by default, Namespace or GitHub-hosted when vars.CI_FORK_POOL says so
(tests/fork_pool.py). tests/fork_reach.py evaluates every job's `if` and `runs-on` for a fork's pull_request
(following reusable workflows with their `with:` values) and lists each label a run could take; this test fails on
any label that is not GitHub-hosted, Blacksmith or Namespace, and on any it cannot resolve that is not listed below
with the guard that covers it.

Fix a failure by giving the job the fork branch every Linux job leads with (scripts/ci/one_linux_label.py FORK_PR):
`github.event_name == 'pull_request' && github.event.pull_request.head.repo.full_name != github.repository && <pick> ||`.
"""
from __future__ import annotations

import sys
import atexit
import shutil
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import fork_reach  # noqa: E402

ROOT = Path(__file__).resolve().parents[1]

# A job whose fork label is a runtime answer (a needs output, a reusable workflow's input) another guard proves.
UNRESOLVED_COVERED = {
    ("ci-macos.yml", "cli-product-tests"): "takes ci.yml's pr_*_runner inputs and the admission job's runner, which "
                                            "scripts/ci/pr_runner_pool.py picks; tests/test_ci_pr_runner_pool.py "
                                            "(test_fork_never_takes_an_owned_pool) proves a fork gets only an "
                                            "ephemeral pool",
}


def fork_reachable(root: Path) -> tuple[list[dict], list[dict]]:
    """(owned or unparsed findings, unresolved findings) for a fork's pull_request run of ROOT's workflows."""
    findings, _ = fork_reach.audit(root)
    rows = [f for f in findings if f["event"] == "pull_request"]
    bad = [f for f in rows if f["kind"] in ("owned", "parse-error")]
    unknown = [f for f in rows if f["kind"] == "unknown" and (f["wf"], f["job"]) not in UNRESOLVED_COVERED]
    return bad, unknown


def describe(f: dict) -> str:
    via = " < ".join(f["via"])
    return f"{f['wf']}:{f['job']}{' (via ' + via + ')' if via else ''} -> {f.get('label', f.get('detail'))}"


class ForkReachableOwnedLabels(unittest.TestCase):
    def test_no_fork_pull_request_reaches_an_owned_label(self):
        bad, unknown = fork_reachable(ROOT)
        self.assertEqual([], sorted({describe(f) for f in bad}),
                         "a fork's pull request can run these jobs on a host we own; give each the fork branch")
        self.assertEqual([], sorted({describe(f) for f in unknown}),
                         "these jobs' fork label is not known before the run; route a fork to a throwaway label "
                         "in the expression, or name the guard that proves it in UNRESOLVED_COVERED")

    def test_every_covered_job_still_exists(self):
        import yaml
        for name, job in UNRESOLVED_COVERED:
            document = yaml.safe_load((ROOT / ".github/workflows" / name).read_text(encoding="utf-8"))
            self.assertIn(job, document["jobs"], f"{name}:{job} is gone; drop it from UNRESOLVED_COVERED")


def _tree(workflow: str) -> Path:
    root = Path(tempfile.mkdtemp())
    atexit.register(shutil.rmtree, root, True)
    (root / ".github/workflows").mkdir(parents=True)
    (root / ".github/workflows/w.yml").write_text(workflow, encoding="utf-8")
    return root


FORK = "github.event_name == 'pull_request' && github.event.pull_request.head.repo.full_name != github.repository"
PICK = ("(vars.CI_FORK_POOL == 'github' && 'ubuntu-24.04' || vars.CI_FORK_POOL == 'namespace' && "
        "'nscloud-ubuntu-24.04-amd64-4x8' || 'blacksmith-4vcpu-ubuntu-2404')")


class TheCheckCatches(unittest.TestCase):
    def labels(self, runs_on: str, job_if: str | None = None, on: str = "pull_request") -> set[str]:
        cond = f"\n    if: {job_if}" if job_if else ""
        bad, unknown = fork_reachable(_tree(f"on: {on}\njobs:\n  j:{cond}\n    runs-on: {runs_on}\n    steps: []\n"))
        return {str(f.get("label")) for f in bad + unknown}

    def test_a_bare_owned_label(self):
        self.assertEqual({"cmux-linux"}, self.labels("cmux-linux"))

    def test_an_owned_label_after_the_owner_guard_only(self):
        self.assertEqual({"cmux-linux"},
                         self.labels("${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || 'cmux-linux' }}"))

    def test_a_variable_with_no_fork_branch(self):
        self.assertEqual({"vars.LINUX_RUNNER", "cmux-linux"}, self.labels("${{ vars.LINUX_RUNNER || 'cmux-linux' }}"))

    def test_the_fork_pool_pick_passes_for_every_pool(self):
        self.assertEqual(set(), self.labels(f"${{{{ {FORK} && {PICK} || vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}}}"))

    def test_a_pick_that_can_take_an_owned_label(self):
        bad = PICK.replace("'nscloud-ubuntu-24.04-amd64-4x8'", "'cmux-linux'")
        self.assertEqual({"cmux-linux"}, self.labels(f"${{{{ {FORK} && {bad} || 'cmux-linux' }}}}"))

    def test_a_job_a_fork_cannot_run_passes(self):
        self.assertEqual(set(), self.labels("cmux-linux", job_if="github.event_name != 'pull_request'"))
        self.assertEqual(set(), self.labels("cmux-linux", job_if=f"!({FORK})"))

    def test_a_push_only_workflow_passes(self):
        self.assertEqual(set(), self.labels("cmux-linux", on="push"))

    def test_a_reusable_workflow_is_followed(self):
        root = _tree(f"on: pull_request\njobs:\n  call:\n    uses: ./.github/workflows/callee.yml\n"
                     f"    with:\n      runner: cmux-linux\n")
        (root / ".github/workflows/callee.yml").write_text(
            "on:\n  workflow_call:\n    inputs:\n      runner:\n        type: string\n"
            "jobs:\n  inner:\n    runs-on: ${{ inputs.runner }}\n    steps: []\n", encoding="utf-8")
        bad, _ = fork_reachable(root)
        self.assertEqual({"cmux-linux"}, {f["label"] for f in bad})

    def test_a_closed_only_workflow_knows_its_action(self):
        root = _tree("on:\n  pull_request:\n    types: [closed]\njobs:\n"
                     "  unreachable:\n    if: github.event.action != 'closed'\n    runs-on: cmux-linux\n"
                     "  reachable:\n    if: github.event.action == 'closed'\n    runs-on: cmux-linux\n")
        bad, _ = fork_reachable(root)
        self.assertEqual({f["job"] for f in bad}, {"reachable"})

    def test_multiple_or_unstated_actions_keep_a_reachable_job(self):
        for trigger in ("types: [opened, closed]", ""):
            with self.subTest(trigger=trigger):
                root = _tree("on:\n  pull_request:\n" +
                             ("    " + trigger + "\n" if trigger else "") +
                             "jobs:\n  on-open:\n    if: github.event.action != 'closed'\n"
                             "    runs-on: cmux-linux\n")
                bad, _ = fork_reachable(root)
                self.assertEqual({f["job"] for f in bad}, {"on-open"})

    def test_a_pull_request_is_not_a_tag_or_a_dispatch(self):
        root = _tree("on: pull_request\njobs:\n"
                     "  tag-only:\n    if: github.ref_type == 'tag'\n    runs-on: cmux-linux\n"
                     "  dispatch-only:\n    if: inputs.dev_daily == true\n    runs-on: cmux-linux\n"
                     "  branch:\n    if: github.ref_type == 'branch'\n    runs-on: cmux-linux\n")
        bad, _ = fork_reachable(root)
        self.assertEqual({f["job"] for f in bad}, {"branch"})

    def test_a_skipped_need_has_no_result_or_outputs_to_run_a_child(self):
        root = _tree("on: pull_request\njobs:\n"
                     "  first:\n    if: github.event.pull_request.head.repo.full_name == github.repository\n"
                     "    runs-on: cmux-linux\n"
                     "  by-result:\n    needs: first\n    if: needs.first.result != 'skipped'\n"
                     "    runs-on: cmux-linux\n"
                     "  by-output:\n    needs: first\n    if: needs.first.outputs.ready == 'yes'\n"
                     "    runs-on: cmux-linux\n"
                     "  unknown-need:\n    needs: external\n    if: needs.external.outputs.ready == 'yes'\n"
                     "    runs-on: cmux-linux\n")
        bad, _ = fork_reachable(root)
        self.assertEqual({f["job"] for f in bad}, {"unknown-need"})

    def test_a_reusable_workflow_still_reads_its_supplied_input(self):
        root = _tree("on: pull_request\njobs:\n  call:\n"
                     "    uses: ./.github/workflows/callee.yml\n"
                     "    with:\n      dev_daily: true\n")
        (root / ".github/workflows/callee.yml").write_text(
            "on:\n  workflow_call:\n    inputs:\n      dev_daily:\n        type: boolean\n"
            "jobs:\n  live:\n    if: inputs.dev_daily == true\n    runs-on: cmux-linux\n",
            encoding="utf-8")
        bad, _ = fork_reachable(root)
        self.assertEqual({f["job"] for f in bad}, {"live"})


if __name__ == "__main__":
    unittest.main()
