"""A ready-to-land (or full-ci) re-add on the same head queues behind the in-flight pr-router run, never cancels it.

Leo, 2026-11-21: "de facto, im asking for 99% fewer minutes of ci time, period."

A bot takes ready-to-land off and puts it back on the same head every few minutes. In the shared
`pr-router-{PR}` group each re-add cancelled the in-flight run and its 20-55 min nightly pr build compile
(#47278 head 9b27d460; 15.6 runner-h/day of same-head cancels on the 24 h to 2026-11-27T10Z). The handoff labels
now queue per head on each callee job (cancel-in-progress off), and a draft marked ready joins it (Leo, 2026-12-07, on the CI
job audit: why does everything run on every build); CI_PR_ROUTER_HANDOFF_QUEUE=0 restores the old behaviour.

The queue is on the callee jobs, not the workflow: in a per-head workflow group the router job of cmux#77467's
ready-to-land pulse (2026-12-08 14:00:49Z) waited behind the earlier run's 35 min pipeline, so cmux/land-tier posted at
14:36:30Z, 36 min after the ask (RFD 0045, the landing tail). Leo, 2026-12-05 ("are these useful checks or noise
checks / skip the noise / merge / then improve"): a land-tier status nothing posts is a noise check.
"""
from __future__ import annotations

import unittest
from pathlib import Path

import yaml

ROUTER = Path(__file__).resolve().parents[1] / ".github/workflows/pr-router.yml"
VAR = "format('{0}', vars.CI_PR_ROUTER_HANDOFF_QUEUE) != '0'"


class HandoffQueue(unittest.TestCase):
    def setUp(self) -> None:
        self.wf = yaml.safe_load(ROUTER.read_text())
        self.conc = self.wf["concurrency"]

    def test_ready_to_land_gets_a_group_per_head_behind_the_var(self) -> None:
        group = self.conc["group"]
        self.assertTrue(group.startswith("pr-router-${{ github.event.pull_request.number }}"), group)
        self.assertIn(
            "github.event.label.name == 'ready-to-land' && " + VAR
            + " && format('-land-run-{0}', github.run_id)", group)
        # full-ci and a draft marked ready join the same per-head queue (both start the full route of that head; in
        # groups of their own they ran it twice side by side, cmux#75395 runs 47605515761 and 47605516199); with the
        # var at 0 full-ci keeps its own per-head group (#54957) and a ready run one of its own (cmux#62221).
        self.assertIn("format('-{0}-{1}', " + VAR + " && 'land-run' || 'full', " + VAR
                      + " && github.run_id || github.event.pull_request.head.sha)", group)
        self.assertIn("github.event.action == 'ready_for_review' && (" + VAR
                      + " && format('-land-run-{0}', github.run_id)"
                      + " || format('-ready-{0}', github.run_id))", group)

    def test_the_router_job_never_waits_in_a_per_head_group(self) -> None:
        """Detector: the workflow group of a handoff event is per run (the router job posts cmux/land-tier at once);
        a per-head `-land-{sha}` there puts the router behind the earlier run's whole pipeline (cmux#77467, 36 min)."""
        group = self.conc["group"]
        self.assertNotIn("format('-land-{0}', github.event.pull_request.head.sha)", group)
        self.assertNotIn("&& 'land' || 'full', github.event.pull_request.head.sha)", group)
        self.assertNotIn("concurrency", self.wf["jobs"]["route"], "the router job takes no group of its own")

    def test_the_queue_key_is_the_head_on_a_handoff_and_the_run_otherwise(self) -> None:
        qkey = self.wf["jobs"]["route"]["outputs"]["qkey"]
        self.assertIn(VAR + " && github.event.pull_request.head.sha || github.run_id", qkey)

    def test_every_callee_queues_per_head_on_a_handoff(self) -> None:
        # ci-infra-overlay (RFD 0284, cmux#78543) is a few-second fetch of cmux-infra's scripts/ci, no pipeline: a
        # cancel of it costs nothing, and pr_router.py's NOT_ROUTED sets it aside the same way.
        overlay = self.wf["jobs"].get("ci-infra-overlay")
        if overlay is not None:
            self.assertEqual(overlay.get("uses"), "./.github/workflows/ci-infra-overlay.yml")
        calls = {k: v for k, v in self.wf["jobs"].items()
                 if str(v.get("uses", "")).startswith("./") and k != "ci-infra-overlay"}
        self.assertGreater(len(calls), 20)
        for name, job in calls.items():
            conc = job.get("concurrency")
            self.assertIsInstance(conc, dict, f"{name}: a callee job carries the handoff queue")
            self.assertIn(f"-{name}-", conc["group"], name)  # one group per job: a shared one would cancel its siblings
            key = "needs.route.outputs.qkey || github.run_id" if name != "pipeline-fail-fast" else VAR
            self.assertIn(key, conc["group"], name)
            self.assertIs(conc["cancel-in-progress"], False, name)

    def test_handoff_labels_queue_and_everything_else_cancels(self) -> None:
        cancel = self.conc["cancel-in-progress"]
        self.assertIsInstance(cancel, str, "cancel-in-progress must be an expression, not a constant")
        self.assertEqual(
            cancel,
            "${{ !((github.event.action == 'labeled' && contains(fromJSON('[\"full-ci\",\"ready-to-land\"]'), "
            "github.event.label.name) || github.event.action == 'ready_for_review') && " + VAR + ") }}")


if __name__ == "__main__":
    unittest.main()
