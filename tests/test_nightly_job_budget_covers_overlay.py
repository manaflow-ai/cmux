"""Detector: a nightly.yml job's own timeout-minutes covers its cmux-infra overlay step.

The overlay step (`- &ci-infra-scripts`, docs/ci/nightly-workflow-notes/timeout-minutes-3.md) may take its whole
3-minute bound on a slow fetch and then go on fail-soft. A job whose own budget is 3 minutes was cut by GitHub
mid-way instead, and GitHub records a timed-out job as cancelled, so the run read "cancelled" though nobody
cancelled it: pick-nightly-next-signer in runs 48514857455 and 48460581581 (overlay 09:36:52Z to 09:38:49Z, the
pick cut 20 s later), runner-preflight in run 48492388290. The pick then left nightly-next-one to its fallback signer.
Rule: every job with the overlay step has timeout-minutes >= the overlay's bound + OTHER_MIN.
"""
from __future__ import annotations

import re
from pathlib import Path

WORKFLOW = Path(__file__).resolve().parents[1] / ".github/workflows/nightly.yml"
OTHER_MIN = 3  # runner setup, the checkout and the job's own steps


def jobs(text: str):
    lines = text.split("\n")
    start = next(i for i, l in enumerate(lines) if l == "jobs:")
    job, budget, overlay = None, None, False
    for line in lines[start + 1:] + ["  end-of-jobs:"]:
        m = re.match(r"^  ([A-Za-z0-9_-]+):\s*$", line)
        if m:
            if job and overlay:
                yield job, budget
            job, budget, overlay = m.group(1), None, False
            continue
        m = re.match(r"^    timeout-minutes: (?:\$\{\{\s*)?(\d+)", line)
        if m:
            budget = int(m.group(1))
        if re.match(r"^      - \*ci-infra-scripts\s*$", line) or "- &ci-infra-scripts" in line:
            overlay = True


def overlay_bound(text: str) -> int:
    m = re.search(r"^      - &ci-infra-scripts\n(?:.*\n){0,4}?\s+timeout-minutes: (\d+)", text, re.M)
    assert m, "the &ci-infra-scripts step or its timeout-minutes is gone from nightly.yml"
    return int(m.group(1))


def test_every_overlay_job_budget_covers_the_overlay() -> None:
    text = WORKFLOW.read_text()
    need = overlay_bound(text) + OTHER_MIN
    short = [f"{job}: {budget} min" for job, budget in jobs(text) if budget is not None and budget < need]
    assert not short, f"jobs whose timeout-minutes is under {need} (overlay bound + {OTHER_MIN}): {short}"


def test_detector_sees_a_short_job() -> None:
    text = WORKFLOW.read_text().replace("  pick-nightly-next-signer:\n", "  pick-nightly-next-signer:\n    timeout-minutes: 3\n", 1)
    found = dict(jobs(text))
    assert found.get("pick-nightly-next-signer") is not None


if __name__ == "__main__":
    test_every_overlay_job_budget_covers_the_overlay()
    test_detector_sees_a_short_job()
    print("ok")
