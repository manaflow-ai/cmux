#!/usr/bin/env python3
"""Every nightly.yml job that holds a Sparkle EdDSA private key signs on the trusted signer label, whole-Mac claimed.

#78425 (2026-12-09) moved generate-nightly-deltas and nightly-next-deltas, which sign deltas with the Sparkle private
key, onto the shared nightly-only Mac pool with no whole-Mac claim. The key must not reach a host other jobs share:
cmuxterm-hq docs/design/signer-service.md ("the signing keys leave every build host") takes keys off build hosts, never
onto more of them. Until its signer service ships, a keyed job runs on `glaeda-trusted-next-signing` (forks: hosted
macOS), holds the whole Mac (claim-gate) and runs scripts/ci/signing-runner-claim.sh. The keyless BinaryDelta prebuild
(build-nightly-deltas) may use the shared pool and holds no Sparkle key.
"""
from __future__ import annotations

import copy
import json
import re
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tests"))
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
from nightly_workflow_text import expand  # noqa: E402
import workflow_jobs  # noqa: E402

WORKFLOWS = ROOT / ".github" / "workflows"
WORKFLOW = WORKFLOWS / "nightly.yml"
SIGNER = "glaeda-trusted-next-signing"
SHARED = ("nightly-only", "CI_NIGHTLY_ONLY_RUNNER", "blacksmith", "cmux-need", "ubuntu", "CI_SIDE_LANE_RUNNER",
          "glaeda-std", "MACOS_RUNNER", "RUNNER_POOLS")
SPARKLE_KEY = re.compile(r"secrets\.[A-Z0-9_]*SPARKLE[A-Z0-9_]*(?:PRIVATE_KEY|_KEY)\b")
MUST_BE_KEYED = ("generate-nightly-deltas", "nightly-next-deltas")
KEYLESS = ("build-nightly-deltas",)
# auto-resume-nightly-notarization.yml generate-deltas predates #78425 and ran the key on the shared macOS pool.
# release.yml and stable-next.yml build the app in the keyed job (40-180 min); on the one signer Mac that hold would
# stall nightly signing, so they wait for the same split as auto-resume (a short keyed feed job after the build).
# Jobs OUTSIDE nightly.yml that still read a Sparkle key off the signer today. Each is a known open item (the
# signer-service design, RFD 0284 step 2), listed so a NEW one fails this test; shrink this list, never grow it.
KNOWN_OFF_SIGNER = {
    "release.yml": ("build-sign-notarize", "build-sign-notarize-blacksmith"),
    "stable-next.yml": ("sign",),
}
# The auto-resume staple jobs wait on Apple without the key; sign-recovery-feeds signs their feeds on the signer.
MUST_BE_KEYED_BY_FILE = {"auto-resume-nightly-notarization.yml": ("generate-deltas", "sign-recovery-feeds")}


def holds_sparkle_key(job: dict) -> bool:
    return bool(SPARKLE_KEY.search(json.dumps(job)))


def failures(jobs: dict) -> list[str]:
    found = []
    for name, job in jobs.items():
        if not isinstance(job, dict) or not holds_sparkle_key(job):
            continue
        runs_on = json.dumps(job.get("runs-on"))
        if SIGNER not in runs_on:
            found.append(f"{name}: holds a Sparkle private key but runs-on {runs_on} does not name {SIGNER}")
        for word in SHARED:
            if word in runs_on:
                found.append(f"{name}: holds a Sparkle private key but runs-on names shared capacity ({word})")
        steps = [s for s in job.get("steps") or [] if isinstance(s, dict)]
        if not any(s.get("id") == "claim-gate" for s in steps):
            found.append(f"{name}: holds a Sparkle private key without the whole-Mac hold (claim-gate)")
        if not any("signing-runner-claim.sh" in str(s.get("run", "")) for s in steps):
            found.append(f"{name}: holds a Sparkle private key without running signing-runner-claim.sh")
    for name in MUST_BE_KEYED:
        if name in jobs and not holds_sparkle_key(jobs[name]):
            found.append(f"{name}: no longer names its Sparkle key; update MUST_BE_KEYED with where the key went")
    for name in KEYLESS:
        if name in jobs and holds_sparkle_key(jobs[name]):
            found.append(f"{name}: the keyless delta prebuild on the shared pool now holds a Sparkle key")
    return found


def workflow_jobs_of(path: Path) -> dict:
    text = path.read_text()
    return workflow_jobs.document(expand(text) if path == WORKFLOW else text)["jobs"]


class EveryWorkflowKeepsSparkleKeyOnSigner(unittest.TestCase):
    """A job in any .github/workflows file that reads a Sparkle private key secret is held to the same rule."""

    def test_no_workflow_job_reads_the_key_off_the_signer(self) -> None:
        found = []
        for path in sorted(WORKFLOWS.glob("*.yml")):
            if "SPARKLE" not in path.read_text():
                continue
            jobs = workflow_jobs_of(path)
            known = KNOWN_OFF_SIGNER.get(path.name, ())
            found += [f"{path.name}: {why}" for why in failures({n: j for n, j in jobs.items() if n not in known})]
        self.assertEqual(found, [])

    def test_known_off_signer_list_has_no_stale_entries(self) -> None:
        for name, jobs in KNOWN_OFF_SIGNER.items():
            doc = workflow_jobs_of(WORKFLOWS / name)
            for job in jobs:
                with self.subTest(file=name, job=job):
                    self.assertTrue(holds_sparkle_key(doc.get(job, {})), "no longer holds the key: drop it from the list")

    def test_named_keyed_jobs_in_other_workflows_are_seen(self) -> None:
        for name, jobs in MUST_BE_KEYED_BY_FILE.items():
            doc = workflow_jobs_of(WORKFLOWS / name)
            for job in jobs:
                with self.subTest(file=name, job=job):
                    self.assertIn(job, doc)
                    self.assertTrue(holds_sparkle_key(doc[job]))


class SparkleKeyStaysOnSigner(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.jobs = workflow_jobs.document(expand(WORKFLOW.read_text()))["jobs"]

    def test_every_sparkle_key_job_signs_on_the_signer_whole(self) -> None:
        self.assertEqual(failures(self.jobs), [])

    def test_the_delta_jobs_are_seen(self) -> None:
        for name in MUST_BE_KEYED:
            with self.subTest(job=name):
                self.assertIn(name, self.jobs)
                self.assertTrue(holds_sparkle_key(self.jobs[name]))

    def test_a_keyed_job_on_the_shared_pool_is_named(self) -> None:
        """The #78425 shape: the nightly-only pool label and no claim."""
        jobs = copy.deepcopy(self.jobs)
        job = jobs["generate-nightly-deltas"]
        job["runs-on"] = ("${{ github.repository_owner != \x27manaflow-ai\x27 && \x27macos-26\x27 || "
                          "vars.CI_NIGHTLY_ONLY_RUNNER || \x27glaeda-nightly-only-m4pro\x27 }}")
        job["steps"] = [s for s in job["steps"] if s.get("id") != "claim-gate"
                        and "signing-runner-claim.sh" not in str(s.get("run", ""))]
        found = failures(jobs)
        self.assertTrue(any("does not name" in why for why in found), found)
        self.assertTrue(any("shared capacity" in why for why in found), found)
        self.assertTrue(any("claim-gate" in why for why in found), found)
        self.assertTrue(any("signing-runner-claim.sh" in why for why in found), found)

    def test_a_key_in_the_keyless_prebuild_is_named(self) -> None:
        jobs = copy.deepcopy(self.jobs)
        jobs["build-nightly-deltas"].setdefault("env", {})["K"] = "${{ secrets.NIGHTLY_SPARKLE_PRIVATE_KEY }}"
        self.assertTrue(any("keyless delta prebuild" in why for why in failures(jobs)))


if __name__ == "__main__":
    unittest.main()
