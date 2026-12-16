#!/usr/bin/env python3
"""Behavior tests for the XCStrings catalog structure lint."""

from __future__ import annotations

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


REPO_ROOT = Path(__file__).resolve().parent.parent
LINT_PATH = REPO_ROOT / "scripts" / "lint-xcstrings.py"


class XCStringsLintTests(unittest.TestCase):
    """Exercise catalog validation through the lint command's public interface."""

    def run_lint(self, *paths: Path) -> subprocess.CompletedProcess[str]:
        """Run the linter for explicit paths or all tracked catalogs."""
        command = [sys.executable, str(LINT_PATH)]
        for path in paths:
            command.extend(("--catalog", str(path)))
        return subprocess.run(command, cwd=REPO_ROOT, capture_output=True, text=True)

    def write_catalog(self, root: dict[str, object]) -> Path:
        """Write a catalog fixture into this test's temporary directory."""
        directory = Path(self.temp_directory.name)
        path = directory / "Localizable.xcstrings"
        path.write_text(json.dumps(root), encoding="utf-8")
        return path

    def setUp(self) -> None:
        """Create an isolated directory for catalog fixtures."""
        self.temp_directory = tempfile.TemporaryDirectory()

    def tearDown(self) -> None:
        """Remove the catalog fixtures after each test."""
        self.temp_directory.cleanup()

    def test_accepts_catalog_with_entries_inside_strings(self) -> None:
        """Accept localization entries nested under the strings object."""
        path = self.write_catalog(
            {"sourceLanguage": "en", "strings": {"example": {}}, "version": "1.0"}
        )
        result = self.run_lint(path)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_rejects_internal_component_names_in_user_facing_text(self) -> None:
        """Fail when any localization shows an internal component name such as acpmux."""
        path = self.write_catalog(
            {
                "sourceLanguage": "en",
                "strings": {
                    "notice.from": {
                        "localizations": {
                            "en": {"stringUnit": {"state": "translated", "value": "From cmux"}},
                            "de": {"stringUnit": {"state": "translated", "value": "Von ACPMux"}},
                        }
                    }
                },
                "version": "1.0",
            }
        )
        result = self.run_lint(path)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("notice.from", result.stderr)
        self.assertIn("acpmux", result.stderr)

    def test_internal_names_may_appear_in_keys_and_comments(self) -> None:
        """Keys and translator comments are not shown to users, so they may name acpmux."""
        path = self.write_catalog(
            {
                "sourceLanguage": "en",
                "strings": {
                    "agentPane.acpmuxDaemon.title": {
                        "comment": "Title for the acpmux daemon row",
                        "localizations": {
                            "en": {"stringUnit": {"state": "translated", "value": "Agent service"}}
                        },
                    }
                },
                "version": "1.0",
            }
        )
        result = self.run_lint(path)
        self.assertEqual(result.returncode, 0, result.stderr)

    def write_ios_catalog(self, locales: tuple[str, ...], *, mac_only: bool = False) -> Path:
        """Write a one-key catalog under an iOS package path with the given locales."""
        package = "CmuxThingMacUI" if mac_only else "CmuxThingUI"
        directory = Path(self.temp_directory.name) / "Packages" / "iOS" / "CmuxThing" / "Sources" / package / "Resources"
        directory.mkdir(parents=True)
        path = directory / "Localizable.xcstrings"
        unit = {"stringUnit": {"state": "translated", "value": "Today"}}
        path.write_text(
            json.dumps({"sourceLanguage": "en", "version": "1.0",
                        "strings": {"thing.today": {"localizations": {locale: unit for locale in locales}}}}),
            encoding="utf-8",
        )
        return path

    def test_rejects_an_ios_catalog_missing_a_language(self) -> None:
        """An iOS catalog with only en and ja left Chief in English on a German phone."""
        result = self.run_lint(self.write_ios_catalog(("en", "ja")))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("thing.today has no ar, de, es, fr, ko, zh-Hans, zh-Hant", result.stderr)

    def test_accepts_an_ios_catalog_with_every_language(self) -> None:
        """All nine iPhone languages pass."""
        locales = ("ar", "de", "en", "es", "fr", "ja", "ko", "zh-Hans", "zh-Hant")
        result = self.run_lint(self.write_ios_catalog(locales))
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_mac_only_ui_in_an_ios_package_is_not_held_to_ios_languages(self) -> None:
        """A package's Mac UI (`*MacUI`) is not part of the iPhone app."""
        result = self.run_lint(self.write_ios_catalog(("en", "ja"), mac_only=True))
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_rejects_catalog_without_version(self) -> None:
        """Require Xcode's catalog schema version at the top level."""
        path = self.write_catalog({"sourceLanguage": "en", "strings": {}})
        result = self.run_lint(path)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("missing top-level 'version' key with value '1.0'", result.stderr)

    def test_rejects_entries_outside_strings(self) -> None:
        """Identify misplaced root entries and explain the expected nesting."""
        path = self.write_catalog(
            {
                "sourceLanguage": "en",
                "strings": {},
                "misplaced": {"localizations": {}},
                "version": "1.0",
            }
        )
        result = self.run_lint(path)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("misplaced", result.stderr)
        self.assertIn("inside 'strings'", result.stderr)

    def test_checked_in_catalogs_have_no_misplaced_entries(self) -> None:
        """Validate every tracked catalog using the default discovery path."""
        result = self.run_lint()
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_invalid_utf8_is_reported_without_stopping_other_catalogs(self) -> None:
        """Report decoding errors and continue collecting errors from later catalogs."""
        invalid_path = Path(self.temp_directory.name) / "invalid.xcstrings"
        invalid_path.write_bytes(b"\xff")
        misplaced_path = self.write_catalog(
            {"sourceLanguage": "en", "strings": {}, "misplaced": {}, "version": "1.0"}
        )

        result = self.run_lint(invalid_path, misplaced_path)

        self.assertEqual(result.returncode, 1)
        self.assertIn(f"{invalid_path}: invalid JSON:", result.stderr)
        self.assertIn(f"{misplaced_path}: unexpected top-level key(s): misplaced", result.stderr)
        self.assertIn("XCStrings lint failed: 2 error(s)", result.stderr)
        self.assertNotIn("Traceback", result.stderr)


if __name__ == "__main__":
    unittest.main()
