#!/usr/bin/env python3
"""The App Store distribution configurations of the iPhone app ship without the widget extension and
without widget push (cmux-next-ios/PROTOCOL.md "Widget push", "Builds"): cmux-next-ios/project.yml and
the extension's entitlements must keep it so. Reads the checkout, builds nothing.

It is a Python test, not a Swift one, because project.yml sits outside the CmuxMobileKit package and the
fleet's compilation cache remaps a test's #filePath (/^src), so a Swift test cannot find it.
"""
from __future__ import annotations

import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent / "cmux-next-ios"
DISTRIBUTION = ["TestFlight", "TestFlightStaging", "AppStore", "Beta"]


def indent(line: str) -> int:
    return len(line) - len(line.lstrip(" "))


def block(lines: list[str], key: str, level: int, start: int = 0, end: int | None = None):
    """The lines nested under the first `key:` line at `level` in lines[start:end] (comments and
    blank lines dropped), where the key is and where its block ends; None when there is none."""
    end = len(lines) if end is None else end
    at = next((i for i in range(start, end) if indent(lines[i]) == level and lines[i].strip() == f"{key}:"), None)
    if at is None:
        return None
    out, i = [], at + 1
    while i < end:
        line = lines[i]
        stripped = line.strip()
        if stripped and not stripped.startswith("#"):
            if indent(line) <= level:
                break
            out.append(line)
        i += 1
    return out, at, i


def value(lines: list[str], key: str) -> str | None:
    for line in lines:
        stripped = line.strip()
        if stripped.startswith(key + ":"):
            return stripped[len(key) + 1:].strip().replace('"', "")
    return None


class WidgetPushBuildConfigTests(unittest.TestCase):
    def setUp(self) -> None:
        self.project = (ROOT / "project.yml").read_text(encoding="utf-8")
        self.lines = self.project.split("\n")

    def need(self, found, what: str):
        self.assertIsNotNone(found, f"no {what} in cmux-next-ios/project.yml")
        return found

    def test_distribution_configurations_strip_the_extension_and_have_no_widget_push(self) -> None:
        _, s_at, s_end = self.need(block(self.lines, "settings", 0), "settings")
        base, _, _ = self.need(block(self.lines, "base", 2, s_at, s_end), "settings.base")
        self.assertEqual(value(base, "CMUX_MOBILE_WIDGET_PUSH"), "NO", "widget push must be off by default")
        _, c_at, c_end = self.need(block(self.lines, "configs", 2, s_at, s_end), "settings.configs")
        for name in DISTRIBUTION:
            config, _, _ = self.need(block(self.lines, name, 4, c_at, c_end), f"settings.configs.{name}")
            self.assertEqual(value(config, "CMUX_MOBILE_WIDGETS"), "NO", f"{name} must strip the widget extension")
            self.assertIn(value(config, "CMUX_MOBILE_WIDGET_PUSH"), (None, "NO"), f"{name} must not turn widget push on")

    def test_the_widget_extension_gains_no_entitlement_in_distribution(self) -> None:
        _, t_at, t_end = self.need(block(self.lines, "targets", 0), "targets")
        _, x_at, x_end = self.need(block(self.lines, "CmuxMobileWidgetExtension", 2, t_at, t_end), "the widget extension target")
        _, s_at, s_end = self.need(block(self.lines, "settings", 4, x_at, x_end), "the extension's settings")
        base, _, _ = self.need(block(self.lines, "base", 6, s_at, s_end), "the extension's base settings")
        self.assertEqual(value(base, "CMUX_MOBILE_WIDGET_ENTITLEMENTS_NO"), "Widgets/AgentWidgets.entitlements")
        self.assertEqual(value(base, "CODE_SIGN_ENTITLEMENTS"), "$(CMUX_MOBILE_WIDGET_ENTITLEMENTS_$(CMUX_MOBILE_WIDGET_PUSH))")
        _, c_at, c_end = self.need(block(self.lines, "configs", 6, s_at, s_end), "the extension's configs")
        for name in DISTRIBUTION:
            config, _, _ = self.need(block(self.lines, name, 8, c_at, c_end), f"the extension's {name} config")
            self.assertEqual(value(config, "CODE_SIGNING_ALLOWED"), "NO", f"{name} must build the extension unsigned")
            for key in ("CODE_SIGN_ENTITLEMENTS", "CMUX_MOBILE_WIDGET_PUSH", "CMUX_MOBILE_WIDGET_ENTITLEMENTS_NO", "CMUX_MOBILE_WIDGETS"):
                self.assertIsNone(value(config, key), f"{name} must not set {key} on the extension")
        # What every configuration without widget push signs with.
        self.assertNotIn("aps-environment", (ROOT / "Widgets/AgentWidgets.entitlements").read_text(encoding="utf-8"))
        self.assertIn("<string>development</string>", (ROOT / "Widgets/AgentWidgets-Push.entitlements").read_text(encoding="utf-8"))

    def test_the_app_still_removes_the_extension_when_widgets_are_off(self) -> None:
        self.assertIn('[ "${CMUX_MOBILE_WIDGETS}" = NO ] || exit 0', self.project)
        self.assertIn('rm -rf "${TARGET_BUILD_DIR}/${PLUGINS_FOLDER_PATH}/CmuxMobileWidgetExtension.appex"', self.project)


if __name__ == "__main__":
    unittest.main()
