"""Load the Swift save measurement in isolation, before a fleet build can start."""

import subprocess
import sys
import unittest
from pathlib import Path


class UIEditToSeeTests(unittest.TestCase):
    def test_entrypoint_loads_its_dependencies_from_the_checkout(self):
        measure = Path(__file__).resolve().parents[1]
        result = subprocess.run(
            [sys.executable, "-IB", str(measure / "ui-edit-to-see.py"), "--help"],
            cwd=measure.parent.parent,
            capture_output=True,
            text=True,
            timeout=10,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("--before-rounds", result.stdout)


if __name__ == "__main__":
    unittest.main()
