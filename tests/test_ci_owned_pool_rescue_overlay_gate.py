"""The rescue workflow's overlay job takes a runner only when its rescue job runs.

ci-owned-pool-rescue.yml wakes on every cmux-next `requested` and `completed`
event; its `rescue` job's `if` skips nearly all of them. The ci-infra-overlay
job it needs ran unconditionally on a one-job cmux-need-secret runner, so each
no-op wake still took one: on 2026-12-10 07:00-08:15Z 285 rescue runs put 266
jobs in the ~750-job cmux-need-secret queue and the classic deploy guard (run
48492944145) waited 36 min. This test keeps the overlay's `if` equal to the
rescue job's, and fails for any workflow that wakes on workflow_run whose
reusable overlay job has no `if` while the job that needs it does.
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
    def test_rescue_overlay_runs_only_when_the_rescue_does(self) -> None:
        jobs = job_blocks((WORKFLOWS / "ci-owned-pool-rescue.yml").read_text())
        self.assertIn("ci-infra-overlay", jobs)
        self.assertIsNotNone(job_if(jobs["rescue"]))
        self.assertEqual(job_if(jobs["ci-infra-overlay"]), job_if(jobs["rescue"]))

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
