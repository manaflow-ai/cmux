#!/usr/bin/env python3
"""The nightly's producer and signer lay the same ci-infra/stable commit.

Why: run 48757528629 (2026-12-11): nightly-next-build laid cmux-infra 2dd140dd (no R2 handoff publish) and
nightly-next-one laid f02b26f5 (waits for it), because each job resolved the live ref when it started.
Design: cmuxterm-hq docs/design/cmux-ci-live-infra-ref.md. Note:
docs/ci/nightly-workflow-notes/2026-12-11-one-ci-infra-ref-per-run.md.
"""
from __future__ import annotations

import os
import subprocess
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github" / "workflows" / "nightly.yml"
OVERLAY = "Run cmux-infra's CI scripts at ci-stable"
HANDOFF_JOBS = ("nightly-next-one", "nightly-next-prebuild", "nightly-next-build", "nightly-next-hedge")
RUN_REF = "${{ needs.decide.outputs.ci_infra_ref }}"
A = "a" * 40
B = "b" * 40


def jobs() -> dict:
    return yaml.safe_load(WORKFLOW.read_text())["jobs"]


def needs(job: dict) -> list[str]:
    value = job.get("needs", [])
    return [value] if isinstance(value, str) else list(value)


def overlay_script() -> str:
    for step in jobs()["decide"]["steps"]:
        if str(step.get("name", "")).startswith(OVERLAY):
            return step["run"]
    raise AssertionError("decide has no overlay step")


def chosen_ref(**env: str) -> str:
    """Run the overlay step's ref choice (everything before its first network call) and print ref|how."""
    script = overlay_script()
    head = script[: script.index("  fail() {") if "  fail() {" in script else script.index("fail() {")]
    clean = {k: v for k, v in os.environ.items() if k not in ("CI_INFRA_PIN", "CI_INFRA_RUN_REF")}
    out = subprocess.run(["bash", "-c", head + '\nprintf "%s|%s" "$ref" "$how"\n'], env={**clean, **env},
                         capture_output=True, text=True, check=True, timeout=20)
    return out.stdout


class OneRefPerRun(unittest.TestCase):
    def test_live_ref_without_a_run_ref(self):
        self.assertEqual(chosen_ref().split("|")[0], "refs/heads/ci-infra/stable")

    def test_run_ref_is_fetched(self):
        self.assertEqual(chosen_ref(CI_INFRA_RUN_REF=A).split("|")[0], A)

    def test_pin_wins_over_run_ref(self):
        ref, how = chosen_ref(CI_INFRA_PIN=B, CI_INFRA_RUN_REF=A).split("|")
        self.assertEqual((ref, how), (B, "frozen by vars.CI_INFRA_PIN"))

    def test_a_run_ref_that_is_not_a_sha_is_ignored(self):
        for bad in ("refs/heads/main", "pr-head", A[:39], A.upper()):
            self.assertEqual(chosen_ref(CI_INFRA_RUN_REF=bad).split("|")[0], "refs/heads/ci-infra/stable", bad)

    def test_overlay_exports_the_commit_it_laid(self):
        self.assertIn('echo "CI_INFRA_REF_SHA=$ref_sha" >> "$GITHUB_ENV"', overlay_script())

    def test_decide_outputs_the_commit(self):
        decide = jobs()["decide"]
        self.assertEqual(decide["outputs"].get("ci_infra_ref"), "${{ steps.ci-infra-ref.outputs.sha }}")
        names = [str(s.get("name", "")) for s in decide["steps"]]
        ids = [s.get("id") for s in decide["steps"]]
        overlay = next(i for i, n in enumerate(names) if n.startswith(OVERLAY))
        self.assertGreater(ids.index("ci-infra-ref"), overlay, "the output step must follow the overlay step")

    def test_handoff_jobs_take_the_run_ref(self):
        all_jobs = jobs()
        for name in HANDOFF_JOBS:
            job = all_jobs[name]
            self.assertIn("decide", needs(job), name)
            self.assertEqual(job.get("env", {}).get("CI_INFRA_RUN_REF"), RUN_REF, name)

    def test_every_job_with_the_run_ref_needs_decide(self):
        for name, job in jobs().items():
            if job.get("env", {}).get("CI_INFRA_RUN_REF"):
                self.assertIn("decide", needs(job), name)


if __name__ == "__main__":
    unittest.main()
