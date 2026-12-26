#!/usr/bin/env python3
"""Step-Results Wave 18 guards: intro-walk-check input closure & highlight re-include."""

from __future__ import annotations

import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/ci"))
import ci_steps  # noqa: E402


class StepResultsWave18Tests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.table = ci_steps.load(ROOT / "ci/steps.toml")
        cls.step = cls.table.steps["intro-walk-check"]

    def _key_for(self, extra_files: list[tuple[str, str, str]]) -> str:
        base = [
            ("ci/steps.d/intro-walk-check.toml", "100644", "1"),
            ("webviews/scripts/intro-walk.mjs", "100644", "1"),
            ("webviews/README.md", "100644", "1"),
        ]
        return ci_steps.step_key(self.step, self.table, base + extra_files, "t", None, {})

    def test_intro_walk_check_external_gallery_inputs_move_step_key(self) -> None:
        external_samples = [
            ".node-version",
            "config/vite-plus/check.ts",
            "cmux-tui/crates/acpmux/spec/acpmux-protocol.json",
            "schemas/design-scale/design-scale.json",
            "schemas/gallery/fixtures.json",
            "schemas/type-scale/type-scale.json",
            "release-notes/next/highlights/sample-highlight.md",
            "examples/gallery/gallery.json",
            "examples/looks/calm/cmux-setup.json",
            "examples/setups/calm/cmux-setup.json",
            "clients/ts/cloud/src/generated.ts",
            "Packages/macOS/CmuxNext/Sources/CmuxNextSettings/Localizable.xcstrings.d/settings.home.chiefZoom.xcstrings",
            "Packages/macOS/CmuxNext/Sources/CmuxNextDesign/Tunables/MetricTunables.swift",
            "Packages/macOS/CmuxNext/Sources/CmuxNextDesign/Windows/WebTheme.swift",
            "Packages/macOS/CmuxNext/Sources/CmuxNextPages/PageDescriptor.swift",
            "Packages/macOS/CmuxNext/Sources/CmuxNextIcons/Resources/icon-catalog.json",
            "Packages/Shared/CmuxAgentQuestion/Sources/CmuxAgentQuestion/Fixtures/answered-collapsed.json",
            "Resources/cmux-themes/cmux.theme",
            "Resources/ghostty/themes/dracula",
            "Resources/markdown-viewer/viewer-navigation.js",
            "scripts/cmux-next/build-agent-pane-web.sh",
            "web/data/model-catalog/snapshot.json",
            "web/services/upstreamError.ts",
        ]
        for rel in external_samples:
            with self.subTest(path=rel):
                k1 = self._key_for([(rel, "100644", "aaa")])
                k2 = self._key_for([(rel, "100644", "bbb")])
                self.assertNotEqual(k1, k2, f"{rel} did not move intro-walk-check step_key")

    def test_unrelated_markdown_still_ignored_by_intro_walk_check(self) -> None:
        k1 = self._key_for([("webviews/docs/notes.md", "100644", "aaa")])
        k2 = self._key_for([("webviews/docs/notes.md", "100644", "bbb")])
        self.assertEqual(k1, k2)


if __name__ == "__main__":
    unittest.main()
