#!/usr/bin/env python3
"""Run the save-to-visible benchmark's deterministic checks without a Mac."""
import subprocess
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
TEST = ROOT / "scripts/measure/tests/ui-edit-to-see.test.py"
MEASURE = ROOT / "scripts/measure/ui-edit-to-see.py"


class UIEditToSeeGuard(unittest.TestCase):
    def test_measurement_proofs(self):
        self.assertTrue(MEASURE.is_file())
        result = subprocess.run([sys.executable, "-IB", str(TEST)], cwd=ROOT,
                                capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)


if __name__ == "__main__":
    unittest.main()
