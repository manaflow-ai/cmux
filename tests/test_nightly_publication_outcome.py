#!/usr/bin/env python3
"""Regression coverage for nightly's final fail-closed publication witness."""

from __future__ import annotations

import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "ci" / "nightly_publication_outcome.py"
WORKFLOW = ROOT / ".github" / "workflows" / "nightly.yml"


class PublicationOutcomeTest(unittest.TestCase):
    def run_outcome(self, **values: str) -> tuple[subprocess.CompletedProcess[str], str, str]:
        with tempfile.TemporaryDirectory() as tmp:
            output = Path(tmp) / "output"
            summary = Path(tmp) / "summary"
            env = {**os.environ, "GITHUB_OUTPUT": str(output), "GITHUB_STEP_SUMMARY": str(summary), **values}
            result = subprocess.run([sys.executable, str(SCRIPT)], env=env, text=True, capture_output=True)
            return result, output.read_text() if output.exists() else "", summary.read_text() if summary.exists() else ""

    def test_normal_publish_handoff_is_explicit(self) -> None:
        result, output, summary = self.run_outcome(
            DECIDE_RESULT="success", SHOULD_BUILD="true", SHOULD_PUBLISH="true",
            BUILD_RESULT="success", SIGN_RESULT="success", VERIFY_RESULT="success",
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("outcome=deferred", output)
        self.assertIn("auto-resume-nightly-notarization.yml", summary)

    def test_duplicate_or_superseded_decision_carries_reason(self) -> None:
        reason = "Skipping this build: run 123 is already building this SHA."
        result, output, summary = self.run_outcome(
            DECIDE_RESULT="success", SHOULD_BUILD="false", SHOULD_PUBLISH="true", DECIDE_SKIP_REASON=reason,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("outcome=skipped", output)
        self.assertIn(reason, output)
        self.assertIn("Nightly publication outcome: no-op for shipping", summary)
        self.assertIn(reason, summary)

    def test_unexplained_green_skip_fails(self) -> None:
        result, output, summary = self.run_outcome(
            DECIDE_RESULT="success", SHOULD_BUILD="false", SHOULD_PUBLISH="true",
        )
        self.assertEqual(result.returncode, 1)
        self.assertIn("outcome=failed", output)
        self.assertIn("no allowed skip reason", summary)

    def test_cache_schedule_reason_overrides_eligible_flags(self) -> None:
        reason = "Scheduled cache warmup: refresh compilation caches only."
        result, output, summary = self.run_outcome(
            DECIDE_RESULT="success", SHOULD_BUILD="true", SHOULD_PUBLISH="true",
            DECIDE_SKIP_REASON=reason, BUILD_RESULT="skipped", SIGN_RESULT="skipped", VERIFY_RESULT="skipped",
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("outcome=skipped", output)
        self.assertIn(reason, summary)

    def test_publication_requires_this_attempts_publisher(self) -> None:
        for publisher_attempt in ("", "1", "2"):
            with self.subTest(publisher_attempt=publisher_attempt):
                result, output, summary = self.run_outcome(
                    DECIDE_RESULT="success", SHOULD_BUILD="true", SHOULD_PUBLISH="true",
                    BUILD_RESULT="success", SIGN_RESULT="success", VERIFY_RESULT="success",
                    PUBLISH_RESULT="success", TAG_STATUS="updated",
                    PUBLISH_ATTEMPT=publisher_attempt, GITHUB_RUN_ATTEMPT="2",
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                expected = "published" if publisher_attempt == "2" else "deferred"
                self.assertIn(f"outcome={expected}", output)
                self.assertIn(f"Nightly publication outcome: {expected}", summary)

    def test_workflow_wires_final_job_and_decide_output(self) -> None:
        workflow = WORKFLOW.read_text(encoding="utf-8")
        self.assertEqual(workflow.count("  publication-outcome:\n"), 1)
        final = workflow.split("  publication-outcome:\n", 1)[1]
        self.assertIn("    if: \"!cancelled()\"\n", final)
        self.assertIn("needs: [decide, build-nightly-app", final)
        self.assertIn("PUBLISH_ATTEMPT: ${{ needs.publish-nightly.outputs.attempt }}", final)
        self.assertGreaterEqual(workflow.count("      skip_reason:"), 2)


if __name__ == "__main__":
    unittest.main()
