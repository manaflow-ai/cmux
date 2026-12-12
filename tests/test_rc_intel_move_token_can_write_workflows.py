"""The RC Intel dry run's ref-move token may write workflow files.

Run 48715017552 (2026-12-11) failed "Move rc-dry/intel-check" six times on both tokens with
`! [remote rejected] ... (Unable to determine if workflow can be created or updated due to timeout;
`workflows` scope may be required.)`: rc-dry/intel-check did not exist, so git push creates a branch
whose tree holds .github/workflows, and GitHub refuses that to a token without workflows: write. The
job token can never hold it; the cmux bot App can (cmux-next-remote-browser-host-publish.yml mints it).
"""
from __future__ import annotations

from pathlib import Path
import unittest

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/rc-intel-dry-run.yml"


class MoveTokenCanWriteWorkflows(unittest.TestCase):
    def test_move_token_mints_workflows_write(self) -> None:
        jobs = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))["jobs"]
        steps = [s for job in jobs.values() for s in job.get("steps", [])]
        mint = next(s for s in steps if s.get("id") == "cmux-bot-move-token")
        self.assertEqual(mint["with"].get("permission-contents"), "write")
        self.assertEqual(mint["with"].get("permission-workflows"), "write")


if __name__ == "__main__":
    unittest.main()
