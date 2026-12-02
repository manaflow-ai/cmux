"""Fast-checks must start for any command: no concurrency group embeds free text."""

from pathlib import Path
import re
import unittest


WORKFLOW = Path(__file__).resolve().parents[1] / ".github/workflows/fast-checks.yml"


class FastChecksConcurrencyTest(unittest.TestCase):
    def test_no_concurrency_group_embeds_the_command(self) -> None:
        # GitHub refuses a group name of 400 characters or more before any job exists, so a group holding the raw
        # command failed every long-command dispatch at startup with 0 jobs (2026-12-02, run 46967501084).
        text = WORKFLOW.read_text(encoding="utf-8")
        for match in re.finditer(r"(?m)^\s*concurrency:.*\n(?:^\s+group:.*\n)?", text):
            self.assertNotIn("inputs.command", match.group(0))

    def test_workflow_remains_dispatch_only(self) -> None:
        text = WORKFLOW.read_text(encoding="utf-8")
        trigger = text.split("on:", 1)[1].split("# Same read-only", 1)[0]
        self.assertIn("workflow_dispatch:", trigger)
        self.assertNotRegex(trigger, r"(?m)^\s+(push|pull_request|schedule):")


if __name__ == "__main__":
    unittest.main()
