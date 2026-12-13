#!/usr/bin/env python3
"""A run has at most one ci-infra overlay artifact, so a lay step never merges two ci-stable commits.

Why: run 48732046891 (pr pipeline / linux, three attempts) had ci-infra-overlay-pr-router and
ci-infra-overlay-cmux-next-compile-preflight, built minutes apart from two ci-stable commits. Every lay step downloads
pattern ci-infra-overlay-* with merge-multiple, and download-artifact unzips the matches in parallel into one
scripts/ci: the shorter base_red_excuse.py was written over the longer one and kept its 40-byte tail
(`__main__":`, SyntaxError at line 12024). Each artifact alone parsed.

This guard refuses any upload in .github/workflows whose name starts ci-infra-overlay- or ci-infra-tests- unless it is
the fixed run-wide name (ci-infra-overlay-run, ci-infra-tests-run) with overwrite off (first upload wins; a later one
gets 409) and continue-on-error (that 409 keeps its job green).
"""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci" / "_vendor"))
import yaml  # noqa: E402

WORKFLOWS = ROOT / ".github" / "workflows"
RUN_WIDE = {"ci-infra-overlay-": "ci-infra-overlay-run", "ci-infra-tests-": "ci-infra-tests-run"}


def misses(doc: dict, wf: str) -> list[str]:
    out = []
    for jname, job in (doc.get("jobs") or {}).items():
        for step in job.get("steps") or []:
            if "actions/upload-artifact@" not in str(step.get("uses", "")):
                continue
            w = step.get("with") or {}
            name = str(w.get("name", ""))
            for prefix, fixed in RUN_WIDE.items():
                if not name.startswith(prefix):
                    continue
                if name != fixed:
                    out.append(f"{wf} {jname}: uploads {name}, not the run-wide {fixed} (two overlays race in one lay)")
                if w.get("overwrite") not in (None, False, "false"):
                    out.append(f"{wf} {jname}: uploads {name} with overwrite on (the first upload must win)")
                if step.get("continue-on-error") not in (True, "true"):
                    out.append(f"{wf} {jname}: uploads {name} without continue-on-error (a 409 would turn it red)")
    return out


class OverlayOneArtifactPerRun(unittest.TestCase):
    def test_every_overlay_upload_uses_the_run_wide_name(self) -> None:
        found = []
        for wf in sorted(WORKFLOWS.glob("*.y*ml")):
            found += misses(yaml.safe_load(wf.read_text(encoding="utf-8")) or {}, wf.name)
        self.assertEqual(found, [])

    def test_the_guard_refuses_a_per_caller_name(self) -> None:
        step = {"uses": "actions/upload-artifact@x", "continue-on-error": True,
                "with": {"name": "ci-infra-overlay-${{ inputs.name }}", "overwrite": False}}
        self.assertEqual(len(misses({"jobs": {"fetch": {"steps": [step]}}}, "w.yml")), 1)
        step["with"]["name"] = "ci-infra-overlay-run"
        self.assertEqual(misses({"jobs": {"fetch": {"steps": [step]}}}, "w.yml"), [])
        step["with"]["overwrite"] = True
        self.assertEqual(len(misses({"jobs": {"fetch": {"steps": [step]}}}, "w.yml")), 1)


if __name__ == "__main__":
    unittest.main()
