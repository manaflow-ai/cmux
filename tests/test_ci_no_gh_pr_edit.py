#!/usr/bin/env python3
"""No workflow runs `gh pr edit` or `gh issue edit`.

The runners' gh reads repository.pullRequest.projectCards on an edit, which GitHub now refuses ("Projects (classic)
is being deprecated"), so every such edit fails. In risk-tier.yml each failure then ran four `gh label create` calls
and a second failing edit on every pull request event, spending the shared job-token budget NIGHTLY's
attestation needs. Labels and bodies go through REST (`gh api -X POST repos/R/issues/N/labels`, `-X PATCH .../issues/N`).
feat-cmux-next keeps the same rule in tests/test_mobile_ffi_pin.py for its scripts.
"""

from __future__ import annotations

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
EDIT = re.compile(r"(?<![#\w`])gh\s+(pr|issue)\s+edit\b")


def offenders() -> list[str]:
    found = []
    for path in sorted((ROOT / ".github" / "workflows").glob("*.y*ml")):
        for number, line in enumerate(path.read_text().splitlines(), 1):
            code = line.split(" #", 1)[0]
            if not code.lstrip().startswith("#") and EDIT.search(code):
                found.append(f"{path.relative_to(ROOT)}:{number}: {line.strip()}")
    return found


class NoGhEditTest(unittest.TestCase):
    def test_no_workflow_runs_gh_pr_or_issue_edit(self) -> None:
        self.assertEqual(offenders(), [], "use REST (gh api) for labels and bodies; gh's edit fails on Projects (classic)")

    def test_detector_sees_an_edit(self) -> None:
        self.assertTrue(EDIT.search('gh pr edit "$N" --add-label x'))
        self.assertTrue(EDIT.search("x || gh issue edit 3 --body b"))
        self.assertFalse(EDIT.search("# REST, not `gh pr edit`"))


if __name__ == "__main__":
    unittest.main()
