"""Keep the Windows Computer Use crate an explicit input of the Windows check."""
import json
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
MAP = ROOT / "scripts/ci/affected-jobs.json"
WORKFLOW = ".github/workflows/cmux-tui-windows-check.yml"
CRATE = "cmux-tui/crates/cmux-computer-use"


class WindowsComputerUseRoute(unittest.TestCase):
    def test_windows_check_names_computer_use(self):
        job = json.loads(MAP.read_text(encoding="utf-8"))["workflows"][WORKFLOW]["jobs"]["windows-gnu-check"]
        self.assertIn(CRATE, job["crates"], "keep Windows Computer Use in the Windows compile input set")


if __name__ == "__main__":
    unittest.main()
