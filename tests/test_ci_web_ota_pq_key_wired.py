#!/usr/bin/env python3
"""Every workflow step given the web OTA signing key is also given its ML-DSA-87 partner.

web-ota-pointer.py signs hybrid envelopes (Ed25519 + ML-DSA-87, cmux#75207). Once the keys file names an
ML-DSA-87 partner, a signer handed only the Ed25519 key refuses: "no ML-DSA-87 key for it was given
(--pq-key or CMUX_PQ_SIGNING_KEY)". cmux#75207 wired the partner into the feat-cmux-next workflows, but a
scheduled workflow runs main's copy of its file, and main's twin of cloud-machine-rollout-step.yml kept the
old env, so its every run went red.

The rule: any env (workflow, job or step) that sets a value from secrets.CMUX_WEB_OTA_SIGNING_KEY sets
CMUX_PQ_SIGNING_KEY or CMUX_WEB_OTA_PQ_SIGNING_KEY from secrets.CMUX_WEB_OTA_PQ_SIGNING_KEY in the same or
an enclosing env.
"""

from __future__ import annotations

import re
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"

CLASSIC = "secrets.CMUX_WEB_OTA_SIGNING_KEY"
PARTNER = "secrets.CMUX_WEB_OTA_PQ_SIGNING_KEY"
PARTNER_NAMES = {"CMUX_PQ_SIGNING_KEY", "CMUX_WEB_OTA_PQ_SIGNING_KEY"}


def _env(node) -> dict:
    env = node.get("env") if isinstance(node, dict) else None
    return env if isinstance(env, dict) else {}


def _uses(env: dict, secret: str) -> bool:
    word = re.compile(re.escape(secret) + r"\b")
    return any(isinstance(v, str) and word.search(v) for v in env.values())


def _has_partner(env: dict) -> bool:
    return any(k in PARTNER_NAMES and isinstance(v, str) and PARTNER in v for k, v in env.items())


def unpaired(doc: dict, name: str) -> list[str]:
    misses = []
    top = _env(doc)
    for job_id, job in (doc.get("jobs") or {}).items():
        if not isinstance(job, dict):
            continue
        job_env = _env(job)
        scopes = [(f"{name} job {job_id}", [top, job_env])]
        for i, step in enumerate(job.get("steps") or []):
            if isinstance(step, dict):
                label = step.get("name") or step.get("id") or f"#{i}"
                scopes.append((f"{name} job {job_id} step {label!r}", [top, job_env, _env(step)]))
        for label, envs in scopes:
            if _uses(envs[-1], CLASSIC) and not any(_has_partner(e) for e in envs):
                misses.append(label)
    if _uses(top, CLASSIC) and not _has_partner(top):
        misses.append(f"{name} (workflow env)")
    return misses


class WebOtaPqKeyWiredTest(unittest.TestCase):
    def test_every_signing_env_carries_the_ml_dsa_87_partner(self):
        misses = []
        for path in sorted(WORKFLOWS.glob("*.y*ml")):
            doc = yaml.safe_load(path.read_text())
            if isinstance(doc, dict):
                misses += unpaired(doc, path.name)
        self.assertEqual(misses, [], "pass CMUX_PQ_SIGNING_KEY: ${{ secrets.CMUX_WEB_OTA_PQ_SIGNING_KEY }} "
                         "beside the web OTA signing key in: " + "; ".join(misses))

    def test_the_detector_reads_a_missing_partner(self):
        doc = {"jobs": {"step": {"steps": [{"name": "sign", "env": {
            "SIGNING_KEY": "${{ secrets.CMUX_WEB_OTA_SIGNING_KEY }}"}}]}}}
        self.assertEqual(unpaired(doc, "x.yml"), ["x.yml job step step 'sign'"])
        doc["jobs"]["step"]["steps"][0]["env"]["CMUX_PQ_SIGNING_KEY"] = "${{ secrets.CMUX_WEB_OTA_PQ_SIGNING_KEY }}"
        self.assertEqual(unpaired(doc, "x.yml"), [])

    def test_a_job_env_partner_covers_its_steps(self):
        doc = {"jobs": {"j": {"env": {"CMUX_WEB_OTA_PQ_SIGNING_KEY": "${{ secrets.CMUX_WEB_OTA_PQ_SIGNING_KEY }}"},
                              "steps": [{"name": "s", "env": {"K": "${{ secrets.CMUX_WEB_OTA_SIGNING_KEY }}"}}]}}}
        self.assertEqual(unpaired(doc, "y.yml"), [])


if __name__ == "__main__":
    unittest.main()
