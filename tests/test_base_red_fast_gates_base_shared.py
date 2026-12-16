"""A `fast gates` red the base's other fast gates runs share is the base's, never the pull request's own.

cmux#79645 at 2026-12-11 07:07Z (run 48733744324): feat-cmux-next's nightly-sim.yml had a bare "${base[@]}", so the
`measure bash 3.2 arrays` gate failed on every PR's dispatch at that base, and a Rust-only PR was refused as "the pull
request's own". Run: python3 cmux/tests/test_base_red_fast_gates_base_shared.py -v
"""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT / "scripts/ci") not in sys.path:
    sys.path.insert(0, str(ROOT / "scripts/ci"))
import base_red_excuse as excuse  # noqa: E402

REPO = "manaflow-ai/cmux"
BASE_A, BASE_B = "e" * 40, "6" * 40
BARE = ('.github/workflows/nightly-sim.yml:103: "${base[...]}" starts empty: python3 scripts/nightly-sim/rc_dry.py -v '
        '--workflow "$wf" "${base[@]}"')


def log(base: str, *, extra: str | None = None, failed: str = "measure bash 3.2 arrays") -> str:
    lines = ["##[group]egress gate", "egress gate: no new ungated site", "real 0.15", "##[endgroup]",
             "egress gate: passed in 0.2s", "##[group]measure bash 3.2 arrays", BARE,
             *([extra] if extra else []), "FAIL: 1 bare expansion(s) of an array that starts empty", "real 1.02",
             "user 0.39", "##[endgroup]", "measure bash 3.2 arrays: failed (exit 1) in 1.1s",
             f"##[error]measure bash 3.2 arrays failed on the merge with base {base}", f"fast gates: {failed} failed"]
    return "\n".join(f"2026-12-11T07:28:45.70{i:05d}Z {line}" for i, line in enumerate(lines)) + "\n"


def run(rid: int, pr: int, sha: str, conclusion: str = "failure") -> dict:
    return {"id": rid, "head_sha": sha, "event": "workflow_dispatch", "status": "completed", "conclusion": conclusion,
            "display_title": f"cmux-next fast gates pr={pr}", "created_at": f"2026-12-11T07:{rid % 60:02d}:00Z"}


class Fake:
    def __init__(self, runs: list[dict], logs: dict[int, str]):
        self.runs, self.logs, self.read = runs, logs, []

    def json(self, route, *, paginate=False, per_page=100):
        if "/status" in route:  # the head's combined status: the fast gates' status, posted by run 1
            return {"statuses": [{"context": excuse.FAST_GATES_STATUS, "state": "failure",
                                  "description": f"fast gates failed on the merge with base {BASE_A}",
                                  "target_url": f"https://github.com/{REPO}/actions/runs/1"}]}
        rid = int(route.split("/actions/runs/")[1].split("/")[0])
        if route.endswith(f"/actions/runs/{rid}"):
            return next(r for r in self.runs if r["id"] == rid)
        page = {"jobs": [{"id": rid * 10, "name": "fast gates", "conclusion": "failure", "run_id": rid}]}
        return [page] if paginate else page

    def log(self, repo, job):
        self.read.append(job["run_id"])
        return self.logs[job["run_id"]]


class Base(excuse.Evidence):
    def __init__(self, github, runs, commits=(BASE_A, BASE_B)):
        super().__init__(REPO, "feat-cmux-next", github)
        self._runs, self._commits = runs, list(commits)

    parent = None

    def status_commits(self, per_page=10):
        return self._commits

    def dispatches(self, workflow):
        return [r for r in self._runs if r["event"] == "workflow_dispatch"]

    def runs(self, workflow):
        return [r for r in self._runs if r["event"] != "workflow_dispatch"]


def judge(runs, logs, mine=1, commits=(BASE_A, BASE_B)):
    github = Fake(runs, logs)
    return excuse.fast_gates_base_shared(REPO, mine, None, github, Base(github, runs, commits))


class BaseSharedFastGatesRed(unittest.TestCase):
    def test_79645_a_gate_another_pr_failed_the_same_way_at_the_base_is_excused(self):
        runs = [run(1, 79645, BASE_A), run(2, 80123, BASE_B)]
        said = judge(runs, {1: log(BASE_A), 2: log(BASE_B)})
        self.assertIsNotNone(said)
        self.assertIn("excused 'fast gates' (run 1)", said)
        self.assertIn("run 2 (cmux-next fast gates pr=80123)", said)
        self.assertIn("'measure bash 3.2 arrays'", said)

    def test_a_line_the_base_run_never_printed_stays_the_prs_own(self):
        runs = [run(1, 79645, BASE_A), run(2, 80123, BASE_B)]
        mine = log(BASE_A, extra='scripts/new.sh:4: "${x[...]}" starts empty: echo "${x[@]}"')
        self.assertIsNone(judge(runs, {1: mine, 2: log(BASE_B)}))

    def test_the_same_prs_earlier_dispatch_is_no_base_evidence(self):
        runs = [run(1, 79645, BASE_A), run(2, 79645, BASE_B)]
        self.assertIsNone(judge(runs, {1: log(BASE_A), 2: log(BASE_B)}))

    def test_a_run_off_the_base_window_is_no_evidence(self):
        runs = [run(1, 79645, BASE_A), run(2, 80123, "1" * 40)]
        self.assertIsNone(judge(runs, {1: log(BASE_A), 2: log("1" * 40)}))

    def test_a_green_base_run_excuses_nothing(self):
        runs = [run(1, 79645, BASE_A), run(2, 80123, BASE_B, conclusion="success")]
        self.assertIsNone(judge(runs, {1: log(BASE_A), 2: log(BASE_B)}))

    def test_every_failed_gate_must_be_shared(self):
        runs = [run(1, 79645, BASE_A), run(2, 80123, BASE_B)]
        mine = log(BASE_A, failed="measure bash 3.2 arrays, test struct literals").replace(
            "##[group]egress gate", "##[group]test struct literals\n##[error]x.rs:1: literal\n##[endgroup]\n"
            "test struct literals: failed (exit 1) in 0.9s\n##[group]egress gate")
        self.assertIsNone(judge(runs, {1: mine, 2: log(BASE_B)}))

    def test_a_base_push_run_is_evidence(self):
        push = dict(run(2, 0, BASE_B), event="push", display_title="cmux-next fast gates")
        self.assertIsNotNone(judge([run(1, 79645, BASE_A), push], {1: log(BASE_A), 2: log(BASE_B)}))


class NamedAsLandJudgeNamesTheRed(unittest.TestCase):
    """cmux#79645 at fa2dc50659f9 (2026-12-11 09:39Z): land-judge refused "never named 'cmux-next/fast-gates' as
    excused (it said: excused 'fast gates' (run 48751195060) ...)". land-judge covers a red only by a line starting
    "excused '<its name>'" (tools/land_judge/rules/base_red.covered_by), so the line names the red it was asked about."""
    HEAD = "f" * 40

    def test_the_fast_gates_status_is_named_by_its_context(self):
        runs = [run(1, 79645, BASE_A), run(2, 80123, BASE_B)]
        github = Fake(runs, {1: log(BASE_A), 2: log(BASE_B)})
        said = excuse.status_job(REPO, self.HEAD, excuse.FAST_GATES_STATUS, github, "feat-cmux-next",
                                 evidence=Base(github, runs))
        self.assertIsInstance(said, str)
        self.assertTrue(said.startswith("excused 'cmux-next/fast-gates' (run 1)"), said)
        self.assertNotIn("excused 'fast gates'", said)

    def test_a_job_red_keeps_its_own_name(self):
        runs = [run(1, 79645, BASE_A), run(2, 80123, BASE_B)]
        github = Fake(runs, {1: log(BASE_A), 2: log(BASE_B)})
        said = excuse.fast_gates_base_shared(REPO, 1, None, github, Base(github, runs),
                                             "cmux-next fast gates / fast gates")
        self.assertTrue(said.startswith("excused 'cmux-next fast gates / fast gates' (run 1)"), said)


if __name__ == "__main__":
    unittest.main()
