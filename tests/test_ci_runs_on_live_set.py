#!/usr/bin/env python3
"""No workflow job's `runs-on` names a label outside .github/live-runner-labels.txt.

2026-11-29, Leo: "generally don't keep teh nonsense labels around anymore anywhere esp for jobs like we have our own
borgified stuff so just keep moving onto that we have our own schedulers and stuff". A job sat 236 min on
blacksmith-2vcpu-ubuntu-2404+cmux-row10-probe, a label no runner carries. blacksmith-* and one-off probe labels are
never live; a new label goes in the checked-in set only with a live runner or controller grant behind it.
"""
from __future__ import annotations

import fnmatch
import re
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import test_ci_label_has_provider as providers  # noqa: E402

# One baseline entry, removed by its follow-up PR: language-boundaries.yml needs Leo's leo-approved-port label to edit,
# so its blacksmith literal moves in its own PR. Nothing else may be added here.
BASELINE = {("blacksmith-4vcpu-ubuntu-2404", "language-boundaries.yml language-boundaries runs-on"),
            ("blacksmith-2vcpu-ubuntu-2404", "language-boundaries.yml language-boundaries runs-on")}

# Namespace is a live overflow pool: the re-run rung `github.run_attempt == 1 && 'OWNED' || 'nscloud-ubuntu-24.04-amd64-NxM'`
# (scripts/ci/owned_linux_spill.py, #77009) boots a fresh VM per job and no owned runner registers it, so it is never in
# the checked-in set. Its shape is guarded by test_ci_namespace_overflow_read.py (only that rung may name one).
NAMESPACE_RUNG = re.compile(r"nscloud-ubuntu-\d+\.\d+-amd64-\d+x\d+")

LIVE = Path(__file__).resolve().parents[1] / ".github" / "live-runner-labels.txt"


def served_by_a_runner_provider(label: str) -> bool:
    """A label one of our own providers (runner-set or reconciler, tests/ci_label_providers.json) serves by glob, e.g. the
    Mac controller's cmux-size-*c / cmux-mem-*g / cmux-sim-* or the Linux reconciler's cmux-need-*."""
    for spec in providers.load_providers().get("providers", {}).values():
        if spec.get("kind") in ("runner-set", "reconciler") and any(fnmatch.fnmatchcase(label, g) for g in spec.get("serves", [])):
            return True
    return False


def live_set() -> set[str]:
    return {l.strip() for l in LIVE.read_text(encoding="utf-8").splitlines() if l.strip() and not l.startswith("#")}


def dead_labels(labels: dict[str, set[str]], live: set[str]) -> dict[str, list[str]]:
    out = {}
    for l, srcs in labels.items():
        if NAMESPACE_RUNG.fullmatch(l) or (not l.startswith("blacksmith-") and served_by_a_runner_provider(l)):
            continue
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

    def test_the_namespace_rung_is_live_but_a_blacksmith_or_unknown_label_is_not(self):
        self.assertEqual(dead_labels({"nscloud-ubuntu-24.04-amd64-2x4": {"x.yml j runs-on"}}, live_set()), {})
        self.assertIn("nscloud-ubuntu-24.04-amd64", dead_labels({"nscloud-ubuntu-24.04-amd64": {"x"}}, live_set()))
        self.assertIn("blacksmith-4vcpu-ubuntu-2404", dead_labels({"blacksmith-4vcpu-ubuntu-2404": {"x"}}, live_set()))


    def test_a_label_a_runner_provider_serves_is_live(self):
        for ok in ("cmux-size-6c", "cmux-mem-16g", "cmux-sim-1", "cmux-need-build-highmem"):
            self.assertEqual(dead_labels({ok: {"x"}}, live_set()), {}, ok)
        self.assertIn("cmux-has-docker", dead_labels({"cmux-has-docker": {"x"}}, live_set()))


if __name__ == "__main__":
    unittest.main()
