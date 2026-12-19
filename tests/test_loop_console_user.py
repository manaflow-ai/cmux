#!/usr/bin/env python3
"""scripts/cmux-next/loop.py: a slot's console_user is the account on the physical console, not the last login.

2026-12-14: warm DEV slots on Macs with hidden CI GUI users (fleet gui-ci-users' cmuxci-gui-0N, each a Screen Sharing
login on a virtual display) read no-capture, so no DEV lease could take them, though the slot's user held the physical
console. setup read `stat -f %Su /dev/console`, which names the last GUI login (a hidden CI account), and warm-slot then
judged the slot's window impossible to screenshot.
"""
import importlib.util
import os
import plistlib
import subprocess
import unittest

ROOT = os.path.realpath(os.path.join(os.path.dirname(__file__), ".."))
spec = importlib.util.spec_from_file_location("loop", os.path.join(ROOT, "scripts", "cmux-next", "loop.py"))
loop = importlib.util.module_from_spec(spec)
spec.loader.exec_module(loop)


def ioreg_root(users):
    """`ioreg -n Root -d1 -a` text with IOConsoleUsers [(name, on_console)]."""
    rows = [{"kCGSSessionUserNameKey": name, "kCGSSessionOnConsoleKey": on} for name, on in users]
    return plistlib.dumps({"IOConsoleUsers": rows}).decode()


def fake_run(ioreg_out, dev_console="cmuxci-gui-04"):
    def run(argv, check=True, **_):
        if argv[0].endswith("ioreg"):
            return subprocess.CompletedProcess(argv, 0, ioreg_out, "")
        if argv[:1] == ["stat"]:
            return subprocess.CompletedProcess(argv, 0, dev_console + "\n", "")
        return subprocess.CompletedProcess(argv, 1, "", "unexpected")
    return run


class ConsoleUser(unittest.TestCase):
    def read(self, ioreg_out, dev_console="cmuxci-gui-04"):
        self.assertTrue(hasattr(loop, "physical_console_user"),
                        "loop.py has no physical-console read: setup records /dev/console's owner, the last login")
        return loop.physical_console_user(fake_run(ioreg_out, dev_console))

    def test_the_build_user_on_the_console_beside_hidden_ci_logins(self):
        # 2026-12-14 20:55Z on a fleet mini: /dev/console cmuxci-gui-04, the physical console cmux.
        out = ioreg_root([("cmuxci-gui-01", False), ("cmuxci-gui-04", False), ("cmux", True), ("cmuxci-gui-03", False)])
        self.assertEqual(self.read(out), "cmux")

    def test_a_hidden_account_on_the_console_is_named(self):
        out = ioreg_root([("cmux", False), ("cmuxci-gui-01", True)])
        self.assertEqual(self.read(out, dev_console="cmux"), "cmuxci-gui-01")

    def test_nobody_on_the_console_reads_empty(self):
        self.assertEqual(self.read(ioreg_root([("cmux", False)]), dev_console="cmux"), "")
        self.assertEqual(self.read("", dev_console="cmux"), "")

    def test_setup_records_the_physical_console(self):
        src = open(os.path.join(ROOT, "scripts", "cmux-next", "loop.py"), encoding="utf-8").read()
        self.assertNotIn('"/dev/console"], check=False', src, "setup still reads /dev/console's owner")


if __name__ == "__main__":
    unittest.main()
