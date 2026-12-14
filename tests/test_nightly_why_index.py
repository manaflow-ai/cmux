#!/usr/bin/env python3
"""nightly.yml keeps one `# Why:` line per job; a step's notes go in that job's index note.

Why: on 2026-12-14 nightly.yml sat at 479,569 bytes, 431 under the 480,000-byte guard
(tests/test_ci_workflow_file_size.py), and two pull requests that each moved a step off the signer
(#81951, #83206) turned the size guard red when merged with a grown base. 458 of its comment lines were
step-level `# Why: <note>.md` pointers, 28 KB of the file. They now live in
docs/ci/nightly-workflow-notes/jobs/<job>.md, one index per job, and each job carries one line,
`  # Why: jobs/<job>.md`, above its key. This test keeps it that way: a new step-level `# Why:` line
would grow the file back toward the limit one pull request at a time.

To add a note for a step: write docs/ci/nightly-workflow-notes/<date>-<slug>.md as before and add a
`- step \`<step name>\`: [<file>](../<file>)` line to docs/ci/nightly-workflow-notes/jobs/<job>.md.
`# Why:` lines inside a `run:` script are shell comments and stay where they are.
"""
from __future__ import annotations

import re
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/nightly.yml"
JOB_NOTES = ROOT / "docs/ci/nightly-workflow-notes/jobs"

WHY = re.compile(r"^(\s*)# Why:\s*(.*?)\s*$")
JOB = re.compile(r"^  ([A-Za-z0-9_-]+):\s*$")
BLOCK_SCALAR = re.compile(r"^(\s*)(?:- )?[\w-]+:\s*(?:&[\w-]+\s+)?[|>][-+0-9]*\s*$")


def scan(text: str) -> tuple[list[str], dict[str, int]]:
    """Return (problems, {job: line of its `# Why: jobs/<job>.md`})."""
    lines = text.splitlines()
    try:
        jobs_at = next(i for i, line in enumerate(lines) if line.startswith("jobs:"))
    except StopIteration:
        return ["no `jobs:` key"], {}
    problems: list[str] = []
    pointers: dict[str, int] = {}
    scalar_indent: int | None = None
    for i in range(jobs_at + 1, len(lines)):
        line = lines[i]
        indent = len(line) - len(line.lstrip())
        if scalar_indent is not None:
            if not line.strip() or indent > scalar_indent:
                continue
            scalar_indent = None
        block = BLOCK_SCALAR.match(line)
        if block:
            scalar_indent = len(block.group(1)) + (2 if line.lstrip().startswith("- ") else 0)
            continue
        why = WHY.match(line)
        if not why:
            continue
        nxt = next((lines[j] for j in range(i + 1, len(lines)) if lines[j].strip()), "")
        job = JOB.match(nxt)
        if len(why.group(1)) == 2 and job and why.group(2) == f"jobs/{job.group(1)}.md":
            pointers[job.group(1)] = i + 1
            continue
        where = f"job `{job.group(1)}`" if job else "a step"
        problems.append(
            f".github/workflows/nightly.yml:{i + 1}: `{line.strip()}` above {where}. Put the pointer in "
            f"docs/ci/nightly-workflow-notes/jobs/<job>.md (a `- step `<name>`: <note>` line) and keep one "
            f"`  # Why: jobs/<job>.md` line above the job key, so nightly.yml stays under its 480,000-byte guard"
        )
    return problems, pointers


class NightlyWhyIndex(unittest.TestCase):
    def test_no_step_level_why_lines(self) -> None:
        problems, _ = scan(WORKFLOW.read_text(encoding="utf-8"))
        self.assertEqual(problems, [], "\n".join(problems))

    def test_every_job_pointer_has_its_index(self) -> None:
        _, pointers = scan(WORKFLOW.read_text(encoding="utf-8"))
        self.assertTrue(pointers, "nightly.yml has no `# Why: jobs/<job>.md` lines")
        missing = [f"nightly.yml:{n}: jobs/{job}.md" for job, n in pointers.items()
                   if not (JOB_NOTES / f"{job}.md").is_file()]
        self.assertEqual(missing, [], "no index note for: " + ", ".join(missing))

    def test_scan_tells_step_pointer_from_job_pointer(self) -> None:
        text = ("jobs:\n  # Why: jobs/a.md\n  a:\n    steps:\n      # Why: x.md\n      - run: |\n"
                "          # Why: a shell comment, kept\n          true\n")
        problems, pointers = scan(text)
        self.assertEqual(pointers, {"a": 2})
        self.assertEqual(len(problems), 1)
        self.assertIn(":5:", problems[0])


if __name__ == "__main__":
    sys.exit(0 if unittest.main(exit=False).result.wasSuccessful() else 1)
