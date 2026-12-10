"""Scheduled workflows do not allocate a runner for a remote CI-script overlay.

The old overlay job ran before the rescue job could evaluate its own `if`, so
no-op workflow-run events still consumed a one-job runner. The checked-in
scripts/ci tree removes that extra job and artifact transfer entirely.
"""
from __future__ import annotations

import pathlib
import re
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"


def job_blocks(text: str) -> dict[str, str]:
    jobs = text.split("\njobs:\n", 1)[1]
    out: dict[str, str] = {}
    for m in re.finditer(r"^  ([A-Za-z0-9_-]+):\n((?:(?:    .*)?\n)*)", jobs, re.M):
        out[m.group(1)] = m.group(2)
    return out


def job_if(block: str) -> str | None:
    m = re.search(r"^    if: (.*)$", block, re.M)
    return m.group(1).strip() if m else None


def needs(block: str) -> list[str]:
    m = re.search(r"^    needs: (.*)$", block, re.M)
    if not m:
        return []
    v = m.group(1).strip()
    return [x.strip() for x in v.strip("[]").split(",") if x.strip()]


class OverlayGate(unittest.TestCase):
    def test_rescue_has_no_remote_overlay_job(self) -> None:
        jobs = job_blocks((WORKFLOWS / "ci-owned-pool-rescue.yml").read_text())
        self.assertNotIn("ci-infra-overlay", jobs)
        self.assertNotIn("ci-infra-overlay.yml", (WORKFLOWS / "ci-owned-pool-rescue.yml").read_text())

    def test_workflow_run_wakes_never_take_an_overlay_runner_for_a_skipped_job(self) -> None:
        bad = []
        for path in sorted(WORKFLOWS.glob("*.yml")):
            text = path.read_text()
            if "workflow_run:" not in text or "\njobs:\n" not in text:
                continue
            jobs = job_blocks(text)
            for name, block in jobs.items():
                if "uses: ./.github/workflows/ci-infra-overlay.yml" not in block or job_if(block):
                    continue
                users = [b for b in jobs.values() if name in needs(b)]
                if users and all(job_if(b) for b in users):
                    bad.append(f"{path.name}: {name}")
        self.assertEqual(bad, [], "a workflow_run wake runs its overlay even when every job needing it skips")


if __name__ == "__main__":
    unittest.main()
