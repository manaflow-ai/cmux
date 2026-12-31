#!/usr/bin/env python3
"""The one-job nightly runs its webview checks before the signer and skips the retry on a webview red.

cmuxterm-hq#19108 (brief): "Run the webview check first ... before the release build starts." /
"Skip Retry on deterministic reds." docs/ci/nightly-workflow-notes.md#note-51.
"""
from __future__ import annotations

import re
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/nightly.yml"
EARLY = "early-nightly-webviews"
RED_ON_BUILT = (f"needs.{EARLY}.outputs.red_sha == '' || needs.{EARLY}.outputs.red_sha != "
                "needs.resolve-nightly-cmux-tui-client.outputs.build_sha")

# The steps of nightly-next-one that compile this repo's code: a failure there is the tree, not the runner.
COMPILE_STEPS = ("chief-build", "mobile-host-build", "app-release-build", "chief-bundle")


def one_line(value) -> str:
    return re.sub(r"\s+", " ", str(value or "")).strip()


class EarlyNightlyWebviewsTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.jobs = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))["jobs"]

    def needs(self, job: str) -> list[str]:
        value = self.jobs[job].get("needs") or []
        return [value] if isinstance(value, str) else list(value)

    def test_it_runs_beside_resolve_on_decides_head(self) -> None:
        job = self.jobs[EARLY]
        expected = {"decide"}
        if "runner-preflight" not in self.needs("decide"):
            expected.add("runner-preflight")
        self.assertEqual(set(self.needs(EARLY)), expected)
        self.assertEqual(set(self.needs("resolve-nightly-cmux-tui-client")), expected,
                         "webview checks and source resolution run in parallel")
        cond = one_line(job["if"])
        self.assertIn("needs.decide.outputs.one_job == 'true'", cond)
        self.assertIn("needs.decide.outputs.track == 'nightly-next'", cond)
        checkout = next(s for s in job["steps"] if str(s.get("uses", "")).startswith("actions/checkout@"))
        self.assertEqual(checkout["timeout-minutes"], 3)
        self.assertFalse(checkout.get("continue-on-error", False))
        self.assertEqual(checkout["with"]["ref"], "${{ needs.decide.outputs.head_sha }}")
        self.assertFalse(checkout["with"]["persist-credentials"])
        run = next(s for s in job["steps"] if s.get("id") == "checks")["run"]
        self.assertIn("fast_gate_webviews_checks.py", run, "the same check the signer runs")

    def test_it_holds_no_secret_and_never_the_signing_mac(self) -> None:
        job = self.jobs[EARLY]
        self.assertEqual(job["permissions"], {"contents": "read"})
        self.assertNotIn("secrets.", WORKFLOW.read_text(encoding="utf-8").split(f"  {EARLY}:\n", 1)[1]
                         .split("\n  prepare-nightly-variant-primary:", 1)[0])
        self.assertEqual(one_line(job["runs-on"]), one_line(self.jobs["check-nightly-webviews"]["runs-on"]),
                         "check-nightly-webviews' Linux route")

    def test_the_signer_skips_only_the_red_commit(self) -> None:
        # Leo, 2026-11-25: publish blocks on four things; the early webview check no longer holds the signer.
        self.assertNotIn(EARLY, self.needs("nightly-next-one"))
        self.assertIn("steps.webview-checks.outcome == 'failure'",
                      self.jobs["nightly-next-one-presign"]["outputs"]["webview_red"])

    def test_retry_skips_a_webview_red(self) -> None:
        self.assertIn(EARLY, self.needs("retry-nightly-next"))
        cond = one_line(self.jobs["retry-nightly-next"]["if"])
        self.assertIn("nightly-next-one-presign", self.needs("retry-nightly-next"))
        self.assertIn("needs.nightly-next-one-presign.outputs.webview_red != 'true'", cond)
        self.assertIn(RED_ON_BUILT, cond)

    def test_standalone_build_steps_cannot_recompile_on_an_actions_retry(self) -> None:
        # Actions must fail a missing handoff before any compiler runs. Each step also skips a hit.
        job = self.jobs["nightly-next-one"]
        steps = job["steps"]
        stop = next(s for s in steps if s.get("name", "").startswith("Stop when no prebuilt app arrived"))
        for step_id in COMPILE_STEPS:
            step = next(s for s in steps if s.get("id") == step_id)
            self.assertLess(steps.index(stop), steps.index(step))
            condition = one_line(step["if"])
            self.assertIn("steps.nightly-product.outputs.hit != 'true'", condition)
            self.assertIn("inputs.nightly_next_unsigned_run == ''", condition)
            self.assertIn("!env.LEFT_SLOT", condition)
            self.assertNotRegex(condition, r"(always|failure|cancelled)\(")
        self.assertNotIn("compile_red", job.get("outputs") or {})
        self.assertNotIn("needs.nightly-next-one.outputs.compile_red", one_line(self.jobs["retry-nightly-next"]["if"]))

    def test_a_skipped_signer_still_wakes_the_loop_and_reports(self) -> None:
        self.assertIn(EARLY, self.needs("wake-nightly-next-tick"))
        self.assertIn(f"needs.{EARLY}.outputs.red_sha != ''", one_line(self.jobs["wake-nightly-next-tick"]["if"]))
        self.assertIn(EARLY, self.needs("report-nightly-failure"))

    def test_one_job_sets_up_bun_when_the_prebuilt_app_is_reused(self) -> None:
        # A reused nightly product skips the shared web-bundle setup, but the one-job
        # webview check still starts immediately afterward and needs Bun on PATH.
        steps = self.jobs["nightly-next-one"]["steps"]
        for name in ("Restore pinned Bun 1.4.4 for the one-job webview check",
                     "Set up Bun (cmux-next web bundles)"):
            matches = [step for step in steps if step.get("name") == name]
            self.assertEqual(len(matches), 1, f"nightly-next-one has one {name} step")
            condition = one_line(matches[0].get("if"))
            self.assertIn("inputs.nightly_next_unsigned_run == ''", condition)
            self.assertIn("needs.decide.outputs.track == 'nightly-next'", condition)
            self.assertNotIn("steps.nightly-product.outputs.hit", condition,
                             f"{name} must run when nightly-product is reused")


if __name__ == "__main__":
    unittest.main()
