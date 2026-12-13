#!/usr/bin/env python3
"""Exercise the DHAT report on a profile with empty and named stacks."""

import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


REPORT = Path(__file__).resolve().parents[1] / "scripts/measure/dhat-top.py"
MIB = 1024 * 1024


class DhatTopTest(unittest.TestCase):
    def test_groups_empty_stacks_and_preserves_named_sites(self):
        profile = {
            "ftbl": ["[root]", "0x10: cmux_tui::retain (src/main.rs:12)", "external"],
            "pps": [
                {"fs": [], "gb": 3 * MIB, "gbk": 3, "eb": 2 * MIB},
                {"fs": [], "gb": 2 * MIB, "gbk": 2, "eb": MIB},
                {"fs": [1, 2], "gb": 2 * MIB, "gbk": 2, "eb": MIB},
                {"fs": [2], "gb": MIB, "gbk": 1, "eb": MIB},
            ],
        }
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "profile.json"
            path.write_text(json.dumps(profile))
            result = subprocess.run(
                [sys.executable, str(REPORT), str(path)],
                capture_output=True,
                text=True,
            )

        self.assertEqual(result.returncode, 0, result.stderr)
        header, *sites = result.stdout.splitlines()
        self.assertTrue(
            header.endswith(f"gmax_bytes={8 * MIB} end_bytes={5 * MIB} sites=4"),
            header,
        )
        self.assertEqual(
            [" ".join(site.split()) for site in sites],
            [
                "DHAT-SITE end 3.000 MB gmax 5.000 MB 5 blocks [no stack]",
                "DHAT-SITE end 1.000 MB gmax 2.000 MB 2 blocks cmux_tui::retain",
                "DHAT-SITE end 1.000 MB gmax 1.000 MB 1 blocks external",
            ],
        )


if __name__ == "__main__":
    unittest.main()
