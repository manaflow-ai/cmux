"""A whole-job cargo replay leaves timing and skipped-work evidence."""

from __future__ import annotations

import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
HELPER = ROOT / "scripts/ci/cmux-next-steps/fast-tier-cargo-record-replay.sh"


class FastTierCargoReplayTests(unittest.TestCase):
    def test_replay_receipt_counts_skipped_job_and_entries(self) -> None:
        registry = json.loads((ROOT / "scripts/cmux-next/fast-tier.json").read_text(encoding="utf-8"))
        expected_entries = sum(entry.get("kind") in {"cargo", "script"} for entry in registry["entries"])
        with tempfile.TemporaryDirectory(prefix="fast-tier-replay-") as temporary:
            temporary_path = Path(temporary)
            environment = {
                **os.environ,
                "GITHUB_WORKSPACE": str(ROOT),
                "RUNNER_TEMP": str(temporary_path),
                "GITHUB_STEP_SUMMARY": str(temporary_path / "summary.md"),
                "RUN_URL": "https://github.com/manaflow-ai/cmux/actions/runs/123",
                "REPLAY_STARTED_AT": "1000.0",
                "SHA": "a" * 40,
                "KEY": "job-pass-fast-tier-cargo-" + "b" * 40,
                "GITHUB_EVENT_NAME": "pull_request",
                "GITHUB_SHA": "c" * 40,
                "GITHUB_REF": "refs/pull/123/merge",
                "GITHUB_RUN_ID": "456",
                "GITHUB_JOB": "fast-tier-cargo",
                "RUNNER_NAME": "cmux-fleet-linux-x64",
            }
            completed = subprocess.run(["bash", str(HELPER)], cwd=ROOT, env=environment,
                                       text=True, capture_output=True, check=False)
            self.assertEqual(completed.returncode, 0, completed.stderr)
            receipt = json.loads((temporary_path / "cmux-next-fast-tier-cargo.json").read_text(encoding="utf-8"))
            self.assertEqual(receipt["replay"]["hit"], True)
            self.assertEqual(receipt["replay"]["source_run_id"], "123")
            self.assertEqual(receipt["replay"]["source_sha"], "a" * 40)
            self.assertEqual(receipt["skipped_jobs"], 1)
            self.assertEqual(receipt["skipped_job_names"], ["cmux-next fast tier (cargo)"])
            self.assertEqual(receipt["skipped_entries"], expected_entries)
            self.assertGreaterEqual(receipt["total_seconds"], 0)
            summary = (temporary_path / "summary.md").read_text(encoding="utf-8")
            self.assertIn(f"skipped 1 job and {expected_entries} cargo/script entries", summary)


if __name__ == "__main__":
    unittest.main()
