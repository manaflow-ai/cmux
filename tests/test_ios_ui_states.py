#!/usr/bin/env python3
"""Tests for cmux-next-ios/scripts/ui_states.py (CMUX-2258): the real catalog parses and passes its check."""
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "cmux-next-ios" / "scripts"))
import ui_states  # noqa: E402


class UIStatesTests(unittest.TestCase):
    def test_the_catalog_parses_and_passes_its_check(self):
        text = ui_states.CATALOG.read_text()
        states = ui_states.parse(text)
        self.assertGreater(len(states), 20)
        self.assertEqual(ui_states.check(states, text), [])
        notifications = next(s for s in states if s["name"] == "settings.notifications")
        self.assertEqual(notifications["arguments"], ["-cmux-mobile-settings-page", "notifications"])

    def test_a_change_touches_the_states_under_its_paths(self):
        states = ui_states.parse(ui_states.CATALOG.read_text())
        names = {s["name"] for s in ui_states.touched(states, ["cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileFeed/FeedView.swift"])}
        self.assertIn("tab.feed", names)
        self.assertNotIn("settings.account", names)
        self.assertEqual(ui_states.touched(states, ["Packages/macOS/CmuxNext/Sources/X.swift"]), [])

    def test_a_line_out_of_form_is_a_problem(self):
        text = 'catalog: [Entry] = [\n        .init("a", ["-x"],\n              touches: ["App/"]),\n    ]'
        self.assertTrue(any("one state per line" in p for p in ui_states.check(ui_states.parse(text), text)))


if __name__ == "__main__":
    unittest.main()
