#!/usr/bin/env python3
"""Verify GitHub-Zero Wave 16B *_GHA_OFF schedule cutover switches across 20 cmux scheduled workflows."""

from __future__ import annotations

import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]

WAVE16_CMUX_GATES = {
    "cmux-next-dev-daily-dispatch.yml": ("CMUX_NEXT_DEV_DAILY_DISPATCH_GHA_OFF", ["dispatch"]),
    "cmux-next-stalled-gate-redispatch.yml": ("CMUX_NEXT_STALLED_GATE_REDISPATCH_GHA_OFF", ["stalled-gate-fleet"]),
    "ci-shed-superseded-runs.yml": ("CI_SHED_SUPERSEDED_RUNS_GHA_OFF", ["shed"]),
    "full-ci-idle-sweep.yml": ("FULL_CI_IDLE_SWEEP_GHA_OFF", ["sweep"]),
    "cloud-machine-rollout-step.yml": ("CLOUD_MACHINE_ROLLOUT_STEP_GHA_OFF", ["step"]),
    "cmux-tui-channel-heal.yml": ("CMUX_TUI_CHANNEL_HEAL_GHA_OFF", ["heal"]),
    "app-quota-reading.yml": ("APP_QUOTA_READING_GHA_OFF", ["read"]),
    "nightly-next-tick.yml": ("NIGHTLY_NEXT_TICK_GHA_OFF", ["request"]),
    "storage-maintenance.yml": ("STORAGE_MAINTENANCE_GHA_OFF", [
        "actions-artifacts", "r2-cache", "r2-binaries",
        "r2-census-binaries", "r2-census-cef", "r2-census-ci-cache", "pr-media",
    ]),
    "indexnow.yml": ("INDEXNOW_GHA_OFF", ["notify"]),
    "ui-proof-stale-sweep.yml": ("UI_PROOF_STALE_SWEEP_GHA_OFF", ["sweep"]),
    "ci-health-report.yml": ("CI_HEALTH_REPORT_GHA_OFF", ["report"]),
    "cmux-next-crash-notice.yml": ("CMUX_NEXT_CRASH_NOTICE_GHA_OFF", ["notice"]),
    "cmux-tui-release-delivery.yml": ("CMUX_TUI_RELEASE_DELIVERY_GHA_OFF", ["delivery"]),
    "seed-swiftpm-manifests.yml": ("SEED_SWIFTPM_MANIFESTS_GHA_OFF", ["seed"]),
    "triage-radar.yml": ("TRIAGE_RADAR_GHA_OFF", ["refresh"]),
    "customize-prompts-cold-model.yml": ("CUSTOMIZE_PROMPTS_COLD_MODEL_GHA_OFF", ["prompts"]),
    "feature-flag-review-drift.yml": ("FEATURE_FLAG_REVIEW_DRIFT_GHA_OFF", ["report"]),
    "stale-agent-prs.yml": ("STALE_AGENT_PRS_GHA_OFF", ["stale-agent-prs"]),
    "vercel-auth-health.yml": ("VERCEL_AUTH_HEALTH_GHA_OFF", ["check"]),
}


class Wave16CmuxGhaOffTests(unittest.TestCase):
    def test_all_wave16_cmux_workflows_gate_schedule_with_gha_off(self) -> None:
        for wf_name, (var_name, job_names) in WAVE16_CMUX_GATES.items():
            doc = yaml.safe_load((ROOT / ".github" / "workflows" / wf_name).read_text(encoding="utf-8"))
            expected = f"(github.event_name != 'schedule' || vars.{var_name} != 'true')"
            for jn in job_names:
                with self.subTest(workflow=wf_name, job=jn):
                    cond = str(doc["jobs"][jn].get("if", ""))
                    self.assertIn(expected, cond)


if __name__ == "__main__":
    unittest.main()
