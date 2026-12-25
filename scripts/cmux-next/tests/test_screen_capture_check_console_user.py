#!/usr/bin/env python3
"""screen_capture_check names the account ON the console, not the owner of /dev/console (RFD 0106, fleet-capture-is-product).

Run: python3 -I scripts/cmux-next/tests/test_screen_capture_check_console_user.py
"""
import plistlib
import subprocess
import sys
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import screen_capture_check as scc  # noqa: E402


def ioreg(*sessions):
    rows = [{"kCGSSessionUserNameKey": n, "kCGSSessionOnConsoleKey": on, "kCGSessionLoginDoneKey": True} for n, on in sessions]
    return plistlib.dumps([{"IOConsoleUsers": rows}])


class ConsoleUser(unittest.TestCase):
    def read(self, out):
        with mock.patch.object(subprocess, "run", return_value=subprocess.CompletedProcess([], 0, out, b"")):
            return scc.on_console_user()

    def test_hidden_login_does_not_take_the_console(self):
        self.assertEqual(self.read(ioreg(("cmuxci-gui-03", False), ("cmux", True))), "cmux")

    def test_login_window_is_no_user(self):
        self.assertIsNone(self.read(ioreg(("loginwindow", True))))

    def test_unreadable_is_no_user(self):
        self.assertIsNone(self.read(b"not a plist"))


if __name__ == "__main__":
    unittest.main()
