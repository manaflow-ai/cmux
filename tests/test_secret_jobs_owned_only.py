#!/usr/bin/env python3
"""A job that reads a secret never runs on Blacksmith or Namespace overflow.

2026-12-10: ci-queue-why printed "cmux-need-secret: overflowing ... CI_OVERFLOW_LINUX is on (blacksmith-4vcpu-ubuntu-2404)".
The label itself is owned-only, but four jobs that hold App keys or pool tokens read vars.CI_OVERFLOW_LINUX ahead of
their owned label, so with the overflow switch on they ran on Blacksmith (cmux-machine-channel plan and
request-image-roll, cmux-next-media hand-off, nightly-speed speed). This test evaluates every job's runs-on with
CI_OVERFLOW_LINUX set to a Blacksmith label and fails when a job holding a secret, or on a cmux-need-secret label,
can select a Blacksmith label.

Namespace labels: jobs marked `ephemeral-required` on their runs-on line take nscloud on a rerun by design (a fresh
VM holding one short token); the allowlist is those, and a job that gains no such comment fails.
"""
from __future__ import annotations

import json
import re
import sys
import unittest
from pathlib import Path

import yaml

_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


def _safe_load_yaml(stream):
    return yaml.load(stream, Loader=_YAML_SAFE_LOADER)

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(Path(__file__).resolve().parent))
import runs_on_labels  # noqa: E402

OVERFLOW = ("blacksmith-4vcpu-ubuntu-2404", "blacksmith-16vcpu-ubuntu-2404", "blacksmith-32vcpu-ubuntu-2404")
VARIABLES = {name: OVERFLOW for name in ("CI_OVERFLOW_LINUX", "CI_OVERFLOW_LINUX_L", "CI_OVERFLOW_LINUX_XL")}
SECRET = re.compile(r"secrets\.(?!GITHUB_TOKEN\b)[A-Za-z0-9_]+|create-github-app-token|cmux-need-secret")
BLACKSMITH = re.compile("|".join(re.escape(v) for v in OVERFLOW))  # the overflow labels only: other secret jobs pick macOS or sized pools on purpose
NAMESPACE = re.compile(r"nscloud-")


def secret_jobs():
    for path in sorted((ROOT / ".github/workflows").glob("*.yml")):
        text = path.read_text()
        doc = _safe_load_yaml(text)
        for name, job in (doc.get("jobs") or {}).items():
            if not isinstance(job, dict) or "runs-on" not in job:
                continue
            if SECRET.search(json.dumps(job, default=str)):
                line = next((l for l in text.splitlines() if job["runs-on"] and str(job["runs-on"]) in l), "")
                yield path.name, name, job["runs-on"], "ephemeral-required" in line


def need_secret_jobs():
    for path in sorted((ROOT / ".github/workflows").glob("*.yml")):
        doc = _safe_load_yaml(path.read_text())
        for name, job in (doc.get("jobs") or {}).items():
            if isinstance(job, dict) and "cmux-need-secret" in str(job.get("runs-on", "")):
                yield path.name, name, str(job["runs-on"])


HOLD_SECRETS = {("cmux-machine-channel.yml", "plan"), ("cmux-machine-channel.yml", "request-image-roll"),
                ("cmux-next-media.yml", "hand-off"), ("nightly-speed.yml", "speed")}


class SecretJobsOwnedOnly(unittest.TestCase):
    def test_overflow_never_precedes_a_need_secret_label(self):
        """With CI_OVERFLOW_LINUX set, a runs-on that reads it before the cmux-need-secret label sends the job there."""
        bad = []
        for wf, name, runs_on in need_secret_jobs():
            at = runs_on.find("CI_OVERFLOW_LINUX")
            if at != -1 and at < runs_on.find("cmux-need-secret"):
                bad.append(f"{wf} {name}")
        self.assertEqual([], bad)

    def test_jobs_holding_app_keys_and_pool_tokens_do_not_read_overflow(self):
        seen = set()
        for wf, name, runs_on in need_secret_jobs():
            if (wf, name) in HOLD_SECRETS:
                seen.add((wf, name))
                self.assertNotIn("CI_OVERFLOW_LINUX", runs_on, f"{wf} {name}")
        hand_off = [j for j in secret_jobs() if (j[0], j[1]) in HOLD_SECRETS]
        for wf, name, runs_on, _ in hand_off:
            labels = runs_on_labels.resolve_labels(runs_on, variables=VARIABLES)
            self.assertFalse([l for l in labels if BLACKSMITH.search(str(l))], f"{wf} {name}")
        self.assertEqual(len(HOLD_SECRETS), len(hand_off))

    def test_namespace_only_for_ephemeral_required_jobs(self):
        bad = []
        for wf, name, runs_on, ephemeral in secret_jobs():
            if "cmux-need-secret" not in str(runs_on):
                continue
            labels = runs_on_labels.resolve_labels(runs_on, variables=VARIABLES)
            if any(NAMESPACE.search(str(l)) for l in labels) and not ephemeral:
                bad.append(f"{wf} {name}")
        self.assertEqual([], bad)

    def test_detector_catches_a_mutation(self):
        mutated = "${{ vars.CI_OVERFLOW_LINUX || 'cmux-need-secret' }}"
        self.assertLess(mutated.find("CI_OVERFLOW_LINUX"), mutated.find("cmux-need-secret"))
        labels = runs_on_labels.resolve_labels(mutated, variables=VARIABLES)
        self.assertTrue(any(BLACKSMITH.search(str(l)) for l in labels))


if __name__ == "__main__":
    unittest.main()
