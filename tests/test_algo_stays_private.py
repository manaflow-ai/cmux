#!/usr/bin/env python3
"""Crates moved to the private platform repo stay out of this one (Leo, ask-4da3a5db3c: "this along side our
cmux-vmd internals of pause-resume and our algorithms absolutely must be private.")."""

from __future__ import annotations

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
MOVED = ("cmux-vm-pool",)


class AlgoStaysPrivate(unittest.TestCase):
    def test_moved_crates_are_gone(self) -> None:
        back = [c for c in MOVED if (ROOT / "cmux-tui/crates" / c).exists()]
        self.assertEqual(back, [], "these live in the private platform repo now")

    def test_no_manifest_depends_on_them(self) -> None:
        pat = re.compile(r'^\s*"?(' + "|".join(map(re.escape, MOVED)) + r')"?\s*[=.,\]]', re.M)
        hits = [
            str(p.relative_to(ROOT))
            for p in (ROOT / "cmux-tui").rglob("Cargo.toml")
            if "target" not in p.parts and pat.search(p.read_text(errors="replace"))
        ]
        self.assertEqual(hits, [])


if __name__ == "__main__":
    unittest.main()
