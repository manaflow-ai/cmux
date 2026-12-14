"""Webviews checks compare a failing check's output with the base's; a ratchet row the change lowers is never new.

A ratchet prints each row over its baseline with the count (`new surface bypass (3 > 0): FILE raw-button`). On a base
already over a row, a pull request that lowers it printed `(1 > 0)`, which the text comparison read as a new finding:
cmux#82104 was charged for lowering raw buttons 20 -> 1 (fast gates run 49087066190). ui-review's tally line
(`scanned N finding(s); M new; K stale baseline`) changed with every fix the same way.
Each case: a lowered or equal row compares as the base's; a raised row, a new row or a new finding is still new.
Run: python3 cmux/tests/test_fast_gate_webviews_ratchet_rows.py -v
"""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
# Imported by name, never loaded by path (tests/test_script_module_loads.py).
if str(ROOT / "scripts/ci") not in sys.path:
    sys.path.insert(0, str(ROOT / "scripts/ci"))
import fast_gate_webviews_checks as checks  # noqa: E402

BASE = (
    "new surface bypass (20 > 0): pages/settings/components/EnvironmentsSetup.tsx raw-button\n"
    "new design token violation (2 > 1): pages/files/styles.css\tradius\tborder-radius\t5px\n"
    "ui-review: scanned 77 finding(s); 31 new; 3 stale baseline\n"
)


class RatchetRows(unittest.TestCase):
    def test_a_lowered_row_is_the_bases(self):
        merge = (
            "new surface bypass (1 > 0): pages/settings/components/EnvironmentsSetup.tsx raw-button\n"
            "new design token violation (2 > 1): pages/files/styles.css\tradius\tborder-radius\t5px\n"
            "ui-review: scanned 74 finding(s); 31 new; 0 stale baseline\n"
        )
        self.assertEqual(checks.added(merge, BASE), [])

    def test_a_raised_row_is_new(self):
        merge = "new surface bypass (21 > 0): pages/settings/components/EnvironmentsSetup.tsx raw-button\n"
        self.assertEqual(checks.added(merge, BASE), [merge.strip()])

    def test_a_row_the_base_lacks_is_new(self):
        merge = "new surface bypass (1 > 0): pages/settings/components/EnvironmentsSetup.tsx title-attribute\n"
        self.assertEqual(checks.added(merge, BASE), [merge.strip()])

    def test_more_ui_review_findings_or_stale_entries_are_new(self):
        more = "ui-review: scanned 78 finding(s); 32 new; 3 stale baseline\n"
        stale = "ui-review: scanned 77 finding(s); 31 new; 4 stale baseline\n"
        self.assertEqual(checks.added(more, BASE), [more.strip()])
        self.assertEqual(checks.added(stale, BASE), [stale.strip()])

    def test_other_findings_still_count(self):
        self.assertEqual(checks.added("boom\nboom\n", "boom\n"), ["boom"])


if __name__ == "__main__":
    unittest.main()
