"""Detector: the old runner routing table stays deleted (RFD 0106 removal row R3, CI v2).

Leo: "get rid of the old bad labels" and "reducing ceremony". The table's credential guard lives in
scripts/ci/hosted_light_policy.py; routes come from the label registry and the owned scaler's plan. This fails if
the script or its test is re-added, or if any tracked file under scripts/ or tests/ names the module again.
"""

from __future__ import annotations

import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
NAME = "runner_" + "routing_table"  # split so this file does not match itself


class NoRunnerRoutingTable(unittest.TestCase):
    def test_script_and_test_are_gone(self) -> None:
        for path in (f"scripts/ci/{NAME}.py", f"tests/test_{NAME}.py"):
            self.assertFalse((ROOT / path).exists(), f"{path} was re-added")

    def test_nothing_reads_it(self) -> None:
        files = subprocess.run(
            ["git", "ls-files", "scripts", "tests"], cwd=ROOT, text=True, capture_output=True, check=True
        ).stdout.split()
        readers = [
            f for f in files
            if f != "tests/test_no_" + NAME + ".py" and not f.startswith("tests/test-execution.d/") and (ROOT / f).is_file()
            and NAME in (ROOT / f).read_text(encoding="utf-8", errors="ignore")
        ]
        self.assertEqual(readers, [], "these files name the deleted routing table")


if __name__ == "__main__":
    unittest.main()
