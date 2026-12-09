"""A ready-to-land (or full-ci) re-add on the same head queues behind the in-flight pr-router run, never cancels it.

Leo, 2026-11-21: "de facto, im asking for 99% fewer minutes of ci time, period."

A bot takes ready-to-land off and puts it back on the same head every few minutes. In the shared
`pr-router-{PR}` group each re-add cancelled the in-flight run and its 20-55 min nightly pr build compile
(#47278 head 9b27d460; 15.6 runner-h/day of same-head cancels on the 24 h to 2026-11-27T10Z). The handoff labels
now get a group per head with cancel-in-progress off, and a draft marked ready joins it (Leo, 2026-12-07, on the CI
job audit: why does everything run on every build); CI_PR_ROUTER_HANDOFF_QUEUE=0 restores the old behaviour.
"""
from __future__ import annotations

import unittest
from pathlib import Path

import yaml

ROUTER = Path(__file__).resolve().parents[1] / ".github/workflows/pr-router.yml"
VAR = "format('{0}', vars.CI_PR_ROUTER_HANDOFF_QUEUE) != '0'"


class HandoffQueue(unittest.TestCase):
    def setUp(self) -> None:
        self.conc = yaml.safe_load(ROUTER.read_text())["concurrency"]

    def test_ready_to_land_gets_a_group_per_head_behind_the_var(self) -> None:
        group = self.conc["group"]
        self.assertTrue(group.startswith("pr-router-${{ github.event.pull_request.number }}"), group)
        self.assertIn(
            "github.event.label.name == 'ready-to-land' && " + VAR
            + " && format('-land-{0}', github.event.pull_request.head.sha)", group)
        # full-ci and a draft marked ready join the same per-head queue (both start the full route of that head; in
        # groups of their own they ran it twice side by side, cmux#75395 runs 47605515761 and 47605516199); with the
        # var at 0 full-ci keeps its own per-head group (#54957) and a ready run one of its own (cmux#62221).
        self.assertIn("format('-{0}-{1}', " + VAR + " && 'land' || 'full', github.event.pull_request.head.sha)", group)
        self.assertIn("github.event.action == 'ready_for_review' && (" + VAR
                      + " && format('-land-{0}', github.event.pull_request.head.sha)"
                      + " || format('-ready-{0}', github.run_id))", group)

    def test_handoff_labels_queue_and_everything_else_cancels(self) -> None:
        cancel = self.conc["cancel-in-progress"]
        self.assertIsInstance(cancel, str, "cancel-in-progress must be an expression, not a constant")
        self.assertEqual(
            cancel,
            "${{ !((github.event.action == 'labeled' && contains(fromJSON('[\"full-ci\",\"ready-to-land\"]'), "
            "github.event.label.name) || github.event.action == 'ready_for_review') && " + VAR + ") }}")


if __name__ == "__main__":
    unittest.main()
