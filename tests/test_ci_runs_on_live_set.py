#!/usr/bin/env python3
"""No workflow job's `runs-on` names a label outside .github/live-runner-labels.txt.

2026-11-29, Leo: "generally don't keep teh nonsense labels around anymore anywhere esp for jobs like we have our own
borgified stuff so just keep moving onto that we have our own schedulers and stuff". A job sat 236 min on
blacksmith-2vcpu-ubuntu-2404+cmux-row10-probe, a label no runner carries. blacksmith-* and one-off probe labels are
never live; a new label goes in the checked-in set only with a live runner or controller grant behind it.
"""
from __future__ import annotations

import json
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
VOCABULARY = Path(__file__).resolve().parents[1] / ".github" / "runner-vocabulary.json"


def on_demand_labels() -> set[str]:
    """The Namespace overflow shapes (runner-vocabulary.json carriers.namespace.shapes): Namespace starts a fresh VM per
    queued job, so the label needs no registered runner to be live (RFD 0106: owned first, then Namespace; Linux only,
    never the default). Only the listed shapes count: an nscloud-* label outside the vocabulary is still dead, and
    blacksmith-* stays dead whatever the vocabulary says (dead_labels refuses the prefix)."""
    vocab = json.loads(VOCABULARY.read_text(encoding="utf-8"))
    return {s["label"] for s in vocab["carriers"]["namespace"]["shapes"]}


def live_set() -> set[str]:
    listed = {l.strip() for l in LIVE.read_text(encoding="utf-8").splitlines() if l.strip() and not l.startswith("#")}
    return listed | on_demand_labels()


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
        # carrying cmux-l. A vocabulary word (.github/runner-vocabulary.json) is not live until a runner serves it; cmux-l
        # and cmux-m are live since the elastic server carries them (cmux-ci #532), cmux-xl is not listed live.
        self.assertIn("cmux-xl", dead_labels({"cmux-xl": {"x.yml j runs-on"}}, live_set()))
        self.assertEqual(dead_labels({"cmux-l": {"cmux-tui-spec.yml acpmux-sim runs-on"}}, live_set()), {})

    def test_namespace_overflow_shapes_are_live_and_nothing_else_vendor(self):
        # 2026-12-10: #80167 made cmux-need-secret jobs spill to nscloud-ubuntu-24.04-amd64-2x4 on a re-run; Namespace
        # provisions that shape per job, so it is live. A shape the vocabulary does not list, or a Blacksmith shape the
        # vocabulary does list, stays dead.
        live = live_set()
        self.assertEqual(dead_labels({"nscloud-ubuntu-24.04-amd64-2x4": {"x.yml j runs-on"}}, live), {})
        self.assertIn("nscloud-ubuntu-24.04-amd64-3x7", dead_labels({"nscloud-ubuntu-24.04-amd64-3x7": {"x"}}, live))
        self.assertIn("blacksmith-2vcpu-ubuntu-2404", dead_labels({"blacksmith-2vcpu-ubuntu-2404": {"x"}}, live))

        self.assertFalse(any(l.startswith("blacksmith-") for l in on_demand_labels()))


if __name__ == "__main__":
    unittest.main()
