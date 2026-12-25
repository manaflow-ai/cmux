# SPDX-License-Identifier: MIT
import sys
import unittest
from pathlib import Path
from unittest import mock

if not __package__:  # Changed test files CI invokes this file directly.
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from cueval import platform_env as penv


class MacAppCommandTest(unittest.TestCase):
    def setUp(self):
        patcher = mock.patch.object(penv, "platform_name", return_value="macos")
        patcher.start()
        self.addCleanup(patcher.stop)

    def test_a_running_browser_gets_the_page_in_a_new_window(self):
        cmd = penv.app_command("browser", "http://127.0.0.1:8123/", already_running=True)
        self.assertEqual(cmd[:2], ["osascript", "-e"])
        self.assertIn('make new document with properties {URL:"http://127.0.0.1:8123/"}', cmd[2])
        self.assertNotIn("activate", cmd[2])

    def test_a_cold_browser_opens_in_the_back(self):
        self.assertEqual(penv.app_command("browser", "http://127.0.0.1:8123/"),
                         ["open", "-g", "-F", "-a", "Safari", "http://127.0.0.1:8123/"])

    def test_a_quote_in_the_url_stays_inside_the_script_string(self):
        cmd = penv.app_command("browser", 'http://x/?q="a"', already_running=True)
        self.assertIn('{URL:"http://x/?q=\\"a\\""}', cmd[2])

    def test_other_apps_still_use_open(self):
        self.assertEqual(penv.app_command("editor", "f.txt", already_running=True)[:4], ["open", "-g", "-F", "-n"])


if __name__ == "__main__":
    unittest.main()
