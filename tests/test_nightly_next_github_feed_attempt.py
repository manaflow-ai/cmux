"""publish-nightly-next-github downloads the feed from the attempt whose publishing job uploaded it.

Run 47336874707 attempt 3 reran only the failed tail: nightly-next-one had uploaded
nightly-next-github-47336874707-1 in attempt 1, and the tail asked for -3 ("Artifact not found").
"""
from __future__ import annotations

import importlib.util
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/nightly.yml"


def job_block(name: str) -> str:
    text = WORKFLOW.read_text()
    match = re.search(rf"^  {re.escape(name)}:\n(.*?)(?=^  [A-Za-z0-9_-]+:\n)", text, re.S | re.M)
    assert match, name
    return match.group(1)


def load_record_module():
    spec = importlib.util.spec_from_file_location("npb", ROOT / "scripts/ci/nightly_published_build.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class FeedAttempt(unittest.TestCase):
    def test_publishing_jobs_name_their_attempt(self) -> None:
        for job in ("publish-nightly", "nightly-next-one"):
            self.assertIn("      attempt: ${{ github.run_attempt }}\n", job_block(job), job)
        self.assertIn("publish_attempt: ${{ steps.record.outputs.publish_attempt }}", job_block("published-build"))

    def test_tail_downloads_the_publishing_attempt_first(self) -> None:
        self.assertIn("-${{ needs.published-build.outputs.publish_attempt || needs.published-build.outputs.source_attempt"
                      " || github.run_attempt }}", job_block("publish-nightly-next-github"))

    def test_record_carries_the_publishing_attempt(self) -> None:
        m = load_record_module()
        one = {"result": "success", "outputs": {"attempt": "1"}}
        rec = m.record({"nightly-next-one": one}, "47336874707", "3", "a" * 40)
        self.assertEqual((rec["source_attempt"], rec["publish_attempt"]), ("3", "1"))
        rec = m.record({"publish-nightly": {"result": "success", "outputs": {"attempt": "2"}}}, "1", "2", "a" * 40)
        self.assertEqual(rec["publish_attempt"], "2")
        self.assertEqual(m.record({}, "1", "1", "a" * 40)["publish_attempt"], "")
        old = {k: v for k, v in rec.items() if k != "publish_attempt"}
        self.assertTrue(m.valid(old))
        self.assertTrue(m.valid(rec))


if __name__ == "__main__":
    unittest.main()
