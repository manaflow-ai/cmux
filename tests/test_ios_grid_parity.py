#!/usr/bin/env python3
"""The grid parity leg's comparison (scripts/ci/ios_grid_parity.py): what counts as the phone showing the Mac's grid."""

import importlib.util
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/ci"))
SPEC = importlib.util.spec_from_file_location("ios_grid_parity", ROOT / "scripts/ci/ios_grid_parity.py")
PARITY = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(PARITY)


def grid(cols, rows, lines, fg="#d8d9da", bg="#131415"):
    return {"size": {"cols": cols, "rows": rows}, "default_fg": fg, "default_bg": bg,
            "rows": [{"row": i, "runs": runs} for i, runs in enumerate(lines)]}


RED = [{"text": "red ", "fg": "#ff0000", "bg": None, "attrs": 1}, {"text": "ok", "fg": None, "bg": None, "attrs": 0}]


class GridParityTests(unittest.TestCase):
    def test_the_same_grid_matches(self):
        mac = grid(8, 2, [RED, [{"text": "$ ", "fg": None, "bg": None, "attrs": 0}]])
        result = PARITY.compare(mac, grid(8, 2, [RED, [{"text": "$", "fg": None, "bg": None, "attrs": 0}]]))
        self.assertTrue(result["ok"], result)
        self.assertEqual(result["cells"]["compared"], 16)

    def test_a_phone_sized_rewrap_is_not_the_mac_grid(self):
        # The projection: the phone re-wraps the Mac's 72 columns at its own 45.
        result = PARITY.compare(grid(72, 38, [RED]), grid(45, 38, [RED]))
        self.assertFalse(result["size"]["ok"])
        self.assertFalse(result["ok"])

    def test_a_color_the_phone_lost_fails_the_cell(self):
        plain = [{"text": "red ", "fg": None, "bg": None, "attrs": 1}, {"text": "ok", "fg": None, "bg": None, "attrs": 0}]
        result = PARITY.compare(grid(8, 1, [RED]), grid(8, 1, [plain]))
        self.assertFalse(result["cells"]["ok"])
        self.assertEqual(result["cells"]["differing"], 4)
        self.assertIn("0,0", result["diffs"][0])

    def test_other_default_colors_fail(self):
        result = PARITY.compare(grid(8, 1, [RED]), grid(8, 1, [RED], fg="#ffffff", bg="#000000"))
        self.assertTrue(result["cells"]["ok"])
        self.assertFalse(result["defaults"]["ok"])

    def test_a_wide_glyph_spans_its_hint(self):
        cells = PARITY.runs_to_cells([{"text": "界", "fg": None, "bg": None, "attrs": 0, "width_hint": 2},
                                      {"text": "x", "fg": None, "bg": None, "attrs": 0}], 4)
        self.assertEqual([c[0] for c in cells], ["界", "", "x", " "])

    def test_theme_lines_become_phone_grid_flags(self):
        args = PARITY.theme_args(["background = #101112", "foreground = #e0e0e0", "palette = 1=#ff5555", "cursor-color ="])
        self.assertEqual(args, ["--fg", "e0e0e0", "--bg", "101112", "--palette", "1=ff5555"])

    def test_less_top_line(self):
        self.assertEqual(PARITY.top_number(["", "line 0361", "line 0362"]), 361)
        self.assertIsNone(PARITY.top_number(["$ ls"]))


if __name__ == "__main__":
    unittest.main()
