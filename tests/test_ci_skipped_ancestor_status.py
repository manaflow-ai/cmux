#!/usr/bin/env python3
"""A job whose `if:` has no status function inherits `success()`, which checks every ancestor, not just `needs:`.

So when a parent runs on `!cancelled()` past a skipped grandparent, the child is still skipped. #78325 put a
push-only `coalesce` job ahead of ios-review-gate's `plan`; on every dispatch since, `lint` was skipped and the
report failed closed on "the guideline lint left no result". This test flags that shape in any workflow: a job with
no status function that needs a parent which has one and needs something itself.

A skip that is intended (the grandparent's condition is a subset of the child's) goes in ALLOWED with the reason.
"""
from __future__ import annotations

import re
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
STATUS = re.compile(r"\b(always|cancelled|failure|success)\(\)")

# (workflow, child, parent): why the inherited skip is intended.
ALLOWED = {
    ("cmux-next-fast-tier-seed.yml", "seed", "due"): (
        "coalesce runs only on manaflow-ai/cmux feat-cmux-next, and seed requires the same, so a coalesce skip "
        "means seed would skip anyway"
    ),
}


def needs(job: dict) -> list[str]:
    n = job.get("needs") or []
    return [n] if isinstance(n, str) else list(n)


def has_status(job: dict) -> bool:
    return bool(STATUS.search(str(job.get("if", ""))))


def hits(workflows: Path) -> list[tuple[str, str, str]]:
    out = []
    for path in sorted([*workflows.glob("*.yml"), *workflows.glob("*.yaml")]):
        jobs = (yaml.safe_load(path.read_text()) or {}).get("jobs") or {}
        for child, job in jobs.items():
            if not isinstance(job, dict) or has_status(job):
                continue
            for parent in needs(job):
                p = jobs.get(parent)
                if isinstance(p, dict) and has_status(p) and needs(p):
                    out.append((path.name, child, parent))
    return out


class SkippedAncestorStatus(unittest.TestCase):
    def test_no_job_is_skipped_by_a_grandparent_its_parent_ran_past(self):
        bad = [h for h in hits(ROOT / ".github/workflows") if h not in ALLOWED]
        self.assertEqual(
            bad,
            [],
            "these jobs inherit success() and skip whenever a grandparent skips, even though their parent ran; "
            "prefix their if: with `!cancelled() && needs.<parent>.result == 'success' && (...)`",
        )

    def test_allowed_entries_are_still_live(self):
        live = set(hits(ROOT / ".github/workflows"))
        self.assertEqual(sorted(set(ALLOWED) - live), [], "drop ALLOWED entries the detector no longer finds")


if __name__ == "__main__":
    unittest.main()
