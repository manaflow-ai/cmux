#!/usr/bin/env python3
"""A slot's console_user is the account whose session is ON the console, not the owner of /dev/console.

A second, hidden login (a Screen Sharing session) moves `stat /dev/console` while the build user keeps the
console; the slot status then named the other account and a slot that can screenshot was kept off leases.
Run: python3 scripts/cmux-next/test_loop_on_console_user.py
"""
import importlib.util
import plistlib
import types
import unittest
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("cmux_next_loop", HERE / "loop.py")
loop = importlib.util.module_from_spec(spec)
spec.loader.exec_module(loop)


def ioreg(*sessions):
    users = [{"kCGSSessionUserNameKey": n, "kCGSSessionOnConsoleKey": on, "kCGSessionLoginDoneKey": True}
             for n, on in sessions]
    out = plistlib.dumps([{"IOConsoleUsers": users}]).decode()
    return types.SimpleNamespace(stdout=out, returncode=0)


class OnConsoleUser(unittest.TestCase):
    def read(self, done):
        with mock.patch.object(loop, "run", return_value=done):
            return loop.on_console_user()

    def test_the_build_user_keeps_the_console_under_a_later_hidden_login(self):
        self.assertEqual(self.read(ioreg(("hidden-1", False), ("cmux", True), ("hidden-2", False))), "cmux")

    def test_a_hidden_account_on_the_console_is_named(self):
        self.assertEqual(self.read(ioreg(("cmux", False), ("hidden-3", True))), "hidden-3")

    def test_the_login_window_or_an_unreadable_answer_names_nobody(self):
        self.assertEqual(self.read(ioreg(("loginwindow", True))), "")
        self.assertEqual(self.read(types.SimpleNamespace(stdout="not a plist", returncode=1)), "")
        self.assertEqual(self.read(types.SimpleNamespace(stdout="", returncode=1)), "")


if __name__ == "__main__":
    unittest.main()
