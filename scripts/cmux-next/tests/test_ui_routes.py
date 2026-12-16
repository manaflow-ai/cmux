"""Regression tests for Settings route selection in ui_routes.py and routes.json."""

from __future__ import annotations

import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "scripts/cmux-next"))
import ui_routes  # noqa: E402


class SettingsRoutePickTest(unittest.TestCase):
    def setUp(self):
        self.table = ui_routes.load(ROOT / "cmux-tui/crates/cmux-tui/src/cli/app/ui_goto/routes.json")

    def test_web_settings_paths_pick_settings_route_never_none(self):
        entry, target, paths = ui_routes.pick_target(
            self.table,
            ["webviews/src/pages/settings/editors/SegmentedChoiceEditor.tsx", "webviews/src/pages/settings/look.css"],
        )
        self.assertIsNotNone(entry)
        self.assertEqual(entry["id"], "settings")
        self.assertEqual(target, "settings")
        self.assertEqual(len(paths), 2)

    def test_section_specific_web_settings_files_narrow_to_matching_variant(self):
        cases = [
            (["webviews/src/pages/settings/editors/VisualChoiceEditor.tsx"], "settings/appearance"),
            (["webviews/src/pages/settings/components/WorkspaceRowPreview.tsx"], "settings/sidebar"),
            (["webviews/src/pages/settings/editors/ChoiceSetEditor.tsx"], "settings/browser"),
            (["webviews/src/pages/settings/components/ThemePicker.tsx"], "settings/appearance"),
        ]
        for changed, expected in cases:
            entry, target, _ = ui_routes.pick_target(self.table, changed)
            self.assertEqual(entry["id"], "settings", changed)
            self.assertEqual(target, expected, changed)
            shown, steps, skipped = ui_routes.expand(self.table, target, debug=False)
            self.assertEqual(shown, expected)
            self.assertTrue(steps, expected)
            self.assertEqual(skipped, [], f"{expected} should work in release builds without debug-only steps")


if __name__ == "__main__":
    unittest.main()
