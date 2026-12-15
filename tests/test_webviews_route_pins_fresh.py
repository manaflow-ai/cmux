#!/usr/bin/env python3
"""Guard: every route pin in this cmux tree (webviews/route-pins.json) is fresh, so a pull request that edits a pinned
file's loader lines renews its pin in the same change and feat-cmux-next never holds a stale one. A stale pin turns
the route edges off for the browser tests that reach it: they then run only after merge (12-15: 21 stale pins had
turned every edge off, 0 browser tests mapped)."""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import webviews_affected as wa  # noqa: E402


class RoutePinsFresh(unittest.TestCase):
    def test_every_route_pin_is_fresh(self) -> None:
        if not (ROOT / wa.PINS_FILE).is_file():
            self.skipTest(f"no {wa.PINS_FILE} in this tree: the pins in webviews_affected.py count")
        stale = wa.stale_tree_pins(ROOT)
        self.assertEqual(stale, [], (
            f"\\n{len(stale)} route pins in {wa.PINS_FILE} are stale: the browser tests that reach them would run "
            "only after merge. Read each file's loader lines (what it reads, spawns or imports by a computed path: "
            "each may read only the gallery zone), then set its pin to the value shown, or run "
            "`python3 scripts/ci/webviews_affected.py --pins renew` with the cmux-infra copy laid over scripts/ci.\\n"
            + "\\n".join(stale)))


if __name__ == "__main__":
    unittest.main()
