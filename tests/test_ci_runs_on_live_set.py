#!/usr/bin/env python3
"""No workflow job's `runs-on` names a label outside .github/live-runner-labels.txt.

2026-11-29, Leo: "generally don't keep teh nonsense labels around anymore anywhere esp for jobs like we have our own
borgified stuff so just keep moving onto that we have our own schedulers and stuff". A job sat 236 min on
blacksmith-2vcpu-ubuntu-2404+cmux-row10-probe, a label no runner carries. blacksmith-* and one-off probe labels are
never live; a new label goes in the checked-in set only with a live runner or controller grant behind it.
"""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import test_ci_label_has_provider as providers  # noqa: E402

# One baseline entry, removed by its follow-up PR: language-boundaries.yml needs Leo's leo-approved-port label to edit,
# so its blacksmith literal moves in its own PR. Nothing else may be added here.
BASELINE = {("blacksmith-4vcpu-ubuntu-2404", "language-boundaries.yml language-boundaries runs-on"),
            ("blacksmith-2vcpu-ubuntu-2404", "language-boundaries.yml language-boundaries runs-on")}

LIVE = Path(__file__).resolve().parents[1] / ".github" / "live-runner-labels.txt"


def live_set() -> set[str]:
    return {l.strip() for l in LIVE.read_text(encoding="utf-8").splitlines() if l.strip() and not l.startswith("#")}


def dead_labels(labels: dict[str, set[str]], live: set[str]) -> dict[str, list[str]]:
    out = {}
    for l, srcs in labels.items():
        if l not in live or l.startswith("blacksmith-") or "probe" in l:
            left = sorted(x for x in srcs if (l, x) not in BASELINE)
            if left:
                out[l] = left
    return out


class RunsOnLiveSet(unittest.TestCase):
    def test_every_runs_on_label_is_live(self):
        self.assertEqual(dead_labels(providers._runs_on_labels(), live_set()), {})

    def test_a_dead_label_fails(self):
        for dead in ("blacksmith-4vcpu-ubuntu-2404", "blacksmith-2vcpu-ubuntu-2404+cmux-row10-probe", "cmux-unknown"):
            self.assertIn(dead, dead_labels({dead: {"x.yml j runs-on"}}, live_set() | {"blacksmith-4vcpu-ubuntu-2404"}
                                            if dead.startswith("blacksmith-4") else live_set()))
        self.assertEqual(dead_labels({"cmux-linux": {"x"}}, live_set()), {})

    def test_a_size_word_no_runner_carries_fails(self):
        # 2026-12-09: acpmux-sim's [cmux-linux, cmux-l] fallback waited past 2 h (job 148708349163) with 0 online runners
        # carrying cmux-l. A vocabulary word (.github/runner-vocabulary.json) is not live until a runner serves it.
        self.assertIn("cmux-l", dead_labels({"cmux-l": {"cmux-tui-spec.yml acpmux-sim runs-on"}}, live_set()))


if __name__ == "__main__":
    unittest.main()
