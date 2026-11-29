#!/usr/bin/env python3
"""cmux-next.yml's heavy-at-land switch (CI_CMUX_NEXT_AT_LAND=1).

A ready-to-land PR into feat-cmux-next runs the heavy jobs only on the event
that hands it to land (the `ready-to-land` or `full-ci` labeled event), not on
every push while the label sits on it. Unset (the default), every job's `if:`
is today's: the added clause is a no-op unless the variable reads '1'.
Leo, 2026-11-23: "de facto, im asking for 99% fewer minutes of ci time, period."

Run: python3 -m unittest tests.test_cmux_next_at_land
"""

from __future__ import annotations

import unittest
from pathlib import Path

import yaml

WORKFLOW = Path(__file__).resolve().parents[1] / ".github/workflows/cmux-next.yml"
HEAVY = ("checks", "web-bundles", "same-tree-cmux-tui", "swift-canary-fleet", "app-compile-fleet", "swift-canary",
         "fast-tier-fleet", "fast-tier-fleet-mac", "fast-tier", "fast-tier-cargo", "daemon-test",
         "generated-files-linux", "generated-files", "release-compile-fast", "release-compile",
         "cmux-scheme-compile-fleet", "cmux-scheme-compile", "dev-daily-place", "crash-ends-app")
CLAUSE = ("!(github.event_name == 'pull_request' && github.event.pull_request.base.ref == 'feat-cmux-next' && "
          "format('{0}', vars.CI_CMUX_NEXT_AT_LAND) == '1' && contains(github.event.pull_request.labels.*.name, 'ready-to-land') && "
          "!(github.event.action == 'labeled' && contains(fromJSON('[\"full-ci\",\"ready-to-land\"]'), github.event.label.name)))")


def at_land_skips(var: str, event: str, base: str, labels: list[str], action: str, label: str = "") -> bool:
    """The clause, by hand: True when it skips the job."""
    return (event == "pull_request" and base == "feat-cmux-next" and var == "1" and "ready-to-land" in labels
            and not (action == "labeled" and label in ("full-ci", "ready-to-land")))


class CmuxNextAtLandTest(unittest.TestCase):
    def setUp(self) -> None:
        self.jobs = yaml.safe_load(WORKFLOW.read_text())["jobs"]

    def test_every_heavy_job_carries_the_clause(self) -> None:
        for name in HEAVY:
            cond = str(self.jobs[name].get("if", ""))
            self.assertIn(f") && {CLAUSE} }}}}", cond, name)

    def test_unset_variable_changes_nothing(self) -> None:
        for action in ("opened", "synchronize", "reopened", "ready_for_review", "labeled"):
            self.assertFalse(at_land_skips("", "pull_request", "feat-cmux-next", ["ready-to-land"], action, "ready-to-land"))

    def test_on_a_ready_head_runs_only_on_the_hand_off(self) -> None:
        self.assertTrue(at_land_skips("1", "pull_request", "feat-cmux-next", ["ready-to-land"], "synchronize"))
        self.assertFalse(at_land_skips("1", "pull_request", "feat-cmux-next", ["ready-to-land"], "labeled", "ready-to-land"))
        self.assertFalse(at_land_skips("1", "pull_request", "feat-cmux-next", ["ready-to-land", "full-ci"], "labeled", "full-ci"))

    def test_heads_without_the_label_and_pushes_are_untouched(self) -> None:
        self.assertFalse(at_land_skips("1", "pull_request", "feat-cmux-next", [], "synchronize"))
        self.assertFalse(at_land_skips("1", "push", "feat-cmux-next", ["ready-to-land"], ""))
        self.assertFalse(at_land_skips("1", "pull_request", "main", ["ready-to-land"], "synchronize"))


if __name__ == "__main__":
    unittest.main()
