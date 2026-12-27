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
            "schemas/layout-motion/contract.json",
            "schemas/theme/slots.json",
            "schemas/settings/settings-schema.json",
            "release-notes/next/highlights/sample-highlight.md",
            "examples/setups/calm/cmux-setup.json",
            "Packages/macOS/CmuxNext/Sources/CmuxNextSettings/Localizable.xcstrings.d/settings.home.chiefZoom.xcstrings",
            "Packages/macOS/CmuxNext/Sources/CmuxNextDesign/Tunables/MetricTunables.swift",
            "Packages/macOS/CmuxNext/Sources/CmuxNextDesign/Windows/WebTheme.swift",
            "Resources/cmux-themes/cmux.theme",
            "Resources/ghostty/themes/dracula",
            "webviews/src/pages/onboarding/MakeItYoursStep.tsx",
            "webviews/src/pages/shared/pageBase.css",
            "webviews/src/pages/settings/Localizable.xcstrings",
        ]
        for rel in external_samples:
            with self.subTest(path=rel):
                k1 = self._key_for([(rel, "100644", "aaa")])
                k2 = self._key_for([(rel, "100644", "bbb")])
                self.assertNotEqual(k1, k2, f"{rel} did not move intro-walk-check step_key")

    def test_unrelated_pages_and_markdown_ignored_by_scoped_intro_walk_check(self) -> None:
        ignored_samples = [
            "webviews/docs/notes.md",
            "webviews/src/pages/settings/SettingsPage.tsx",
            "webviews/src/pages/cloud/Storefront.tsx",
            "webviews/src/diff-viewer/useRenderDiff.ts",
            "webviews/src/comments/useCommentsBootstrap.ts",
            "Resources/markdown-viewer/viewer-navigation.js",
            "web/data/model-catalog/snapshot.json",
            "web/services/upstreamError.ts",
            "clients/ts/cloud/src/generated.ts",
        ]
        for rel in ignored_samples:
            with self.subTest(path=rel):
                k1 = self._key_for([(rel, "100644", "aaa")])
                k2 = self._key_for([(rel, "100644", "bbb")])
                self.assertEqual(k1, k2, f"{rel} unexpectedly moved intro-walk-check step_key")


if __name__ == "__main__":
    unittest.main()
