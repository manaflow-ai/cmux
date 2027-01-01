#!/usr/bin/env python3
"""The iPhone app's age range stays on the phone (cmux-next-ios/docs/AGE-RANGE.md).

test-category: guard why=an age range in a log, a crash report or telemetry is data about a child sent off the device

One file calls Apple's Declared Age Range. That file and the gate that reads it log nothing and import nothing that
sends data off the phone, and no other Swift source names the framework.
"""
from __future__ import annotations

import json
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SOURCES = ROOT / "cmux-next-ios/CmuxMobileKit/Sources"
SYSTEM = SOURCES / "CmuxMobileShell/AgeRangeSystem.swift"
GATE = SOURCES / "CmuxMobileShell/AgeGate.swift"
STRINGS = SOURCES / "CmuxMobileOnboarding/Resources/Localizable.xcstrings"
VIEW = SOURCES / "CmuxMobileOnboarding/UnderageView.swift"
ENTITLEMENTS = ROOT / "cmux-next-ios/App"
ALLOWED_IMPORTS = {"CmuxMobileDesign", "CmuxMobileModel", "DeclaredAgeRange", "Foundation", "Observation", "SwiftUI", "UIKit"}
SENDS = re.compile(r"\b(Logger|os_log|NSLog|print|debugPrint|dump|IOSSentry|SentrySDK|ConnectivityTelemetry|"
                   r"TelemetryUplink|URLSession|UserDefaults|LaunchMarks)\b")


def code(path: Path) -> str:
    return re.sub(r"//.*", "", path.read_text())


class AgeRangeStaysOnThePhone(unittest.TestCase):
    def test_the_gate_logs_and_sends_nothing(self) -> None:
        for path in (SYSTEM, GATE, VIEW):
            text = code(path)
            imports = set(re.findall(r"^import (\w+)", text, re.M))
            self.assertLessEqual(imports, ALLOWED_IMPORTS, path.name)
            self.assertIsNone(SENDS.search(text), f"{path.name}: {SENDS.search(text)}")

    def test_one_file_calls_the_framework(self) -> None:
        named = {p for tree in ("CmuxMobileKit/Sources", "App", "NotificationService", "NotificationContent", "ShareExtension")
                 for p in (ROOT / "cmux-next-ios" / tree).rglob("*.swift")
                 if re.search(r"import DeclaredAgeRange|AgeRangeService", code(p))}
        self.assertEqual(named, {SYSTEM})

    def test_eligibility_is_asked_before_the_range(self) -> None:
        ask = code(GATE).split("private func ask()", 1)[1]
        self.assertLess(ask.index("system.isEligible()"), ask.index("system.request("))

    def test_the_closed_screen_never_says_how_to_change_the_age(self) -> None:
        """Civil Code 1798.501(d)(1)(B): no prompt to change the person's age information, in any language.

        The message is one sentence that ends after its Terms link; a path through Settings was a second one.
        """
        strings = {key: value["localizations"] for key, value in json.loads(STRINGS.read_text())["strings"].items()
                   if key.startswith("onboarding.age.")}
        self.assertIn("onboarding.age.message", strings)
        for key, languages in strings.items():
            for language, entry in languages.items():
                text = re.sub(r"\]\([^)]*\)", "]", entry["stringUnit"]["value"])
                self.assertNotIn(">", text, f"{key} {language}: a path through Settings")
                self.assertLessEqual(len(re.findall(r"[.。]", text)), 1, f"{key} {language}: more than one sentence")
        self.assertNotIn("Settings", code(VIEW))

    def test_every_distribution_build_asks_for_the_capability(self) -> None:
        for name in ("TestFlight", "TestFlight-Group", "TestFlight-Links", "TestFlight-Links-Group"):
            self.assertIn("<key>com.apple.developer.declared-age-range</key>",
                          (ENTITLEMENTS / f"CmuxMobileApp-{name}.entitlements").read_text(), name)


if __name__ == "__main__":
    unittest.main()
