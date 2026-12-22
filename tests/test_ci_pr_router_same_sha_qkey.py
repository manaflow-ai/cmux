"""Same-SHA synchronize and handoff pr-router runs share one callee concurrency group.

cmux#87417 (f5aecf4c72ea): run 50723584819 (synchronize) used github.run_id as qkey while run 50723869784
(labeled: ready-to-land, 2m38s later on the exact same SHA) used head.sha, so both pr pipeline / ios and
pr pipeline / ios macos ran concurrently. Non-edited pull_request actions must evaluate qkey (and
pipeline-fail-fast's inline key) to head.sha when CI_PR_ROUTER_HANDOFF_QUEUE != '0', while edited stays
per-run so body/title checks never wait behind a heavy pipeline.
"""
from __future__ import annotations

import unittest
from pathlib import Path

import yaml

ROUTER = Path(__file__).resolve().parents[1] / ".github/workflows/pr-router.yml"
VAR = "format('{0}', vars.CI_PR_ROUTER_HANDOFF_QUEUE) != '0'"
EXPECTED_EXPR = "github.event.action != 'edited' && " + VAR + " && github.event.pull_request.head.sha || github.run_id"


class SameShaCalleeQkeyTest(unittest.TestCase):
    def setUp(self) -> None:
        self.wf = yaml.safe_load(ROUTER.read_text(encoding="utf-8"))

    def test_qkey_and_pipeline_fail_fast_use_head_sha_for_all_non_edited_actions(self) -> None:
        self.assertEqual(self.wf["jobs"]["route"]["outputs"]["qkey"], "${{ " + EXPECTED_EXPR + " }}")
        self.assertIn(EXPECTED_EXPR, self.wf["jobs"]["pipeline-fail-fast"]["concurrency"]["group"])

    def test_synchronize_and_handoff_share_callee_group_while_edited_stays_unblocked(self) -> None:
        qkey = self.wf["jobs"]["route"]["outputs"]["qkey"]
        self.assertEqual(qkey, "${{ " + EXPECTED_EXPR + " }}")

        def eval_qkey(action: str, queue_var: str = "", sha: str = "f5aecf4c72ea", run_id: str = "1") -> str:
            return sha if (action != "edited" and queue_var != "0" and sha) else run_id

        sha = "f5aecf4c72ea1f781e08b7f8c05f95f4916fa9a7"
        keys = {
            eval_qkey("opened", run_id="50723500001", sha=sha),
            eval_qkey("synchronize", run_id="50723584819", sha=sha),
            eval_qkey("reopened", run_id="50723500002", sha=sha),
            eval_qkey("ready_for_review", run_id="50723869999", sha=sha),
            eval_qkey("labeled", run_id="50723869784", sha=sha),
        }
        self.assertEqual(keys, {sha})
        self.assertEqual(eval_qkey("edited", run_id="50723999999", sha=sha), "50723999999")
        self.assertEqual(eval_qkey("synchronize", queue_var="0", run_id="50723584819", sha=sha), "50723584819")
        self.assertEqual(eval_qkey("labeled", queue_var="0", run_id="50723869784", sha=sha), "50723869784")


if __name__ == "__main__":
    unittest.main()
