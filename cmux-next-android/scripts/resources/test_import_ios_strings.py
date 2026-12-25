#!/usr/bin/env python3
"""Regression tests for the iOS-to-Android localization bridge."""

from __future__ import annotations

import json
import re
import sys
import tempfile
import unittest
from xml.etree import ElementTree
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import import_ios_strings as importer


def catalog(values: dict[str, dict[str, str]]) -> dict:
    return {"sourceLanguage": "en", "strings": {
        key: {"localizations": {locale: {"stringUnit": {"state": "translated", "value": value}}
                                for locale, value in values_by_locale.items()}}
        for key, values_by_locale in values.items()
    }}


def checkout_root() -> Path:
    for parent in Path(__file__).resolve().parents:
        if (parent / "cmux-next-ios").is_dir() and (parent / "cmux-next-android").is_dir():
            return parent
    raise RuntimeError("cmux parity checkout not found")


class ImportTests(unittest.TestCase):
    def test_unambiguous_entry_generates_every_required_locale(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "Sources" / "CmuxMobileChief" / "Resources"
            root.mkdir(parents=True)
            values = {locale: f"{locale} retry" for locale in importer.LOCALES}
            (root / "Localizable.xcstrings").write_text(json.dumps(catalog({"retry": values})))
            rows, skipped = importer.collect(root.parents[1])
            self.assertEqual(len(rows), 1)
            self.assertEqual(skipped["ambiguous"], 0)
            output = Path(tmp) / "res"
            importer.write(rows, output)
            self.assertIn("fr retry", (output / "values-fr" / "ios_strings.xml").read_text())

    def test_ambiguous_english_is_omitted(self):
        with tempfile.TemporaryDirectory() as tmp:
            source = Path(tmp) / "Sources"
            for module in ("CmuxMobileChief", "CmuxMobileSettings"):
                path = source / module / "Resources"
                path.mkdir(parents=True)
                values = {locale: "Retry" for locale in importer.LOCALES}
                (path / "Localizable.xcstrings").write_text(json.dumps(catalog({"retry": values})))
            rows, skipped = importer.collect(source)
            self.assertFalse(rows)
            self.assertEqual(skipped["ambiguous"], 2)

    def test_selected_owner_survives_new_duplicate_in_another_module(self):
        with tempfile.TemporaryDirectory() as tmp:
            source = Path(tmp) / "Sources"
            for module in ("AgentChat", "Settings"):
                path = source / ("CmuxMobile" + module) / "Resources"
                path.mkdir(parents=True)
                values = {lang: "Copy Link" if lang == "en" else module for lang in importer.LOCALES}
                key = "mobile.agentChat.menu.copyLink"
                (path / "Localizable.xcstrings").write_text(json.dumps(catalog({key: values})))
            rows, skipped = importer.collect(source)
            self.assertEqual(skipped["ambiguous"], 1)
            self.assertEqual([row["name"] for row in rows], ["ios_agentchat_mobile_agentchat_menu_copylink"])
            self.assertEqual(rows[0]["values"]["fr"], "AgentChat")

    def test_settings_keeps_diagnostics_label_when_onboarding_uses_the_same_text(self):
        with tempfile.TemporaryDirectory() as tmp:
            source = Path(tmp) / "Sources"
            for module, key in (("Settings", "mobile.diagnostics.share"), ("Onboarding", "onboarding.diagnostics.switch")):
                path = source / ("CmuxMobile" + module) / "Resources"
                path.mkdir(parents=True)
                values = {lang: "Share diagnostics" if lang == "en" else module for lang in importer.LOCALES}
                (path / "Localizable.xcstrings").write_text(json.dumps(catalog({key: values})))
            rows, skipped = importer.collect(source)
            self.assertEqual(skipped["ambiguous"], 1)
            self.assertEqual([row["name"] for row in rows], ["ios_settings_mobile_diagnostics_share"])
            self.assertEqual(rows[0]["values"]["fr"], "Settings")

    def test_share_ui_keeps_existing_android_translation_owners(self):
        owners = (
            ("Design", "recovery.retry", "Retry", "mobile.share.delivery.retry"),
            ("Model", "mobile.presence.offline", "Offline", "mobile.share.offline"),
            ("Settings", "mobile.signOut.confirm.cancel", "Cancel", "mobile.share.cancel"),
            ("Voice", "chiefLive.button.send", "Send", "mobile.share.send"),
        )
        with tempfile.TemporaryDirectory() as tmp:
            source = Path(tmp) / "Sources"
            share = {}
            for module, key, english, share_key in owners:
                path = source / ("CmuxMobile" + module) / "Resources"
                path.mkdir(parents=True)
                values = {locale: english if locale == "en" else module for locale in importer.LOCALES}
                (path / "Localizable.xcstrings").write_text(json.dumps(catalog({key: values})))
                share[share_key] = {**values, "fr": "ShareUI"}
            path = source / "CmuxMobileShareUI" / "Resources"
            path.mkdir(parents=True)
            (path / "Localizable.xcstrings").write_text(json.dumps(catalog(share)))
            rows, skipped = importer.collect(source)
            self.assertEqual(skipped["ambiguous"], 4)
            self.assertEqual({row["name"]: row["values"]["fr"] for row in rows}, {
                "ios_design_recovery_retry": "Design",
                "ios_model_mobile_presence_offline": "Model",
                "ios_settings_mobile_signout_confirm_cancel": "Settings",
                "ios_voice_chieflive_button_send": "Voice",
            })

    def test_placeholder_signatures_must_match(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "Sources" / "CmuxMobileChief" / "Resources"
            root.mkdir(parents=True)
            values = {locale: f"{locale} %d" for locale in importer.LOCALES}
            values["ja"] = "ja %s"
            (root / "Localizable.xcstrings").write_text(json.dumps(catalog({"count": values})))
            rows, skipped = importer.collect(root.parents[1])
            self.assertFalse(rows)
            self.assertEqual(skipped["missing_or_incompatible_translation"], 1)


    def test_reordered_positional_arguments_and_escaped_percent(self):
        self.assertEqual(
            importer._convert("%2$lld%% · %1$@"),
            ("%2$d%% · %1$s", ((1, "s"), (2, "d"))),
        )
        self.assertEqual(importer._convert("%@ · %lld")[1], ((1, "s"), (2, "d")))
        for bad in ("%@ %1$@", "%1$@ %1$@", "%9$s", "%0$s", "%", "%%", "%p", "%f"):
            self.assertIsNone(importer._convert(bad), bad)

    def test_aapt_escaping(self):
        value = '  I\'m "ready" & <waiting>\n\\  '
        self.assertEqual(importer._android_escape(value), '"  I\\\'m \\"ready\\" &amp; &lt;waiting&gt;\\n\\\\  "')

    def test_report_lists_existing_resource_call_sites(self):
        root = checkout_root()
        rows, skipped = importer.collect(root / "cmux-next-ios/CmuxMobileKit/Sources")
        android_root = root / "cmux-next-android/app/src/main/java"
        with tempfile.TemporaryDirectory() as directory:
            report_path = Path(directory) / "ios-strings-report.json"
            importer.write_report(report_path, rows, skipped, android_root)
            report = json.loads(report_path.read_text())
        self.assertEqual(report["generated"], len(rows))
        self.assertEqual(report["unresolved_android_resources"], [])
        # Compare the report with actual source references. Count distinct keys
        # and repeated uses separately, including several on a single line.
        expected = {}
        for path in sorted(android_root.rglob("*.kt")):
            relative = path.relative_to(android_root).as_posix()
            for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
                for name in re.findall(r"\bR\.string\.(ios_\w+)", line):
                    expected.setdefault(name, []).append({"file": relative, "line": number})
        self.assertEqual(report["android_call_sites"], expected)
        self.assertEqual(report["android_call_site_count"], sum(map(len, expected.values())))
        self.assertGreaterEqual(len(expected), 60)
        # Removing a button also removes its call site. Require repeated uses
        # while the independent scan above checks every current path and line.
        self.assertGreater(report["android_call_site_count"], len(expected))
        self.assertTrue(any(len({site["file"] for site in uses}) > 1 for uses in expected.values()))
        self.assertIn(
            "ios_chief_mobile_chief_aiconsent_title",
            report["android_call_sites"],
        )
        self.assertTrue(
            any(site["file"].endswith("ChiefThreadSheets.kt")
                for site in report["android_call_sites"]["ios_chief_mobile_chief_aiconsent_title"])
        )

    def test_build_resources_cover_compose_references(self):
        root = checkout_root()
        rows, _ = importer.collect(root / "cmux-next-ios/CmuxMobileKit/Sources")
        resources = {row["name"] for row in rows}
        source = root / "cmux-next-android/app/src/main/java/dev/cmux/android"
        references = set()
        for path in source.glob("*.kt"):
            references.update(re.findall(r"R\.string\.(ios_\w+)", path.read_text()))
        self.assertTrue(references)
        self.assertEqual(references - resources, set())
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory)
            importer.write(rows, output)
            for locale in importer.LOCALES + importer.ADDITIONAL:
                qualifier = importer.QUALIFIERS.get(locale, locale)
                folder = "values" if locale == "en" else f"values-{qualifier}"
                catalog = ElementTree.parse(output / folder / "ios_strings.xml")
                names = {node.attrib["name"] for node in catalog.findall("string")}
                if locale in importer.LOCALES:
                    self.assertEqual(names, resources)
                else:
                    self.assertTrue(names and names <= resources)


if __name__ == "__main__":
    unittest.main()
