#!/usr/bin/env python3
"""A same-repo pull request's cmux-next control hops start on cmux-linux, the persistent runner pool, on attempt 1.

The verdict of a PR head waits on four control jobs (push-head-preflight, path_route, app-compile-placement,
macos-placement), three deep, before its first test. Each took a shared RUNNER_POOLS Linux pool,
so each re-entered the PR queue: on 2026-11-20 the slowest open heads sat 4 to 25 h on macOS placement
(blacksmith-16vcpu-ubuntu-2404, 3,628 queued) or push head preflight (blacksmith-32vcpu-ubuntu-2404)
(cmuxterm-hq goals/pr-verdict-fast.md). cmux-need-gate-control is served only by cmuxterm-hq's runner pool,
one-job JIT VMs with a warm floor (runner_pool.py PR_CONTROL_JIT_LABEL). A feat-cmux-next push's control jobs take it
too (#48261). Attempt 2 of a PR takes the old pools, the way out if those runners are down.

On 2026-11-21 that label queued 1,860 jobs (oldest about 2 h): each needs a fresh one-job VM, mints are capped at 60 a
minute and VM creates were refused, while the persistent pool had about 300 runners idle. No hop needs an ephemeral
runner, so each takes cmux-linux, the one label for every own-branch Linux job (cmuxterm-hq decisions/junctions.md).

The first landing (#47887) was reverted (#48183): the pool spent every create on a deep nightly backlog and the label
got none. cmuxterm-hq#15779 gives each label a fair first share of every tick's creates; after it, push control jobs on
this label started within 2 s.
"""
from __future__ import annotations

import unittest
from pathlib import Path

import sys
sys.path.insert(0, str(Path(__file__).resolve().parent)); import workflow_jobs; import fork_pool; fork_pool.install()  # noqa: E402,E702  (RFD 0272: reads the fork pool pick as its GitHub-hosted label)

WORKFLOW = Path(__file__).resolve().parents[1] / ".github/workflows/cmux-next.yml"
LABEL = "cmux-linux"
JIT_LABEL = "cmux-need-gate-control"
ARM = ("github.event_name == 'pull_request' && github.event.pull_request.head.repo.full_name == github.repository && "
       f"github.run_attempt == 1 && '{LABEL}'")
FORK = "github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || "
PUSH = ("github.event_name == 'push' && github.ref == 'refs/heads/feat-cmux-next' && github.run_attempt == 1 && "
        f"'{LABEL}' || ")
# push-head-preflight is no hop now: it reads vars.CI_GATE_LINUX first on every event (cmux#83911: "go help improve
# utilizations more!!!", Leo 2026-12-15), guarded by tests/test_ci_namespace_overflow_read.py NS_JOBS.
HOPS = ("path_route", "app-compile-placement", "macos-placement")
# A hop with no attempt-2 pool left: its fork arms, then cmux-linux on every attempt.
ONE_LABEL_TAIL = f"|| '{LABEL}' }}}}"


def one_label(runs_on: str) -> bool:
    # The fork arm's own runner variable (scripts/ci/one_linux_label.py) is no pool.
    return "vars." not in runs_on and runs_on.rstrip().endswith(ONE_LABEL_TAIL)


def routes(job) -> list[str]:
    """Every runs-on the job can take, matrix expanded; a matrix nothing resolves fails the read instead of passing."""
    cells = workflow_jobs.runs_on_cells(job)
    if cells is None:
        raise workflow_jobs.UnresolvedRunsOn(f"runs-on {workflow_jobs.runs_on(job)!r}: a matrix value cannot be resolved")
    return cells


class PrControlOnJit(unittest.TestCase):
    def setUp(self) -> None:
        self.jobs = workflow_jobs.jobs(WORKFLOW)

    def test_each_hop_takes_the_pool_on_a_same_repo_pr_attempt_1_after_fork_and_push(self) -> None:
        for name in HOPS:
            with self.subTest(job=name):
                runs_on = workflow_jobs.single_runs_on(self.jobs[name])
                if one_label(runs_on):
                    continue
                head = runs_on.removeprefix("${{ ").removeprefix(FORK).removeprefix(PUSH)
                self.assertTrue(head.startswith(ARM), f"{name}: the PR control arm comes before any pool")

    def test_a_fork_never_reaches_the_label(self) -> None:
        for name in HOPS:
            with self.subTest(job=name):
                runs_on = workflow_jobs.single_runs_on(self.jobs[name])
                if runs_on.startswith("${{ " + FORK):
                    continue
                self.assertIn("head.repo.full_name == github.repository", runs_on)

    def test_only_the_hops_send_a_pull_request_to_the_label(self) -> None:
        for name, job in self.jobs.items():
            with self.subTest(job=name):
                for runs_on in routes(job):
                    if name in HOPS and one_label(runs_on):
                        # A one-label hop may keep its PR control arm: it names the same label as its tail.
                        self.assertLessEqual(runs_on.count(ARM), 1)
                    else:
                        self.assertEqual(runs_on.count(ARM), 1 if name in HOPS else 0)

    def test_no_pull_request_arm_names_the_jit_label(self) -> None:
        jit_arm = ARM.replace(f"'{LABEL}'", f"'{JIT_LABEL}'")
        for name, job in self.jobs.items():
            with self.subTest(job=name):
                for runs_on in routes(job):
                    self.assertNotIn(jit_arm, runs_on)


if __name__ == "__main__":
    unittest.main()
