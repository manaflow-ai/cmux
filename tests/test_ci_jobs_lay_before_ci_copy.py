#!/usr/bin/env python3
"""A nightly job that runs scripts/ci/apt-ensure.sh lays ci-stable's scripts/ci first (RFD 0284).

scripts/ci is cmux-infra's; cmux's tree copy is frozen and drifts behind ci-stable. nightly-pr-build.yml's helpers job
ran the tree's apt-ensure.sh, whose 80 s bound covered the whole `apt-get install`: a slow clang download let the
bound kill dpkg mid-unpack, the retry read "dpkg was interrupted", and the runner stayed broken for every later apt
job (job 151484925016, 2026-12-14, the base red "nightly rust helpers"). ci-stable's copy had already fixed that
(apt-retry.sh finishes an interrupted dpkg before every try), but the job never laid it.

This guard refuses, in the workflows below, a step that runs scripts/ci/apt-ensure.sh from the checkout with no lay of
scripts/ci earlier in its job.
"""
from __future__ import annotations

import re
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci" / "_vendor"))
import yaml  # noqa: E402

WORKFLOWS = ("nightly-pr-build.yml",)
LAY = "Lay ci-stable scripts/ci (RFD 0284)"
RUNS_TREE_COPY = re.compile(r"(?<![\w$/.-])scripts/ci/apt-ensure\.sh")


def lays_scripts_ci(step: dict) -> bool:
    uses = str(step.get("uses", ""))
    if step.get("name") != LAY and not uses.split("@")[0].endswith(".github/actions/ci-infra-lay"):
        return False
    args = step.get("with") or {}
    return isinstance(args, dict) and str(args.get("path", "")).rstrip("/").endswith("scripts/ci")


def findings(name: str, text: str) -> list[str]:
    out = []
    for job_name, job in ((yaml.safe_load(text) or {}).get("jobs") or {}).items():
        laid = False
        for step in (job or {}).get("steps") or []:
            if not isinstance(step, dict):
                continue
            if lays_scripts_ci(step):
                laid = True
                continue
            run = step.get("run")
            if isinstance(run, str) and not laid:
                body = "\n".join(line for line in run.splitlines() if not line.lstrip().startswith("#"))
                if RUNS_TREE_COPY.search(body):
                    out.append(f"{name}:{job_name} step {step.get('name')!r} runs the tree's scripts/ci/apt-ensure.sh "
                               "with no ci-stable lay before it")
    return out


class JobsLayBeforeCiCopy(unittest.TestCase):
    def test_apt_ensure_runs_ci_stables_copy(self) -> None:
        for name in WORKFLOWS:
            for finding in findings(name, (ROOT / ".github" / "workflows" / name).read_text(encoding="utf-8")):
                with self.subTest(finding=finding):
                    self.fail(f"[deterministic guard] RFD 0284: {finding}; add the ci-infra-lay step for scripts/ci first")

    def test_the_guard_sees_a_job_with_no_lay(self) -> None:
        wf = """on: push
jobs:
  helpers:
    steps:
      - uses: actions/checkout@abc
      - name: Install Linux build dependencies
        run: scripts/ci/apt-ensure.sh clang
"""
        self.assertEqual(len(findings("w.yml", wf)), 1)
        laid = wf.replace("      - name: Install", f"      - name: \"{LAY}\"\n        uses: ./.github/actions/ci-infra-lay\n"
                          "        with:\n          path: scripts/ci\n      - name: Install")
        self.assertEqual(findings("w.yml", laid), [])
        kept = wf.replace("run: scripts/ci/apt-ensure.sh", 'run: bash "$RUNNER_TEMP/apt-ensure.sh"')
        self.assertEqual(findings("w.yml", kept), [])


if __name__ == "__main__":
    unittest.main()
