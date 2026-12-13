#!/usr/bin/env python3
"""Each landed feat-cmux-next push can publish its own tree to completion.

A feat-cmux-next tree build runs to completion and next-feat-build then builds the head current at that point
(Leo, 2026-12-06). Change tree-preflight's group, the coalesce calls, base-coalesce.yml's queue_dispatch or
next-feat-build only with this test green.
"""

from __future__ import annotations

import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/cmux-tui-artifacts.yml"


def load(path: Path) -> dict:
    return yaml.safe_load(path.read_text(encoding="utf-8"))


class RunToCompletion(unittest.TestCase):
    def setUp(self) -> None:
        self.doc = load(WORKFLOW)
        self.jobs = self.doc["jobs"]

    def test_no_stale_abandon_paths(self) -> None:
        self.assertNotIn("supersede-feat-runs", self.jobs)
        for name, job in self.jobs.items():
            with self.subTest(job=name):
                self.assertNotIn("supersede-feat-runs", job.get("needs", []) if isinstance(job.get("needs"), list)
                                 else [job.get("needs")])
        steps_text = yaml.safe_dump(self.jobs)
        for gone in ("--trunk-tip-only", "cmux-tui-feat-push-preflight", "cmux_tui_feat_supersede",
                     "Superseded feat-cmux-next push", "--coalesce-base"):
            with self.subTest(gone=gone):
                self.assertNotIn(gone, steps_text)

    def test_preflight_has_a_group_per_run(self) -> None:
        conc = self.jobs["tree-preflight"]["concurrency"]
        self.assertEqual(conc["group"], "${{ format('cmux-tui-preflight-{0}-{1}', github.run_id, github.run_attempt) }}")
        self.assertFalse(conc["cancel-in-progress"])

    def test_pushes_reach_preflight_independently(self) -> None:
        conc = self.doc["concurrency"]
        self.assertIn("refs/heads/feat-cmux-next", conc["group"])
        self.assertIn("github.sha", conc["group"])
        self.assertFalse(conc["cancel-in-progress"])

        preflight = self.jobs["tree-preflight"]
        # ci-infra-overlay only while the job lays the artifact; .github/actions/ci-infra-lay needs no job (RFD 0284).
        self.assertIn(preflight["needs"], (["push-gate", "ci-infra-overlay"], ["push-gate"]))
        self.assertIn("github.ref == 'refs/heads/feat-cmux-next'", preflight["if"])
        self.assertFalse(any("base-coalesce.yml" in job.get("uses", "") for job in self.jobs.values()))

    def test_identical_trees_use_the_key_claim(self) -> None:
        steps = self.jobs["tree-preflight"]["steps"]
        inspect = next(step for step in steps if step.get("id") == "inspect")
        self.assertIn("cmux-tui-tree-claim.sh", inspect["run"])
        self.assertIn("owns_key", inspect["run"])
        self.assertIn("needs.tree-preflight.outputs.owns_key", self.jobs["build"]["if"])
        self.assertIn("needs.tree-preflight.outputs.owns_key", self.jobs["build-linux"]["if"])


if __name__ == "__main__":
    unittest.main(verbosity=2)
