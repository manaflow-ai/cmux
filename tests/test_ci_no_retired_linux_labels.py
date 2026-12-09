#!/usr/bin/env python3
"""No workflow names a retired Linux runner label (RFD 0185 vocabulary).

cmux-fleet-linux-x64 lost its runners; jobs naming it sat queued with nobody to run them. The successor is the need
label (cmux-need-m, cmux-need-s), or `${{ vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}` for an uncredentialed job.
Every non-comment line under .github/workflows and .github/actions counts (runs-on, matrix rows, choice options,
input defaults, label lists), because any of them can reach runs-on. Add a label to RETIRED when its runners go.
"""
from __future__ import annotations

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DIRS = (ROOT / ".github" / "workflows", ROOT / ".github" / "actions")
RETIRED = {
    "cmux-fleet-linux-x64": "cmux-need-m",
    "cmux-fleet-linux-x64-light": "cmux-need-s",
}
PATTERN = re.compile(r"(?<![A-Za-z0-9_-])(" + "|".join(map(re.escape, sorted(RETIRED, key=len, reverse=True))) + r")(?![A-Za-z0-9_-])")


def hits(text: str) -> list[tuple[int, str]]:
    found = []
    for n, line in enumerate(text.splitlines(), 1):
        if line.lstrip().startswith("#"):
            continue
        found += [(n, m.group(1)) for m in PATTERN.finditer(line)]
    return found


class NoRetiredLinuxLabels(unittest.TestCase):
    def test_no_workflow_names_a_retired_label(self) -> None:
        bad = []
        for d in DIRS:
            for p in sorted(d.rglob("*.y*ml")):
                for n, lab in hits(p.read_text(encoding="utf-8")):
                    bad.append(f"{p.relative_to(ROOT)}:{n} {lab} -> {RETIRED[lab]}")
        self.assertEqual(bad, [], "retired runner labels in workflows (no runner serves them)")

    def test_detector_sees_every_form(self) -> None:
        self.assertEqual(hits("    runs-on: cmux-fleet-linux-x64\n"), [(1, "cmux-fleet-linux-x64")])
        self.assertEqual(hits("    runs-on: [cmux-fleet-linux-x64, cmux-has-netem]\n")[0][1], "cmux-fleet-linux-x64")
        self.assertEqual(hits("          - cmux-fleet-linux-x64-light\n")[0][1], "cmux-fleet-linux-x64-light")
        self.assertEqual(hits("  x: fromJSON(\x27[\"cmux-fleet-linux-x64\"]\x27)\n")[0][1], "cmux-fleet-linux-x64")
        self.assertEqual(hits("    # cmux-fleet-linux-x64 was retired\n"), [])
        self.assertEqual(hits("    runs-on: cmux-need-m\n"), [])


if __name__ == "__main__":
    unittest.main()
