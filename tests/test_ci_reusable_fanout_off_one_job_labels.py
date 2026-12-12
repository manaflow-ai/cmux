"""A reusable job that every workflow calls never waits on a one-job owned label for a pull request.

2026-12-10: cmux#78543 made 266 workflows call ci-infra-overlay.yml, and cmux#79265 put its fetch job on
`cmux-need-gate` for every caller on attempt 1. That label is a pool of one-job owned slots sized for pr router and the
land-tier status posts. Each workflow run added one ~10 s job that needed its own freshly minted runner: 1,213 gate jobs
were created in ten minutes at 08:50Z, 1,150-1,274 sat queued (oldest 34 min, 2,084 started an hour), and every pull
request's checks waited behind them. cmux#79346 moved the pull request path to the hosted gate switch; this test holds
the class: a reusable workflow with FANOUT or more callers may not name a `cmux-need-*` label in a job that runs for
a pull request. Leo: "stop queuing fucking shit that doesnt need to be queued".

hq docs/handbook/gate-label-starved-by-a-shared-installation-floor.md ("a reusable job fanned onto the gate label").
"""
from __future__ import annotations

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"
FANOUT = 20
ONE_JOB_OWNED = re.compile(r"""['"](cmux-need-[a-z0-9-]+)['"]""")


def callers() -> dict[str, int]:
    """Reusable workflow file name -> how many workflow files call it (uses: ./.github/workflows/NAME)."""
    out: dict[str, int] = {}
    for p in WORKFLOWS.glob("*.y*ml"):
        for name in set(re.findall(r"uses:\s*\./\.github/workflows/([\w.-]+\.ya?ml)", p.read_text())):
            out[name] = out.get(name, 0) + 1
    return out


def jobs(text: str) -> list[tuple[str, str]]:
    """(job id, job body) of a workflow's top-level jobs: block, read by indentation (no YAML dependency)."""
    m = re.search(r"^jobs:\s*$", text, re.M)
    if not m:
        return []
    body = text[m.end():]
    parts = re.split(r"^  ([A-Za-z0-9_-]+):\s*$", body, flags=re.M)
    return [(parts[i], parts[i + 1]) for i in range(1, len(parts) - 1, 2)]


def runs_for_pull_request(job: str) -> bool:
    """False only when the job's if: plainly excludes pull_request events."""
    m = re.search(r"^    if:\s*(.+)$", job, re.M)
    cond = m.group(1) if m else ""
    return not re.search(r"github\.event_name\s*!=\s*'pull_request'", cond)


def offenders(counts: dict[str, int]) -> list[str]:
    bad = []
    for name, n in sorted(counts.items()):
        p = WORKFLOWS / name
        if n < FANOUT or not p.is_file():
            continue
        for job_id, job in jobs(p.read_text()):
            m = re.search(r"^    runs-on:\s*(.+)$", job, re.M)
            if not m or not runs_for_pull_request(job):
                continue
            labels = ONE_JOB_OWNED.findall(m.group(1))
            if labels:
                bad.append(f"{name} job {job_id} ({n} callers) names {', '.join(sorted(set(labels)))} for pull requests")
    return bad


class ReusableFanoutOffOneJobLabels(unittest.TestCase):
    def test_no_widely_called_job_waits_on_a_one_job_label_for_a_pull_request(self):
        counts = callers()
        self.assertGreaterEqual(counts.get("ci-infra-overlay.yml", 0), 0)
        self.assertEqual(offenders(counts), [])

    def test_the_detector_finds_the_2026_12_10_shape(self):
        job = ("    name: fetch\n    runs-on: ${{ github.run_attempt == 1 && 'cmux-need-gate' || 'cmux-linux' }}\n"
               "    steps: []\n")
        text = "on:\n  workflow_call:\njobs:\n  fetch:\n" + job
        (_, body), = jobs(text)
        self.assertTrue(runs_for_pull_request(body))
        self.assertEqual(ONE_JOB_OWNED.findall(re.search(r"runs-on:\s*(.+)", body).group(1)), ["cmux-need-gate"])
        guarded = "    if: ${{ github.event_name != 'pull_request' }}\n" + job
        self.assertFalse(runs_for_pull_request(guarded))


if __name__ == "__main__":
    unittest.main()
