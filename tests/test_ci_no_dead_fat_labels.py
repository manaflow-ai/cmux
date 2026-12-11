"""cmux-tui-artifacts.yml must not route its linux_fat_runner to the dead cmux-owned-build-x64 labels.

Nothing carries them, so a fat leg queued on one waits forever. cmux-need-build-highmem is minted per queued job.
"""
import re
import unittest
from pathlib import Path

WORKFLOW = Path(__file__).resolve().parents[1] / ".github" / "workflows" / "cmux-tui-artifacts.yml"
DEAD = re.compile(r"cmux-owned-build-x64(?:-\d+vcpu)?")


class DeadFatLabels(unittest.TestCase):
    def test_fat_runner_lines_use_no_dead_label(self):
        lines = [l for l in WORKFLOW.read_text().splitlines() if "linux_fat_runner:" in l]
        self.assertTrue(lines)
        for line in lines:
            self.assertIsNone(DEAD.search(line), line)
            self.assertIn("cmux-need-build-highmem", line)

    def test_no_dead_label_anywhere(self):
        self.assertIsNone(DEAD.search(WORKFLOW.read_text()))


if __name__ == "__main__":
    unittest.main()
