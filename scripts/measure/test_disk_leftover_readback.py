#!/usr/bin/env python3
"""disk-leftover-readback.sh runs under macOS /bin/bash 3.2, where `set -u` refuses an empty "${a[@]}".

2026-11-29: on cmux25, 30, 31, 32 and 33 the census exited 1 at "asides[@]: unbound variable": a home with no leftover
had an empty array. A home with nothing, and one with a leftover, must both print their lines and exit 0.
"""
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).with_name("disk-leftover-readback.sh")


class ReadbackTest(unittest.TestCase):
    def run_on(self, *homes: Path) -> subprocess.CompletedProcess:
        return subprocess.run(["/bin/bash", str(SCRIPT), *map(str, homes)], capture_output=True, text=True, timeout=60)

    def test_an_empty_home_and_a_home_with_a_leftover(self) -> None:
        with tempfile.TemporaryDirectory() as t:
            empty, full = Path(t, "empty"), Path(t, "full")
            (empty / "Library/Caches").mkdir(parents=True)
            app = full / "Library/Caches/cmux-perf-bench/rivals-copies/.glaeda-disk-deleting-claude-r1-1-2/Claude.app"
            (app / "Contents").mkdir(parents=True)
            r = self.run_on(empty, full)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn(f"home={full} aside_trees=1 ", r.stdout)
            self.assertIn("aside_app_trees=1 ", r.stdout)
            self.assertNotIn(f"home={empty} ", r.stdout)
            self.assertRegex(r.stdout, r"(?m)^host=\S+ free_gib=\S+ aside_trees=1 ")


if __name__ == "__main__":
    unittest.main()
