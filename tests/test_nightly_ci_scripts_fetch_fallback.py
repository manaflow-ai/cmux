#!/usr/bin/env python3
"""Detector: NIGHTLY's hand-off jobs still get their CI scripts when the host's git mirror route stalls.

Runs 48488239188 and 48494361771 (2026-12-10) failed when every git try stalled. The networked cmux-infra overlay
step (nightly.yml &ci-infra-scripts) that bounded each git try and fell back to codeload is gone since
manaflow-ai/cmux#79728 ("nightly use checked-in ci scripts"): the hand-off jobs now check out .publish-tooling at
${{ github.sha }}. This keeps the fallback coverage on that replacement: a bounded, fail-soft host-mirror checkout
is always followed by GitHub's actions/checkout of the same ref and path when the mirror did not serve it, and
every hand-off job has a GitHub checkout route for its scripts.
"""
from __future__ import annotations

import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WF = ROOT / ".github/workflows/nightly.yml"
TOOLING = ".publish-tooling"
MIRROR = "./.github/actions/mirror-checkout"
HANDOFF_JOBS = ("nightly-next-one", "nightly-next-prebuild", "nightly-next-build", "nightly-next-hedge")


def jobs() -> dict:
    return yaml.safe_load(WF.read_text(encoding="utf-8"))["jobs"]


def is_github_checkout(step: dict) -> bool:
    return str(step.get("uses", "")).startswith("actions/checkout@")


def tooling(step: dict) -> bool:
    return (step.get("with") or {}).get("path") == TOOLING


class CiScriptsFetchFallback(unittest.TestCase):
    def test_the_removed_overlay_step_stays_removed(self):
        for name, job in jobs().items():
            for step in job.get("steps", []) or []:
                self.assertFalse(str(step.get("name", "")).startswith("Run cmux-infra's CI scripts"), name)

    def test_a_mirror_checkout_of_the_scripts_falls_back_to_github(self):
        seen = 0
        for name, job in jobs().items():
            steps = job.get("steps", []) or []
            for i, step in enumerate(steps):
                if not (tooling(step) and step.get("uses") == MIRROR):
                    continue
                seen += 1
                self.assertTrue(step.get("continue-on-error"), f"{name}: a stalled mirror must not fail the job")
                self.assertTrue(step.get("timeout-minutes"), f"{name}: the mirror try must be bounded")
                sid = step.get("id")
                self.assertTrue(sid, name)
                fallback = [s for s in steps[i + 1:] if tooling(s) and is_github_checkout(s)]
                self.assertTrue(fallback, f"{name}: no actions/checkout fallback after {sid}")
                self.assertEqual(fallback[0]["with"].get("ref"), step["with"].get("ref"), name)
                self.assertIn(f"steps.{sid}.outputs.served != 'true'", str(fallback[0].get("if", "")), name)
        self.assertGreater(seen, 0, "no job checks out the scripts from the host mirror; drop this test")

    def test_every_handoff_job_has_a_github_route_for_its_scripts(self):
        all_jobs = jobs()
        for name in HANDOFF_JOBS:
            routes = [s for s in all_jobs[name]["steps"] if tooling(s) and is_github_checkout(s)]
            self.assertTrue(routes, name)
            for s in routes:
                self.assertEqual(s["with"].get("ref"), "${{ github.sha }}", name)
                self.assertFalse(s["with"].get("persist-credentials", True), name)


if __name__ == "__main__":
    unittest.main()
