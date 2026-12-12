"""A run rollup red only because a need its head's workflow skipped, where that need's gate differs from the base's,
names a base merge before any re-run: the head's workflow is behind the base, and a re-run skips the need again
(gate_moved_needs, base_merge_step).

cmuxterm-hq#52075 and #52076, 2026-12-09 (run 48243374133 at 521e5a11): 'Skill documentation tests' REQUIREs 'Fleet
rule lints'. Their heads were 51 commits behind hq#52123, which cut that job's label gate to
`!cancelled() && needs.scope.result == 'success'`; the head's gate skipped it on a land-ci run, no job under the rollup
failed, and the refusal said "re-run it". The land queue stopped both own_red; a base merge cleared them. The workflow
below is skills-tests.yml's shape at both sides, cut to the jobs read: the rollup, its scope and two needs, one whose
gate moved (rule-lints) and one whose gate did not (tests-tooling, an ordinary path skip)."""
import sys
import unittest
import unittest.mock
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import base_red_excuse as bre  # noqa: E402

REPO = "manaflow-ai/cmuxterm-hq"
HEAD = "521e5a11cf60eb5a17c995ad33d3c3b3064fb88b"
RUN = 48243374133
OLD_GATE = ("${{ !cancelled() && needs.scope.result == 'success' && (github.event_name != 'pull_request' || "
            "(github.event.action != 'labeled' && !startsWith(github.event.pull_request.head.ref, 'lane/'))) }}")
NEW_GATE = "${{ !cancelled() && needs.scope.result == 'success' }}"


def workflow(rule_lints_gate: str) -> str:
    return f"""name: Skills tests
on: [pull_request, push]
jobs:
  scope:
    name: Skill test scope
    runs-on: ubuntu-latest
    steps: [{{run: 'true'}}]
  rule-lints:
    name: Fleet rule lints
    needs: scope
    if: {rule_lints_gate}
    runs-on: ubuntu-latest
    steps: [{{run: 'true'}}]
  tests-tooling:
    name: Tooling tests
    needs: scope
    if: ${{{{ needs.scope.outputs.tooling == 'true' }}}}
    runs-on: ubuntu-latest
    steps: [{{run: 'true'}}]
  tests:
    name: Skill documentation tests
    needs: [scope, rule-lints, tests-tooling]
    if: ${{{{ always() }}}}
    runs-on: ubuntu-latest
    steps:
      - name: All parallel skill shards passed
        run: python3 scripts/ci/shard_summary.py
"""


TEXTS = {HEAD: workflow(OLD_GATE), "main": workflow(NEW_GATE)}
CONTRACT = bre.derive_rollups(run=(("skills-tests.yml", "tests"),), routed=(), read=lambda file: TEXTS["main"])


def job(name: str, conclusion: str) -> dict:
    return {"name": name, "conclusion": conclusion, "status": "completed", "run_id": RUN, "head_sha": HEAD}


ROLLUP = dict(job("Skill documentation tests", "failure"),
              steps=[{"number": 1, "name": "Set up job", "conclusion": "success"},
                     {"number": 2, "name": "All parallel skill shards passed", "conclusion": "failure"}])


class SkippedNeedBehindTheBase(unittest.TestCase):
    def setUp(self):
        patches = [unittest.mock.patch.dict(bre._REPO_ROLLUPS, {REPO: CONTRACT}),
                   unittest.mock.patch.object(bre, "source_text",
                                              lambda repo, ref, path, github: TEXTS[ref])]
        for patch in patches:
            patch.start()
            self.addCleanup(patch.stop)

    def refusal(self, run_jobs, moved):
        with self.assertRaises(bre.Refused) as refused:
            bre.validate_run_rollup("Skill documentation tests", [], REPO, ROLLUP, None, run_jobs=run_jobs,
                                    moved=moved)
        return str(refused.exception)

    def test_the_contract_is_the_hq_shape(self):
        under = CONTRACT["run"]["Skill documentation tests"]["under"]
        self.assertEqual(under["rule-lints"]["exact"], ["Fleet rule lints"])
        self.assertEqual(CONTRACT["run"]["Skill documentation tests"]["workflow"], "skills-tests.yml")

    def test_only_the_need_whose_gate_moved_is_named(self):
        self.assertEqual(bre.gate_moved_needs(REPO, HEAD, "main", "Skill documentation tests", None),
                         ["Fleet rule lints"])

    def test_a_head_at_the_base_gate_names_nothing(self):
        TEXTS["same"] = TEXTS["main"]
        self.addCleanup(TEXTS.pop, "same")
        self.assertEqual(bre.gate_moved_needs(REPO, "same", "main", "Skill documentation tests", None), [])

    def test_no_base_or_an_unread_workflow_names_nothing(self):
        self.assertEqual(bre.gate_moved_needs(REPO, HEAD, None, "Skill documentation tests", None), [])
        with unittest.mock.patch.object(bre, "source_text", side_effect=bre.Refused("unread")):
            self.assertEqual(bre.gate_moved_needs(REPO, HEAD, "main", "Skill documentation tests", None), [])

    def test_the_52075_refusal_names_the_base_merge_before_the_rerun(self):
        said = self.refusal([ROLLUP, job("Skill test scope", "success"), job("Fleet rule lints", "skipped"),
                             job("Tooling tests", "skipped")], ["Fleet rule lints"])
        self.assertIn("Fleet rule lints (skipped) is gated differently", said)
        self.assertNotIn("Tooling tests (skipped) is gated", said)
        self.assertLess(said.index("gh pr update-branch"), said.index(f"run-requeue {REPO} {RUN}"))

    def test_an_ordinary_path_skip_is_still_only_a_rerun(self):
        said = self.refusal([ROLLUP, job("Fleet rule lints", "success"), job("Tooling tests", "skipped")],
                            ["Fleet rule lints"])
        self.assertIn("Tooling tests (skipped)", said)
        self.assertNotIn("update-branch", said)
        self.assertIn(f"run-requeue {REPO} {RUN}", said)

    def test_a_cancelled_need_whose_gate_moved_is_still_a_rerun(self):
        said = self.refusal([ROLLUP, job("Fleet rule lints", "cancelled")], ["Fleet rule lints"])
        self.assertNotIn("update-branch", said)

    def test_no_moved_answer_keeps_the_old_words(self):
        said = self.refusal([ROLLUP, job("Fleet rule lints", "skipped")], None)
        self.assertNotIn("update-branch", said)
        self.assertIn("Fleet rule lints (skipped)", said)


if __name__ == "__main__":
    unittest.main()
