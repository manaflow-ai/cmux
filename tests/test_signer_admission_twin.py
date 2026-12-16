#!/usr/bin/env python3
"""Every job cmux routes to the trusted signer Macs is one glaeda's runner hook admits, checked at PR time.

Leo, 2026-11-29: "if it stops the nightly it should've stoped the merge".

The signer Macs (label glaeda-trusted-next-signing) run teamleaderleo/glaeda's runner hook, which refuses any
nightly.yml job not in its SIGNING_JOBS ("untrusted: NEXT nightly needs its exact nightly.yml signing job push or
dispatch"). cmux#63757 added nightly-next-hedge to scripts/ci/signing_runner.py and routed it to that label; glaeda's
list was never told, so every hedge was refused at "Set up runner" (cmux run 46264162060, 0 of 6 nights) and no
check failed on the merge. glaeda's own guard (test_every_cmux_signing_job_is_admitted) reads a fixture copy of
cmux's list, so it can only catch the drift after someone copies it by hand.

This test is the PR-time twin: it reads glaeda main's hook (a public repository) and fails when a cmux signing job,
or any nightly.yml job whose runs-on names the signer label, is not admitted there. Land the glaeda admission first,
then the cmux job. GLAEDA_HOOK_FILE=PATH reads a local copy instead (offline, or a glaeda branch under review).
"""
from __future__ import annotations

import ast
import os
import sys
import unittest
import urllib.request
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import signing_runner  # noqa: E402
sys.path.insert(0, str(Path(__file__).resolve().parent))
import workflow_jobs  # noqa: E402

HOOK_URL = "https://raw.githubusercontent.com/teamleaderleo/glaeda/main/scripts/glaeda-cmux-runner-hook"
SIGNER_LABEL = "glaeda-trusted-next-signing"
SIGNER_LABELS = ("glaeda-trusted-next-signing", "mac-trusted-signing")
# cmux's display-name entries whose job id differs (glaeda keys by job id).
DISPLAY_TO_ID = {("cmux-next-dev-daily.yml", "Sign cmux NEXT DEV"): "sign"}


def hook_source() -> str:
    local = os.environ.get("GLAEDA_HOOK_FILE")
    if local:
        return Path(local).read_text()
    request = urllib.request.Request(HOOK_URL, headers={"User-Agent": "cmux-ci-signer-admission"})
    for attempt in range(3):
        try:
            with urllib.request.urlopen(request, timeout=30) as response:
                return response.read().decode()
        except OSError:
            if attempt == 2:
                raise
    raise AssertionError("unreachable")


def admitted_jobs(source: str) -> set[tuple[str, str]]:
    """glaeda SIGNING_JOBS and PREBUILD_JOBS: the (workflow, job) pairs its trust rule lets onto a signer."""
    found: dict[str, set[tuple[str, str]]] = {}
    for node in ast.parse(source).body:
        if isinstance(node, ast.Assign) and len(node.targets) == 1 and isinstance(node.targets[0], ast.Name) \
                and node.targets[0].id in ("SIGNING_JOBS", "PREBUILD_JOBS"):
            found[node.targets[0].id] = set(ast.literal_eval(node.value))
    if set(found) != {"SIGNING_JOBS", "PREBUILD_JOBS"}:
        raise AssertionError(f"glaeda hook lacks a literal SIGNING_JOBS or PREBUILD_JOBS (found {sorted(found)})")
    return found["SIGNING_JOBS"] | found["PREBUILD_JOBS"]


def routed_to_signer(workflow: str) -> set[str]:
    """Job ids of a workflow whose runs-on expression names the signer label."""
    found = workflow_jobs.jobs(ROOT / ".github" / "workflows" / workflow)
    return {job for job, body in found.items()
            if any(lbl in workflow_jobs.runs_on(body) for lbl in SIGNER_LABELS)}


def missing(admitted: set[tuple[str, str]]) -> list[tuple[str, str]]:
    wanted: set[tuple[str, str]] = set()
    for workflow, jobs in signing_runner.SIGNING_JOBS.items():
        for job in jobs:
            wanted.add((workflow, DISPLAY_TO_ID.get((workflow, job), job)))
    wanted |= {("nightly.yml", job) for job in routed_to_signer("nightly.yml")}
    return sorted(wanted - admitted)


class SignerAdmissionTwin(unittest.TestCase):
    def test_every_signer_job_is_admitted_by_glaeda_main(self) -> None:
        gaps = missing(admitted_jobs(hook_source()))
        self.assertEqual(gaps, [], "glaeda's runner hook would refuse these on the signer Macs at Set up runner; "
                         "add them to teamleaderleo/glaeda scripts/glaeda-cmux-runner-hook SIGNING_JOBS and its "
                         "tests/fixtures/cmux-signing-jobs.json first (see glaeda#3287)")

    def test_the_hedge_gap_is_caught(self) -> None:
        """Replay of cmux#63757: glaeda's list without a job cmux sends to the signers fails this test.

        nightly-next-hedge itself left the signers on 2026-12-09 (scripts/ci/signing_runner.py), so the replay
        drops, one at a time, every job cmux routes there today, and each gap must fail.
        """
        admitted = admitted_jobs(hook_source())
        wanted = missing(set())
        self.assertTrue(any(workflow == "nightly.yml" for workflow, _ in wanted), wanted)
        for pair in wanted:
            self.assertIn(pair, missing(admitted - {pair}))


if __name__ == "__main__":
    unittest.main()
