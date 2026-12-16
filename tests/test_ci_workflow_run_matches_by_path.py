#!/usr/bin/env python3
"""A workflow_run job names its source workflow by path, never by workflow_run.name.

GitHub sets workflow_run.name to the source run's run-name when the source workflow has one, so
`workflow_run.name == 'cmux-tui artifacts'` never matched the RC dry run's cmux-tui build (its run-name is
'cmux-tui artifacts (RC Intel dry run)'): rc-intel-dry-run.yml's build job was skipped and nightly.yml never ran
(run 49114865697). The path is fixed by the file, so a later run-name cannot silently turn a job off.
"""
from __future__ import annotations

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github/workflows"
NAME_COMPARE = re.compile(r"workflow_run\.name\s*[!=]=")
# Existing comparisons on a source workflow that has a run-name; each needs its own owner's decision, because
# matching by path turns a job on that has not run for a long time.
KNOWN = {
    "dogfood-artifact-publish.yml": "compares 'CI', whose run-name is 'v1;sha=...'; the job has been skipped since",
}


class WorkflowRunMatchesByPathTest(unittest.TestCase):
    def test_no_workflow_compares_workflow_run_name(self) -> None:
        offenders = []
        for path in sorted(WORKFLOWS.glob("*.y*ml")):
            if path.name in KNOWN:
                continue
            for number, line in enumerate(path.read_text().splitlines(), 1):
                if NAME_COMPARE.search(line):
                    offenders.append(f"{path.name}:{number}")
        self.assertEqual(offenders, [], "compare github.event.workflow_run.path, not .name (a run-name replaces it)")

    def test_known_entries_still_compare_by_name(self) -> None:
        for name in KNOWN:
            self.assertRegex((WORKFLOWS / name).read_text(), NAME_COMPARE, f"{name} is fixed: drop it from KNOWN")

    def test_rc_dry_build_matches_cmux_tui_by_path(self) -> None:
        text = (WORKFLOWS / "rc-intel-dry-run.yml").read_text()
        self.assertIn("github.event.workflow_run.path == '.github/workflows/cmux-tui-artifacts.yml'", text)


if __name__ == "__main__":
    unittest.main()
