"""Fast-checks must start for any command: the workflow has no concurrency group, at the top or on a job."""

from pathlib import Path
import unittest

import yaml


WORKFLOW = Path(__file__).resolve().parents[1] / ".github/workflows/fast-checks.yml"


class FastChecksConcurrencyTest(unittest.TestCase):
    def test_no_concurrency_group(self) -> None:
        # GitHub evaluates a concurrency group before any job exists and refuses a name of 400 characters or more.
        # #54801's group held the raw command, so every long-command dispatch failed with 0 jobs (2026-12-02, run
        # 46967501084). Expressions have no hash or substring, so no bounded name can tell two commands apart; the
        # workflow has none. Bringing coalescing back means a bounded key the dispatcher sends, and this test with it.
        workflow = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))
        self.assertNotIn("concurrency", workflow)
        for name, job in (workflow.get("jobs") or {}).items():
            with self.subTest(job=name):
                self.assertNotIn("concurrency", job or {})

    def test_workflow_remains_dispatch_only(self) -> None:
        text = WORKFLOW.read_text(encoding="utf-8")
        trigger = text.split("on:", 1)[1].split("# Same read-only", 1)[0]
        self.assertIn("workflow_dispatch:", trigger)
        self.assertNotRegex(trigger, r"(?m)^\s+(push|pull_request|schedule):")


if __name__ == "__main__":
    unittest.main()
