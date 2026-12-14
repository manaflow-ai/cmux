#!/usr/bin/env python3
"""The first-launch probe must select this request's process and wait for a usable Open button."""

from pathlib import Path
import unittest


SOURCE = (Path(__file__).resolve().parents[1] / "launch-premain.swift").read_text()
FIRST = SOURCE.split('case "first":', 1)[1]


class FirstLaunchProbeTest(unittest.TestCase):
    def test_process_selection_uses_process_start(self):
        self.assertIn("configuration.createsNewApplicationInstance = true", FIRST)
        self.assertIn("func isNewInstance(_ candidate: NSRunningApplication)", FIRST)
        self.assertIn("&& isNewInstance($0)", FIRST)
        self.assertNotIn("$0.launchDate.map", FIRST)

    def test_open_button_read_retries_and_press_is_recorded_only_on_success(self):
        self.assertIn('while [ "$attempt" -lt 8 ]; do', FIRST)
        self.assertIn('"timeout_ms', FIRST)
        self.assertIn('"max_depth', FIRST)
        self.assertIn('"max_elements', FIRST)
        self.assertIn('if text.split(separator: "\\n").contains(where: { $0 == "pressed" })', FIRST)


if __name__ == "__main__":
    unittest.main()
