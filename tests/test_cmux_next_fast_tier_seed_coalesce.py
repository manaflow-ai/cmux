#!/usr/bin/env python3
"""cmux-next-fast-tier-seed.yml coalesces its per-push jobs to one run per 30-minute window (RFD 0200 tier 3).

The switch is checked in, on by default: only vars.NEXT_FAST_TIER_SEED_COALESCE == '0' runs every push. Every
per-push job (the due check and the content-keyed seeds) needs the coalesce job and skips when it says run=false;
the Mac seed follows the due check.
"""
from __future__ import annotations

import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
SEED = ROOT / ".github/workflows/cmux-next-fast-tier-seed.yml"
PER_PUSH = ("due", "ghostty-next-gitdir", "toolchains", "playwright-apt")
# RFD 0284 step 2 (cmux#78543): the job that fetches cmux-infra's scripts/ci at ci-stable for the jobs that read it. A
# few-second fetch that builds nothing, so it is plumbing beside the coalesce gate, not a per-push job behind it.
OVERLAY = "ci-infra-overlay"


def needs_of(job: dict) -> list[str]:
    needs = job.get("needs")
    return [needs] if isinstance(needs, str) else list(needs or [])


def jobs() -> dict:
    return yaml.safe_load(SEED.read_text())["jobs"]


class FastTierSeedCoalesceTests(unittest.TestCase):
    def test_the_coalesce_job_calls_base_coalesce_on_a_30_minute_window(self):
        job = jobs()["coalesce"]
        self.assertEqual(job["uses"], "./.github/workflows/base-coalesce.yml")
        self.assertEqual(job["with"]["key"], "cmux-next-fast-tier-seed")
        self.assertEqual(job["with"]["hold_minutes"], 30)
        self.assertEqual(job["permissions"], {"actions": "read"})

    def test_the_default_coalesces_and_only_0_runs_every_push(self):
        switch = jobs()["coalesce"]["with"]["no_coalesce"]
        self.assertEqual(switch, "${{ format('{0}', vars.NEXT_FAST_TIER_SEED_COALESCE) == '0' }}")

    def test_every_per_push_job_skips_when_a_newer_window_covers_it(self):
        all_jobs = jobs()
        for name in PER_PUSH:
            with self.subTest(job=name):
                job = all_jobs[name]
                self.assertEqual([n for n in needs_of(job) if n != OVERLAY], ["coalesce"])
                self.assertIn("!cancelled()", job["if"])
                self.assertIn("needs.coalesce.outputs.run != 'false'", job["if"])
                self.assertIn("github.ref == 'refs/heads/feat-cmux-next'", job["if"])

    def test_no_other_top_level_job_runs_outside_the_coalesce_gate(self):
        for name, job in jobs().items():
            if name == "coalesce":
                continue
            if name == OVERLAY:
                self.assertEqual(job.get("uses"), "./.github/workflows/ci-infra-overlay.yml")
                continue
            with self.subTest(job=name):
                needs = needs_of(job)
                self.assertTrue("coalesce" in needs or any(n in PER_PUSH for n in needs), name)


if __name__ == "__main__":
    unittest.main()
