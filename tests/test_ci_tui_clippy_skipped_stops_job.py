"""cmux-tui-spec.yml's clippy job: a clippy step that never ran stops the steps after it.

The steps after clippy run past its red (`!cancelled()`) so a red clippy step still judges them. With no `if:`,
the clippy step is skipped only when an earlier step failed (the live-base merge, the changed-package clippy
self-test): the job is red already. In 3 of 6 sampled such reds (2026-11-28/29) the ratchet, frame contracts,
changed-module tests and host identity tests then ran 15-24 min more for no verdict (goal
ci-runner-min-per-day-100k). Steps that upload evidence, save caches or release a pool disk keep their own gates.
"""

from __future__ import annotations

import pathlib
import unittest

import yaml

ROOT = pathlib.Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/cmux-tui-spec.yml"
SKIPPED = "steps.clippy.outcome != 'skipped'"
GATED = (
    "visible-only draw ratchet",
    "Rust panic ratchet on changed cmux-tui packages",
    "visible-only frame work contracts",
    "cmux-tui-lib tests of the changed modules",
    "Cloud host identity tests",
)
KEPT = (
    "Upload panic ratchet clippy JSON",
    "Release the pool warm clippy target",
)


class ClippySkippedStopsJobTest(unittest.TestCase):
    def setUp(self) -> None:
        self.steps = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))["jobs"]["clippy"]["steps"]
        self.names = [item.get("name", "") for item in self.steps]

    def step(self, name: str) -> dict:
        return self.steps[self.names.index(name)]

    def test_the_clippy_step_runs_unconditionally(self) -> None:
        # Its skip must mean an earlier failure, never a choice, or the gate would hide a green run's checks.
        clippy = next(item for item in self.steps if item.get("id") == "clippy")
        self.assertNotIn("if", clippy)
        self.assertNotIn("continue-on-error", clippy)

    def test_the_checks_after_clippy_wait_on_it_having_run(self) -> None:
        clippy = self.names.index("cargo clippy --all-targets on changed cmux-tui packages")
        for name in GATED:
            with self.subTest(step=name):
                self.assertGreater(self.names.index(name), clippy)
                cond = self.step(name)["if"]
                self.assertTrue(cond.startswith("${{ !cancelled() && "), cond)
                self.assertIn(SKIPPED, cond)

    def test_evidence_and_cleanup_steps_keep_their_gates(self) -> None:
        for name in KEPT:
            with self.subTest(step=name):
                self.assertNotIn(SKIPPED, self.step(name)["if"])


if __name__ == "__main__":
    unittest.main()
