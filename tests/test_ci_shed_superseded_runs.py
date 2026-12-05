#!/usr/bin/env python3
"""Policy tests for scripts/ci/shed_superseded_runs.py over fixture runs (no network): the base autofix carrier kept by main's sweep."""

from __future__ import annotations

import datetime as dt
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/shed_superseded_runs.py"
if str(SCRIPT.parent) not in sys.path:
    sys.path.insert(0, str(SCRIPT.parent))
import shed_superseded_runs as shed  # noqa: E402

class BaseAutofixCarrierTests(unittest.TestCase):
    """2026-11-24: cmux-next base autofix completed no run for 15 hours. Its run on a pushed commit waits up to 45
    minutes for that push's exports, then queues "action exports (Mac)"; by then base has moved, the run has nothing
    running, and each sweep cancelled it as superseded-base (run 45371841534, sweep 45378739122) although it carries
    the exports of every run that deferred to it."""

    PATH = ".github/workflows/cmux-next-base-autofix.yml"

    def carrier(self, **over):
        r = {
            "id": 45371841534, "status": "in_progress", "run_attempt": 1, "event": "push",
            "head_branch": "feat-cmux-next", "head_sha": "7e9b5a72dd", "name": "cmux-next base autofix",
            "path": self.PATH, "created_at": "2026-11-24T10:08:10Z",
            "head_repository": {"full_name": "manaflow-ai/cmux"},
        }
        r.update(over)
        return r

    def why(self, r, jobs=None):
        return shed.verdict(r, "manaflow-ai/cmux", {"feat-cmux-next": "newer-tip", "feature": "tip"}, jobs)

    def test_carrier_whose_mac_exports_wait_for_a_runner_is_kept_after_base_moves(self):
        r = self.carrier()
        done = {"status": "completed", "runner_id": 7, "steps": [{"name": "x"}]}
        waiting = {"status": "queued", "name": "action exports (Mac)", "runner_id": 0, "steps": []}
        pending = {"status": "queued", "name": "autofix feat-cmux-next", "runner_id": 0, "steps": []}
        jobs = {r["id"]: [dict(done, name="action areas the push touched"),
                          dict(done, name="exports from the push's generated files"), waiting, pending]}
        # The ordering that starved it: nothing of the run is running, and its commit is no longer the tip.
        self.assertTrue(shed.unstarted(jobs[r["id"]]))
        self.assertEqual(self.why(r, jobs), "keep:answers-every-push-since")
        self.assertEqual(self.why(self.carrier(status="queued")), "keep:answers-every-push-since")
        picks, counts = shed.plan([r, self.carrier(id=2, status="queued")], "manaflow-ai/cmux",
                                  {"feat-cmux-next": "newer-tip"}, 100, jobs)
        self.assertEqual((picks, counts), ([], {"keep:answers-every-push-since": 2}))

    def test_only_the_base_push_run_of_that_workflow_is_kept(self):
        # Another base push workflow in the same state is still shed, and so is this workflow on a lane branch.
        other = self.carrier(path=".github/workflows/ci.yml", name="CI", status="queued")
        later = dict(other, id=other["id"] + 1, created_at="2026-11-24T10:20:00Z")
        self.assertEqual(shed.verdict(other, "manaflow-ai/cmux", {"feat-cmux-next": "newer-tip"},
                                      newest=shed.newest_base_runs([other, later])), "superseded-base")
        self.assertEqual(self.why(self.carrier(head_branch="feature", status="queued")), "superseded")


class NewestOfWorkflowTests(unittest.TestCase):
    """2026-12-05: the scheduled sweep (it runs from main) shed every feat-cmux-next push run of the path-filtered
    cmux-next tab switch workflow as superseded-base once a later merge moved the tip, though no newer run of that
    workflow existed (run 47496884625 by sweep 47498355018): 17 runs in a row cancelled, the workflow never measured.
    A base push run is shed only behind a newer listed run of its own workflow."""

    PATH = ".github/workflows/cmux-next-tab-switch.yml"

    def tab_run(self, **over):
        r = {
            "id": 47496884625, "status": "queued", "run_attempt": 1, "event": "push",
            "head_branch": "feat-cmux-next", "head_sha": "ba3166b796", "name": "cmux-next tab switch (advisory)",
            "path": self.PATH, "created_at": "2026-12-05T08:00:43Z",
            "head_repository": {"full_name": "manaflow-ai/cmux"},
        }
        r.update(over)
        return r

    def test_newest_run_of_a_workflow_is_kept_when_the_tip_moved(self):
        r = self.tab_run()
        other = self.tab_run(id=r["id"] + 9, path=".github/workflows/cmux-next.yml", created_at="2026-12-05T08:15:00Z")
        self.assertEqual(shed.verdict(r, "manaflow-ai/cmux", {"feat-cmux-next": "newer-tip"},
                                      newest=shed.newest_base_runs([r, other])), "keep:newest-of-workflow")
        picks, _ = shed.plan([r, other], "manaflow-ai/cmux", {"feat-cmux-next": "newer-tip"}, 10)
        self.assertNotIn(r["id"], [p["id"] for p, _ in picks])

    def test_older_run_behind_a_newer_run_of_its_workflow_is_shed(self):
        r = self.tab_run()
        later = self.tab_run(id=r["id"] + 1, head_sha="c0ffee", created_at="2026-12-05T08:15:00Z")
        picks, _ = shed.plan([r, later], "manaflow-ai/cmux", {"feat-cmux-next": "c0ffee"}, 10)
        self.assertEqual([(p["id"], why) for p, why in picks], [(r["id"], "superseded-base")])


if __name__ == "__main__":
    unittest.main()
