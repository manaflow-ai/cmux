"""Nightly status keeps a direct link to the failed job for incident follow-up."""

from __future__ import annotations

import importlib.util
import sys
import unittest
from datetime import datetime, timezone
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("nightly_status", ROOT / "scripts/ci/nightly_status.py")
assert SPEC and SPEC.loader
status = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = status
SPEC.loader.exec_module(status)


class NightlyStatusTest(unittest.TestCase):
    def test_failed_job_has_a_direct_job_url(self) -> None:
        run_url = "https://github.com/manaflow-ai/cmux/actions/runs/42"
        job_url = f"{run_url}/job/420"
        published = "a" * 40
        run = {
            "id": 42,
            "status": "completed",
            "conclusion": "failure",
            "updated_at": "2026-12-10T16:00:00Z",
            "head_sha": "b" * 40,
            "html_url": run_url,
        }
        jobs = [{
            "id": 420,
            "name": "build-nightly-app",
            "conclusion": "failure",
            "started_at": "2026-12-10T15:55:00Z",
            "html_url": job_url,
            "steps": [{"name": "Build nightly app", "conclusion": "failure"}],
        }]
        responses = {
            "repos/manaflow-ai/cmux/releases/tags/nightly-next": {
                "body": f"<!-- cmux-published-sha: {published} -->",
                "assets": [{"name": "cmux-nightly-next-macos-arm64-123.dmg", "updated_at": "2026-12-10T14:00:00Z"}],
            },
            "repos/manaflow-ai/cmux/branches/feat-cmux-next": {
                "commit": {"sha": "c" * 40, "commit": {"committer": {"date": "2026-12-10T15:00:00Z"}}}
            },
            f"repos/manaflow-ai/cmux/compare/{published}...{'c' * 40}": {"ahead_by": 1},
            "repos/manaflow-ai/cmux/actions/workflows/nightly.yml/runs?branch=nightly-next&per_page=15": {
                "workflow_runs": [run]
            },
            "repos/manaflow-ai/cmux/actions/runs/42/jobs?per_page=100": {"jobs": jobs},
        }

        def gh(path: str):
            return responses[path]

        result = status.status(
            "manaflow-ai/cmux",
            gh=gh,
            text=lambda _path: "error: build failed",
            now=datetime(2026, 12, 10, 16, 30, tzinfo=timezone.utc),
        )

        self.assertEqual(result["blocker"]["job_url"], job_url)
        self.assertIn(job_url, status.render(result))


if __name__ == "__main__":
    unittest.main()
