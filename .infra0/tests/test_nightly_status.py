"""Nightly status keeps a direct link to the failed job for incident follow-up."""

from __future__ import annotations

import importlib.util
import json
import shutil
import subprocess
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
    # Historical incident cmux#78996: three distinct failures were reported as other.
    # Keep the same fixture matrix for the Python watchdog and JS issue reporter.
    CAUSE_CASES = [
        ("nightly-next-one", "Claim the whole Mac for signing", "Set output 'refused'", "gate-infra"),
        ("resolve-nightly-cmux-tui-client", "Run cmux-infra's CI scripts at ci-stable (vars.CI_INFRA_PIN freezes it)", "error: RPC failed; curl 28 Operation too slow. Less than 1 bytes/sec transferred the last 60 seconds", "infra"),
        ("nightly webview checks", "Webview checks on the build commit", "##[error]typecheck fails on this commit", "product"),
        ("nightly-next-one", "Claim the whole Mac for signing", "fatal: unexpected error", "other"),
        ("resolve-nightly-cmux-tui-client", "Prepare a component", "error: RPC failed; curl 28 Operation too slow", "other"),
        ("nightly webview checks", "Webview checks on the build commit", "error: unrelated failure", "other"),
        ("nightly webview checks", "Webview checks on the build commit", "##[error]typecheck fails on this commit\nerror: No space left on device", "infra"),
        ("nightly-next-one", "Claim the whole Mac for signing", "Set output 'refused'\nstale-in-pin", "pin-drift"),
    ]

    def test_incident_cause_replay(self) -> None:
        for job, step, message, expected in self.CAUSE_CASES:
            with self.subTest(job=job, step=step, message=message):
                log = "\n".join("x" * 29 + line for line in message.splitlines())
                self.assertEqual(status.classify(job, step, "\n".join(status.error_lines(log))), expected)

    @unittest.skipUnless(shutil.which("node"), "needs node")
    def test_issue_reporter_agrees_on_incident_causes(self) -> None:
        module = ROOT / "scripts/ci/nightly-steps/nightly-cause.cjs"
        run = subprocess.run(
            ["node", "-e",
             "const { classify, errorLines } = require(process.argv[1]);"
             "const cases = JSON.parse(process.argv[2]);"
             "console.log(JSON.stringify(cases.map(([job, step, log]) => "
             "classify(job, step, errorLines(log).join('\\n')))));",
             str(module), json.dumps([
                 [job, step, "\n".join("x" * 29 + line for line in message.splitlines())]
                 for job, step, message, _ in self.CAUSE_CASES
             ])],
            capture_output=True, text=True, timeout=15,
        )
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(json.loads(run.stdout), [case[3] for case in self.CAUSE_CASES])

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
