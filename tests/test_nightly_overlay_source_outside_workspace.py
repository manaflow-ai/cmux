"""NIGHTLY runs the checked-in scripts/ci tree instead of a remote overlay."""
from __future__ import annotations

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WF = ROOT / ".github/workflows/nightly.yml"

class NightlyScripts(unittest.TestCase):
    def test_remote_ci_script_overlay_is_absent(self) -> None:
        text = WF.read_text(encoding="utf-8")
        self.assertNotIn("Run cmux-infra's CI scripts at ci-stable", text)
        self.assertIsNone(re.search(r"(?m)^\s*-\s*[*&]ci-infra-scripts\s*$", text))

    def test_nightly_step_scripts_are_checked_in(self) -> None:
        text = WF.read_text(encoding="utf-8")
        called = sorted(set(re.findall(r"bash (?:\./)?scripts/ci/nightly-steps/([\w.-]+\.sh)", text)))
        missing = [name for name in called if not (ROOT / "scripts/ci/nightly-steps" / name).exists()]
        self.assertEqual(missing, [])


if __name__ == "__main__":
    unittest.main()
