#!/usr/bin/env python3
"""run-bounded.py stops a command that outlives its bound (exit 124, its children too) and passes a quick command's status."""
import os, subprocess, sys, time, unittest

TOOL = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "run-bounded.py")


class RunBounded(unittest.TestCase):
    def test_passes_exit_status(self):
        self.assertEqual(subprocess.run([sys.executable, TOOL, "30", "sh", "-c", "exit 7"]).returncode, 7)

    def test_stops_a_hung_command_and_its_child(self):
        start = time.time()
        r = subprocess.run([sys.executable, TOOL, "1", "sh", "-c", "sleep 300 & wait"], capture_output=True, text=True)
        self.assertEqual(r.returncode, 124)
        self.assertLess(time.time() - start, 30)
        self.assertIn("ran past", r.stderr)


if __name__ == "__main__":
    unittest.main()
