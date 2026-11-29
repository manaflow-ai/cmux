"""Leo, ask-fbcfe712c0: "install xcode 27.2 across everything and not bother with the old versions again and
unify labels to simplify things". The owned runner labels and Xcode app paths in .github/ and scripts/ci are on
27.2. This fails if a 26.6 label or app path comes back. A line that dates what happened (history prose such as
"2026-10-07 ... DEVELOPER_DIR=Xcode_26.6") may still name 26.6, and so may the recorded fixtures."""
from __future__ import annotations

import re
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
OLD = re.compile(r"xcode-26\.6|Xcode_26\.6")
DATED = re.compile(r"20\d\d-\d\d-\d\d")
HISTORY_BLOCKS = {
    # One comment paragraph that dates the leak it explains on the line before.
    "scripts/ci/package-test-lane.sh": ("shim that starts hung_test_watchdog.py",),
}


def offenders() -> list[str]:
    out = subprocess.run(["git", "grep", "-nE", OLD.pattern, "--", ".github", "scripts/ci", ":!**/fixtures/**"],
                         cwd=ROOT, capture_output=True, text=True, check=False).stdout
    bad = []
    for row in out.splitlines():
        path, _, rest = row.partition(":")
        _, _, text = rest.partition(":")
        if DATED.search(text) or any(mark in text for mark in HISTORY_BLOCKS.get(path, ())):
            continue
        bad.append(row[:200])
    return bad


class NoXcode266Refs(unittest.TestCase):
    def test_no_26_6_label_or_app_path_in_ci(self):
        self.assertEqual(offenders(), [], "Xcode 26.6 is back in CI; the fleet is on 27.2 (ask-fbcfe712c0)")

    def test_the_matcher_catches_labels_and_app_paths(self):
        self.assertTrue(OLD.search("glaeda-side-std-xcode-26.6"))
        self.assertTrue(OLD.search("/Applications/Xcode_26.6.app"))
        self.assertFalse(OLD.search("glaeda-side-std-xcode-27.2"))


if __name__ == "__main__":
    unittest.main()
