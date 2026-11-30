#!/usr/bin/env python3
"""A workflow that rotates a credential and hands the new value to a person to store refuses to rotate unless that
person dispatched it and named themself as its storer.

A rotation has two halves. Setting the new value (a Stack password, a minted token) takes effect the moment it runs.
Storing it where its consumers read it is `sealed_secrets.py put` on the run's 1-day `sealed-secrets` artifact, which
needs a person with secrets write: no bot or lane can do it. On 2026-11-29 a bot dispatched cloud-capture-provision.yml
(run 46317135814), the capture account's password changed, nobody put the bundle, and every development synthetic
probe failed sign-in (HTTP 400) from 22:20Z. A bot-only refusal (cmux#69175) had landed on one branch only, and a
person dispatching without meaning to store was still open. cmuxterm-hq docs/handbook/rotation-with-no-one-to-store-it.md.

Checked, for every workflow that uploads an artifact named `sealed-secrets` (the handoff a person must store):
- it has a `storer` workflow_dispatch input;
- in each job that uploads the artifact, a step named "Refuse a rotation no person will store" runs before any step
  that makes or seals a value, reads `github.triggering_actor` and `inputs.storer`, refuses a `[bot]` actor, an empty
  storer and a storer who is not the actor, and exits non-zero;
- its condition is the bundle upload's own (it runs exactly when a bundle is made), and no step holding a secret that
  also runs with a rotation comes before it.

COPY_ONLY lists a workflow that seals values that already exist, with why: it rotates nothing, so nothing breaks if no
one stores its bundle.
"""

from __future__ import annotations

import sys
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"
STEP = "Refuse a rotation no person will store"

COPY_ONLY = {
    "cmux-vm-secrets-seal.yml": "copies the cmux VM Worker's existing environment secrets to cmux-platform; no value changes",
}


def uploads_sealed_bundle(step: dict) -> bool:
    uses = str(step.get("uses", ""))
    return uses.startswith("actions/upload-artifact") and str((step.get("with") or {}).get("name", "")) == "sealed-secrets"


def rotating_workflows():
    for path in sorted(WORKFLOWS.glob("*.y*ml")):
        doc = yaml.safe_load(path.read_text(encoding="utf-8")) or {}
        jobs = {name: job for name, job in (doc.get("jobs") or {}).items()
                if any(uploads_sealed_bundle(s) for s in job.get("steps") or [])}
        if jobs:
            yield path, doc, jobs


class RotationNamesItsStorer(unittest.TestCase):
    def test_the_scan_finds_the_known_rotations(self):
        names = {p.name for p, _, _ in rotating_workflows()}
        for name in ("cloud-capture-provision.yml", "internal-token-staging.yml", *COPY_ONLY):
            self.assertIn(name, names)

    def test_every_rotation_refuses_without_a_human_storer_first(self):
        for path, doc, jobs in rotating_workflows():
            if path.name in COPY_ONLY:
                continue
            with self.subTest(workflow=path.name):
                on = doc.get("on", doc.get(True)) or {}
                inputs = ((on.get("workflow_dispatch") or {}).get("inputs") or {}) if isinstance(on, dict) else {}
                self.assertIn("storer", inputs, f"{path.name}: add a workflow_dispatch input `storer`")
                self.assertEqual(set(on) if isinstance(on, dict) else {on}, {"workflow_dispatch"},
                                 f"{path.name}: a rotation is dispatch-only, so a person always starts it")
                for name, job in jobs.items():
                    steps = job.get("steps") or []
                    names = [s.get("name") for s in steps]
                    self.assertIn(STEP, names, f"{path.name} job {name}: add the step '{STEP}' first")
                    guard_at = names.index(STEP)
                    guard = steps[guard_at]
                    seal = next(s for s in steps if uploads_sealed_bundle(s))
                    # Every step that runs with the rotation (the bundle's condition) and holds a secret comes after
                    # the guard. Steps before it holding a secret are the other modes (grant-only, read-only), whose
                    # conditions exclude a rotation.
                    for i, s in enumerate(steps[:guard_at]):
                        if "secrets." in yaml.safe_dump(s):
                            self.assertNotEqual(s.get("if"), seal.get("if"),
                                                f"{path.name} job {name}: step {s.get('name') or i} holds a secret in the rotation before the guard")
                            self.assertIsNotNone(s.get("if"), f"{path.name} job {name}: step {s.get('name') or i} holds a secret before the guard on every run")
                    env = guard.get("env") or {}
                    self.assertIn("github.triggering_actor", str(env.get("ACTOR")))
                    self.assertIn("inputs.storer", str(env.get("STORER")))
                    run = guard.get("run", "")
                    for needle in ("*'[bot]')", '-z "$storer"', '"$storer" != "$actor"', "exit 1"):
                        self.assertIn(needle, run, f"{path.name} job {name}: the guard must refuse {needle}")
                    self.assertEqual(guard.get("if"), seal.get("if"),
                                     f"{path.name} job {name}: the guard runs exactly when the bundle is made")


if __name__ == "__main__":
    sys.exit(0 if unittest.main(exit=False).result.wasSuccessful() else 1)
