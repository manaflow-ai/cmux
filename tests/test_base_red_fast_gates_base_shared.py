#!/usr/bin/env python3
"""fast_gates_base_shared compares a fast gates red with the base the run tested, not only the base's newest commits.

cmux#81947 (2026-12-13): its fast gates (run 49062503378) ran on the merge with base 01a54257, whose `measure bash
3.2 arrays` gate was red until #81990 (c15ba93b) fixed it. The other PRs' runs that failed the same gate were at
5517250b, 01a54257's parent. When the land executor judged the PR the base tip was 13 commits past 01a54257, so the
base's 10 newest commits held neither, and the base's red was called the PR's own (own_red).
"""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))

import base_red_excuse as excuse  # noqa: E402

REPO = "manaflow-ai/cmux"
TESTED = "01a5425769953fe1d3b90a1e852e20d94a59008e"
PARENT = "5517250b3d7ec47e35bc93b3c1ac4d5703e2d920"
FIX = "c15ba93be3b191c6c2c6316dc9d97a5c794f784f"
TIP_WINDOW = [f"{n:040x}" for n in range(1, 10)] + [FIX]  # the base's 10 newest commits at judgement: after the fix
OLDER = [f"{n:040x}" for n in range(100, 108)]  # 01a54257's older ancestors


def gate_log(base: str, *, gate_lines: list[str] | None = None) -> str:
    lines = gate_lines if gate_lines is not None else [
        'scripts/measure/screen-share-vs-pair.sh:187: "${partner_ips[...]}" starts empty: for ip in "${partner_ips[@]}"; do',
        'scripts/measure/screen-share-vs-pair.sh:501: "${partner_ips[...]}" starts empty: for ip in "${partner_ips[@]}"; do',
        "FAIL: 2 bare expansion(s) of an array that starts empty",
    ]
    return "\n".join([
        "2026-12-13T03:46:33.6193217Z ##[group]measure bash 3.2 arrays",
        *(f"2026-12-13T03:46:33.6193491Z {line}" for line in lines),
        "2026-12-13T03:46:33.6193929Z real 1.85",
        "2026-12-13T03:46:33.6194243Z ##[endgroup]",
        "2026-12-13T03:46:33.6194342Z measure bash 3.2 arrays: failed (exit 1) in 1.9s",
        f"2026-12-13T03:46:33.6195051Z ##[error]measure bash 3.2 arrays failed on the merge with base {base}",
        "2026-12-13T03:46:36.5326548Z fast gates: measure bash 3.2 arrays failed",
    ])


def dispatch(run_id: int, head: str, pr: int, created: str, conclusion: str = "failure") -> dict:
    return {"id": run_id, "head_sha": head, "event": "workflow_dispatch", "status": "completed",
            "conclusion": conclusion, "display_title": f"cmux-next fast gates pr={pr}", "created_at": created}


PR_RUN = dispatch(49062503378, TESTED, 81947, "2026-12-13T03:37:57Z")
OTHER_PR_RUN = dispatch(49062377998, PARENT, 81915, "2026-12-13T03:36:28Z")
TIP_GREEN = dispatch(49070000000, FIX, 82001, "2026-12-13T04:30:00Z", "success")


class FakeGitHub:
    def __init__(self, logs: dict[int, str]):
        self.logs = logs
        self.reads: list[str] = []

    def json(self, route: str, *, paginate: bool = False, per_page: int = 100):
        self.reads.append(route)
        if "/jobs?" in route:
            run = int(route.split("/actions/runs/")[1].split("/")[0])
            return [{"jobs": [{"id": run * 10, "name": "fast gates", "conclusion": "failure", "run_id": run}]}]
        if route.startswith(f"repos/{REPO}/commits?sha={TESTED}"):
            return [{"sha": TESTED}, {"sha": PARENT}, *({"sha": sha} for sha in OLDER)]
        if route == f"repos/{REPO}/actions/runs/{PR_RUN['id']}":
            return PR_RUN
        return None

    def log(self, repo: str, job: dict) -> str:
        return self.logs[job["run_id"]]


class FakeEvidence:
    """The base as the executor saw it at judgement: its window and dispatch page are past the tested base."""
    parent = None

    def __init__(self, older_runs: list[dict]):
        self.older_runs = older_runs
        self.queries: list[str] = []

    def status_commits(self) -> list[str]:
        return list(reversed(TIP_WINDOW))

    def dispatches(self, workflow) -> list[dict]:
        return [TIP_GREEN]

    def runs(self, workflow) -> list[dict]:
        return [TIP_GREEN]

    def queried(self, workflow, query: str, per_page: int) -> list[dict]:
        self.queries.append(query)
        return list(self.older_runs) if query.startswith("created=") else []


class TestedBaseIsTheComparison(unittest.TestCase):
    def test_81947_a_red_the_tested_base_had_is_excused(self):
        github = FakeGitHub({PR_RUN["id"]: gate_log(TESTED), OTHER_PR_RUN["id"]: gate_log(PARENT)})
        evidence = FakeEvidence([PR_RUN, OTHER_PR_RUN])
        said = excuse.fast_gates_base_shared(REPO, PR_RUN["id"], gate_log(TESTED), github, evidence,
                                             name="cmux-next/fast-gates")
        self.assertIsNotNone(said, "the base's own red at 01a54257 was called the PR's own")
        self.assertTrue(said.startswith("excused 'cmux-next/fast-gates' (run 49062503378)"), said)
        self.assertIn("run 49062377998", said)
        self.assertIn(PARENT[:12], said)

    def test_a_gate_line_the_base_never_printed_stays_the_prs_own(self):
        mine = gate_log(TESTED, gate_lines=["scripts/new.sh:3: \"${x[...]}\" starts empty: for a in \"${x[@]}\"; do",
                                            "FAIL: 1 bare expansion(s) of an array that starts empty"])
        github = FakeGitHub({PR_RUN["id"]: mine, OTHER_PR_RUN["id"]: gate_log(PARENT)})
        self.assertIsNone(excuse.fast_gates_base_shared(REPO, PR_RUN["id"], mine, github,
                                                        FakeEvidence([PR_RUN, OTHER_PR_RUN])))

    def test_the_prs_own_earlier_dispatch_is_no_base_evidence(self):
        own_earlier = dispatch(49061144844, PARENT, 81947, "2026-12-13T03:22:01Z")
        github = FakeGitHub({PR_RUN["id"]: gate_log(TESTED), own_earlier["id"]: gate_log(PARENT)})
        self.assertIsNone(excuse.fast_gates_base_shared(REPO, PR_RUN["id"], gate_log(TESTED), github,
                                                        FakeEvidence([PR_RUN, own_earlier])))

    def test_tested_base_is_read_from_the_log_then_a_dispatch_head(self):
        self.assertEqual(excuse.fast_gates_tested_base(gate_log(TESTED), {}), TESTED)
        self.assertEqual(excuse.fast_gates_tested_base("", PR_RUN), TESTED)
        self.assertIsNone(excuse.fast_gates_tested_base("", {"event": "pull_request", "head_sha": TESTED}))

    def test_runs_listed_only_up_to_the_runs_own_start(self):
        github = FakeGitHub({PR_RUN["id"]: gate_log(TESTED), OTHER_PR_RUN["id"]: gate_log(PARENT)})
        evidence = FakeEvidence([PR_RUN, OTHER_PR_RUN])
        excuse.fast_gates_base_shared(REPO, PR_RUN["id"], gate_log(TESTED), github, evidence)
        self.assertEqual(evidence.queries, ["created=%3C%3D2026-12-13T03%3A37%3A57Z"])


class AFixAtTheTestedBaseWins(unittest.TestCase):
    """cmux#82052's review F1: a red the base already fixed by the tested base is never excused by an older commit's run.
    A green fast gates run of another PR at a commit nearer the tested base than the red's commit shows the base had
    fixed it there."""

    def test_a_green_at_the_tested_base_drops_an_older_commits_red(self):
        green = dispatch(49062400000, TESTED, 81920, "2026-12-13T03:37:00Z", "success")
        github = FakeGitHub({PR_RUN["id"]: gate_log(TESTED), OTHER_PR_RUN["id"]: gate_log(PARENT)})
        self.assertIsNone(excuse.fast_gates_base_shared(REPO, PR_RUN["id"], gate_log(TESTED), github,
                                                        FakeEvidence([PR_RUN, OTHER_PR_RUN, green])))

    def test_a_green_older_than_the_red_changes_nothing(self):
        older_green = dispatch(49062300000, OLDER[0], 81900, "2026-12-13T03:30:00Z", "success")
        github = FakeGitHub({PR_RUN["id"]: gate_log(TESTED), OTHER_PR_RUN["id"]: gate_log(PARENT)})
        said = excuse.fast_gates_base_shared(REPO, PR_RUN["id"], gate_log(TESTED), github,
                                             FakeEvidence([PR_RUN, OTHER_PR_RUN, older_green]))
        self.assertIsNotNone(said)
        self.assertIn("run 49062377998", said)

    def test_the_prs_own_earlier_green_is_no_base_fix(self):
        own_green = dispatch(49061144844, TESTED, 81947, "2026-12-13T03:22:01Z", "success")
        github = FakeGitHub({PR_RUN["id"]: gate_log(TESTED), OTHER_PR_RUN["id"]: gate_log(PARENT)})
        self.assertIsNotNone(excuse.fast_gates_base_shared(REPO, PR_RUN["id"], gate_log(TESTED), github,
                                                           FakeEvidence([PR_RUN, OTHER_PR_RUN, own_green])))


if __name__ == "__main__":
    unittest.main()
