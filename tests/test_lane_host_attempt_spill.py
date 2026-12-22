#!/usr/bin/env python3
"""Check the migration off cmux-lane-host-linux and the jobs that still use it.

Migrated credential-free jobs use the gate/overflow switch. The legacy status
job keeps its rerun switch, and the credentialed Hot Verify jobs keep the owned
agent hosts on every attempt for first-party runs.
"""

from __future__ import annotations

import json
import unittest
from pathlib import Path

import yaml

_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


def _safe_load_yaml(stream):
    return yaml.load(stream, Loader=_YAML_SAFE_LOADER)

WORKFLOWS = Path(__file__).resolve().parents[1] / ".github" / "workflows"
LABEL = "'cmux-agent-host-linux'"
SPILL = "github.run_attempt > 1 && (vars.CI_GATE_LINUX || fromJSON(vars.RUNNER_POOLS).linux_4) || 'cmux-agent-host-linux' }}"
SWITCH = "|| vars.CI_GATE_LINUX || vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}"
OWNED_ROUTE = (
    "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' "
    "|| github.event_name == 'pull_request' "
    "&& github.event.pull_request.head.repo.full_name != github.repository && 'ubuntu-24.04' "
    f"|| {LABEL} }}}}"
)
MOVED_RERUN_JOBS = {
    ("ci-guards.yml", "guard-status"),
    ("ci-guards.yml", "workflow-guard-submodule-forward-only"),
    ("ci-guards.yml", "workflow-guard-history"),
    ("ci-guards.yml", "workflow-guard-source-lints"),
    ("ci-web.yml", "web-subarea-scope"),
    ("ci-web.yml", "react-apps-check"),
    ("ci-web.yml", "webviews-test-durations"),
    ("ci-web.yml", "web-status"),
    ("cmux-next-guards.yml", "fast-check-route"),
    ("cmux-next-hot-verify.yml", "rust"),
    ("cmux-next-hot-verify.yml", "request"),
}
OWNED_CREDENTIALED_JOBS = {
    ("cmux-next-hot-verify.yml", "plan"),
    ("cmux-next-hot-verify.yml", "target"),
    ("cmux-next-hot-verify.yml", "web"),
}
LEGACY_RERUN_JOBS: set[tuple[str, str]] = set()
# Pending retirement in cmux#81355 (acpmux spec jobs).
IN_FLIGHT_RETIREMENT = {"cmux-tui-spec.yml"}


def all_jobs():
    for path in sorted(WORKFLOWS.glob("*.yml")):
        doc = _safe_load_yaml(path.read_text(encoding="utf-8")) or {}
        for name, job in (doc.get("jobs") or {}).items():
            if isinstance(job, dict):
                yield path.name, name, job, str(job.get("runs-on") or "")


def credentialed(job) -> bool:
    return "secrets." in json.dumps(job) or bool(job.get("environment"))


class LaneHostAttemptSpill(unittest.TestCase):
    def test_retired_lane_host_credential_free_jobs_use_cmux_linux_with_gate_overflow_switch(self):
        found = {(f, n): (job, r) for f, n, job, r in all_jobs() if (f, n) in MOVED_RERUN_JOBS}
        self.assertEqual(set(found), MOVED_RERUN_JOBS)
        for (f, n), (job, runs_on) in sorted(found.items()):
            with self.subTest(job=f"{f}:{n}"):
                self.assertFalse(credentialed(job))
                self.assertTrue(runs_on.rstrip().endswith(SWITCH), runs_on)

    def test_hot_verify_credentialed_jobs_keep_owned_runner_on_every_attempt(self):
        found = {(f, n): (job, r) for f, n, job, r in all_jobs() if (f, n) in OWNED_CREDENTIALED_JOBS}
        self.assertEqual(set(found), OWNED_CREDENTIALED_JOBS)
        for (f, n), (job, runs_on) in sorted(found.items()):
            with self.subTest(job=f"{f}:{n}"):
                self.assertTrue(credentialed(job))
                self.assertEqual(runs_on.strip(), OWNED_ROUTE)

    def test_legacy_lane_host_jobs_keep_the_vendor_rerun_rung(self):
        found = [(f, n, r) for f, n, _, r in all_jobs() if (f, n) in LEGACY_RERUN_JOBS]
        self.assertEqual({(f, n) for f, n, _ in found}, LEGACY_RERUN_JOBS)
        for f, n, runs_on in found:
            with self.subTest(job=f"{f}:{n}"):
                self.assertTrue(runs_on.rstrip().endswith(SPILL), runs_on)

    def test_only_remaining_jobs_use_cmux_lane_host_linux(self):
        allowed = LEGACY_RERUN_JOBS | OWNED_CREDENTIALED_JOBS
        left = [(f, n) for f, n, _, r in all_jobs()
                if LABEL in r and f not in IN_FLIGHT_RETIREMENT and (f, n) not in allowed]
        self.assertEqual(left, [], f"unexpected jobs using {LABEL}: {left}")


if __name__ == "__main__":
    unittest.main()
