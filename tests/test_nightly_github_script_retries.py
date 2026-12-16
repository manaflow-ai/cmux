#!/usr/bin/env python3
"""Every actions/github-script step in nightly.yml retries a transient failure.

2026-12-15: from ~18:30Z connections from the Mac runners to some GitHub edge IPs timed out now and
then (GitHub status green). Four nightly runs failed on it, among them run 49624996439 job
152830991487, step "Decide whether a nightly build is needed": `Unhandled error: HttpError: Connect
Timeout Error`. github-script's `retries:` input wires octokit's retry plugin, which treats a network
error as a 500 and retries it (1 s, 4 s, 9 s apart); the default is 0 tries. This reads the workflow
with its anchors resolved, so a step that reuses `*a-github-script` is checked too.
"""
from __future__ import annotations

import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github" / "workflows" / "nightly.yml"
MAX_RETRIES = 5  # bounded: the plugin's wait grows as (n+1)^2 seconds, 5 tries stay under a minute


def github_script_steps(doc: dict) -> list[tuple[str, dict]]:
    found = []
    for job_id, job in (doc.get("jobs") or {}).items():
        for step in job.get("steps") or []:
            if str(step.get("uses", "")).startswith("actions/github-script@"):
                found.append((f"{job_id}: {step.get('name', '?')}", step))
    return found


def without_retries(doc: dict) -> list[str]:
    bad = []
    for label, step in github_script_steps(doc):
        retries = (step.get("with") or {}).get("retries")
        if not isinstance(retries, int) or not 1 <= retries <= MAX_RETRIES:
            bad.append(f"{label}: retries={retries!r}")
    return bad


class NightlyGithubScriptRetries(unittest.TestCase):
    def test_every_github_script_step_retries(self) -> None:
        doc = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))
        self.assertTrue(github_script_steps(doc), "no github-script step found: the test reads nothing")
        bad = without_retries(doc)
        self.assertEqual(bad, [], "a github-script step has no bounded `retries:` (1..%d) under `with:`:\n%s"
                         % (MAX_RETRIES, "\n".join(bad)))

    def test_detector_catches_a_step_without_retries(self) -> None:
        doc = yaml.safe_load(
            "jobs:\n  j:\n    steps:\n"
            "      - {name: a, uses: 'actions/github-script@abc', with: {script: x}}\n"
            "      - {name: b, uses: 'actions/github-script@abc', with: {script: x, retries: 3}}\n"
            "      - {name: c, uses: 'actions/github-script@abc', with: {script: x, retries: 99}}\n"
        )
        self.assertEqual([b.split(":")[1].strip() for b in without_retries(doc)], ["a", "c"])


if __name__ == "__main__":
    unittest.main()
