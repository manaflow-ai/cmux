#!/usr/bin/env python3
"""A job that can overflow off our runners holds no secret; a secret-free job on the pr-control or gate label can overflow.

Leo, 2026-12-07, with the owned Linux and pr-control pools full and jobs queued for hours: "If things are in the
queue/waiting, why is it not overflowing?" The overflow switch (repository variable CI_OVERFLOW_LINUX) was on, but jobs
naming a literal cmux-gcp-* label never read it.

The CI owner's call: "ephemeral-required: untrusted input" is met by the overflow label (a fresh VM per job), so a job
that holds no secret may overflow; a job that holds one stays on our runners until its owner decides.

Two rules, one class each:

1. NO_SECRET_ON_OVERFLOW: a job whose runs-on reads CI_OVERFLOW_LINUX holds no secret. Held means any of: a
   `secrets.X` read other than GITHUB_TOKEN, `secrets: inherit`, an App token mint (actions/create-github-app-token),
   or a write-scoped token (a `write` permission, `write-all`, `id-token: write`) on the job or, when the job sets
   none, on the workflow. AWAITING_OWNER names the holders found when this landed; it only shrinks.
2. SECRET_FREE_JOBS_OVERFLOW: a job on cmux-gcp-pr-control-jit-x64 or cmux-gcp-gate-jit-x64 that holds no secret
   reads CI_OVERFLOW_LINUX, so a full pool never strands it.
"""
from __future__ import annotations

import json
import re
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"
OVERFLOW_VAR = "vars.CI_OVERFLOW_LINUX"
OVERFLOW_LABELS = ("cmux-gcp-pr-control-jit-x64", "cmux-gcp-gate-jit-x64")
SECRET_READ = re.compile(r"secrets\.(?!GITHUB_TOKEN\b)[A-Za-z_][A-Za-z0-9_]*")
APP_TOKEN_MINT = "actions/create-github-app-token"
# (workflow, job) that held a secret on an overflow runs-on when this test landed. Moving them back to an owned label
# would leave CI routing jobs (ci.yml changes, cmux-next.yml path_route) queued behind a full pool, so that is the CI
# owner's decision, not this test's. Only shrinks: a new holder fails, and a fixed one must leave this set.
AWAITING_OWNER = frozenset({
    ("ci-pr-superseded-cancel.yml", "cancel"),
    ("ci.yml", "changes"),
    ("cmux-next-ios-verify-auto.yml", "resume"),
    ("cmux-next-ios-verify-auto.yml", "requeue"),
    ("cmux-next.yml", "path_route"),
    ("ios-beta-promote.yml", "guard"),
    ("ios-beta-testflight.yml", "guard"),
    ("ios-beta-testflight.yml", "notes"),
    ("private-names.yml", "check"),
})


def _write_scoped(permissions) -> bool:
    if isinstance(permissions, str):
        return permissions == "write-all"
    if isinstance(permissions, dict):
        return any(value == "write" for value in permissions.values())
    return False


def secret_held(workflow: dict, job: dict) -> str | None:
    """Name what the job holds, or None when it holds no secret."""
    text = json.dumps(job)
    if found := SECRET_READ.search(text):
        return found.group(0)
    if job.get("secrets") == "inherit":
        return "secrets: inherit"
    if APP_TOKEN_MINT in text:
        return "an App token mint"
    permissions = job["permissions"] if "permissions" in job else workflow.get("permissions")
    if _write_scoped(permissions):
        return f"a write-scoped token ({permissions})"
    return None


def jobs() -> list[tuple[str, str, str, str | None]]:
    """(workflow, job, runs-on, what it holds) for every job with a string runs-on."""
    found = []
    for path in sorted(WORKFLOWS.glob("*.y*ml")):
        workflow = yaml.safe_load(path.read_text(encoding="utf-8")) or {}
        for name, job in (workflow.get("jobs") or {}).items():
            runs_on = job.get("runs-on") if isinstance(job, dict) else None
            if isinstance(runs_on, str):
                found.append((path.name, name, runs_on, secret_held(workflow, job)))
    return found


class OverflowHoldsNoSecretTests(unittest.TestCase):
    def test_scan_is_not_vacuous(self) -> None:
        overflowing = [job for job in jobs() if OVERFLOW_VAR in job[2]]
        self.assertGreater(len(overflowing), 10)
        self.assertTrue(any(held for *_, held in jobs()), "the secret detector finds nothing anywhere")

    def test_no_secret_on_an_overflow_runs_on(self) -> None:
        bad = [f"{wf}: {job} holds {held}" for wf, job, runs_on, held in jobs()
               if OVERFLOW_VAR in runs_on and held and (wf, job) not in AWAITING_OWNER]
        self.assertEqual(bad, [], "a job that can overflow off our runners holds a secret; keep it on its owned "
                                  "label (drop vars.CI_OVERFLOW_LINUX) or drop the secret")

    def test_the_awaiting_set_only_shrinks(self) -> None:
        still = {(wf, job) for wf, job, runs_on, held in jobs() if OVERFLOW_VAR in runs_on and held}
        self.assertEqual(sorted(AWAITING_OWNER - still), [], "these no longer hold a secret on an overflow runs-on: "
                                                             "drop them from AWAITING_OWNER")

    def test_secret_free_pr_control_and_gate_jobs_overflow(self) -> None:
        bad = [f"{wf}: {job}" for wf, job, runs_on, held in jobs()
               if held is None and any(label in runs_on for label in OVERFLOW_LABELS) and OVERFLOW_VAR not in runs_on]
        self.assertEqual(bad, [], "a secret-free job on a pr-control or gate label cannot overflow while the pool is "
                                  "full; put `vars.CI_OVERFLOW_LINUX ||` before its owned label")

    def test_detector_sees_each_kind(self) -> None:
        self.assertEqual(secret_held({}, {"env": {"K": "${{ secrets.CMUX_BOT_APP_KEY }}"}}), "secrets.CMUX_BOT_APP_KEY")
        self.assertIsNone(secret_held({}, {"env": {"T": "${{ secrets.GITHUB_TOKEN }}"}, "permissions": {"contents": "read"}}))
        self.assertEqual(secret_held({}, {"uses": "./x.yml", "secrets": "inherit"}), "secrets: inherit")
        self.assertEqual(secret_held({}, {"steps": [{"uses": "actions/create-github-app-token@abc"}]}), "an App token mint")
        self.assertIsNotNone(secret_held({"permissions": {"statuses": "write"}}, {}))
        self.assertIsNone(secret_held({"permissions": {"statuses": "write"}}, {"permissions": {"contents": "read"}}))
        self.assertIsNotNone(secret_held({}, {"permissions": "write-all"}))


if __name__ == "__main__":
    unittest.main()
