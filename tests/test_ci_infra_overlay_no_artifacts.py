#!/usr/bin/env python3
"""No workflow uploads or downloads a ci-infra-* artifact (RFD 0284 overlay, no artifacts).

Why: every run of ~260 workflows uploaded ci-infra-overlay-run (~8.3 MB) and ci-infra-tests-run (~3 MB) for its own
lay steps to download, about 9.4k artifacts an hour even at one-day retention, and on 2026-12-11 the org's Actions
storage hit its quota ("Artifact storage quota has been hit. Unable to upload any new artifacts"). The overlay job now
resolves cmux's public ci-infra/stable to one commit (its `ref` output) and each lay step fetches that commit's
tarball anonymously, so the run still lays one consistent commit and stores nothing.

This guard refuses:
- an actions/upload-artifact or actions/download-artifact step whose name, pattern or path names ci-infra-*;
- a "Lay ci-stable ..." step that is not the tarball fetch (CI_INFRA_LAY / CI_INFRA_LAY_FROM in its env);
- a lay step whose job needs ci-infra-overlay directly but does not read its ref output (the run's one commit);
- ci-infra-overlay.yml without the `ref` output its callers read.
"""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci" / "_vendor"))
import yaml  # noqa: E402

WORKFLOWS = ROOT / ".github" / "workflows"
OVERLAY = "ci-infra-overlay"


def steps_of(doc: dict):
    for name, job in (doc.get("jobs") or {}).items():
        if isinstance(job, dict):
            for step in job.get("steps") or []:
                if isinstance(step, dict):
                    yield str(name), job, step


def findings(wf: str, doc: dict) -> list[str]:
    out = []
    for name, job, step in steps_of(doc):
        uses = str(step.get("uses", ""))
        if "actions/upload-artifact@" in uses or "actions/download-artifact@" in uses:
            w = step.get("with") or {}
            if any("ci-infra-" in str(w.get(k, "")) for k in ("name", "pattern")):
                out.append(f"{wf}:{name} moves a ci-infra-* artifact at step {step.get('name')!r}: fetch ci-infra/stable instead")
        if str(step.get("name", "")).startswith("Lay ci-stable "):
            env = step.get("env") or {}
            if uses or not {"CI_INFRA_LAY", "CI_INFRA_LAY_FROM", "CI_INFRA_REF"} <= set(env):
                out.append(f"{wf}:{name} lay step {step.get('name')!r} is not the ci-infra/stable tarball fetch")
                continue
            needs = job.get("needs") or []
            needs = [needs] if isinstance(needs, str) else needs
            if OVERLAY in needs and f"needs.{OVERLAY}.outputs.ref" not in str(env.get("CI_INFRA_REF")):
                out.append(f"{wf}:{name} needs {OVERLAY} but lays a ref other than its output (not the run's one commit)")
    return out


class NoCiInfraArtifacts(unittest.TestCase):
    def test_no_workflow_moves_a_ci_infra_artifact(self) -> None:
        bad = []
        for wf in sorted(WORKFLOWS.glob("*.y*ml")):
            bad += findings(wf.name, yaml.safe_load(wf.read_text(encoding="utf-8")) or {})
        self.assertEqual(bad, [], "[deterministic guard] RFD 0284 overlay stores no artifact (org storage quota):\n  "
                         + "\n  ".join(bad))

    def test_the_overlay_hands_its_callers_one_commit(self) -> None:
        doc = yaml.safe_load((WORKFLOWS / "ci-infra-overlay.yml").read_text(encoding="utf-8"))
        on = doc.get("on", doc.get(True))
        self.assertIn("ref", on["workflow_call"].get("outputs") or {})
        self.assertIn("ref", doc["jobs"]["fetch-public"].get("outputs") or {})

    def test_the_guard_sees_each_miss(self) -> None:
        lay = {"name": "Lay ci-stable scripts/ci (RFD 0284)", "run": "x",
               "env": {"CI_INFRA_LAY": "scripts/ci", "CI_INFRA_LAY_FROM": "scripts/ci",
                       "CI_INFRA_REF": "${{ needs.ci-infra-overlay.outputs.ref || 'refs/heads/ci-infra/stable' }}"}}
        good = {"jobs": {"j": {"needs": OVERLAY, "steps": [lay]}}}
        self.assertEqual(findings("w", good), [])
        up = {"uses": "actions/upload-artifact@x", "with": {"name": "ci-infra-overlay-run", "path": "p"}}
        down = {"name": "Lay ci-stable scripts/ci (RFD 0284)", "uses": "actions/download-artifact@x",
                "with": {"pattern": "ci-infra-overlay-*", "path": "scripts/ci"}}
        other_ref = dict(lay, env=dict(lay["env"], CI_INFRA_REF="refs/heads/ci-infra/stable"))
        for steps in ([up], [down], [other_ref]):
            self.assertTrue(findings("w", {"jobs": {"j": {"needs": [OVERLAY], "steps": steps}}}), steps)
        self.assertEqual(findings("w", {"jobs": {"j": {"steps": [other_ref]}}}), [])


if __name__ == "__main__":
    unittest.main()
