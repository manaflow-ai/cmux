#!/usr/bin/env python3
"""fresh_home_launch_smoke.self_responsible: the app is launched as its own macOS responsible process, in place.

A runner's job tree is attributed to the launcher it runs under; a plain spawn handed the app that attribution and,
on a Mac whose policy state for the launcher went stale, NSApplication's init waited seconds in the kernel on every
launch. These prove the wrapper keeps what the run relies on: the pid is the launched program's own (exec in place),
argv, environment, the exit status and an inherited descriptor (the launch marks pipe) pass through. On macOS the
program also reports itself as its own responsible process.
Run: python3 -I scripts/ci/test_fresh_home_self_responsible.py"""
import ctypes
import os
import subprocess
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import fresh_home_launch_smoke as M  # noqa: E402

CHILD = r"""
import ctypes, os, sys
fd = int(os.environ["MARKS_FD"])
own = ""
if sys.platform == "darwin":
    try:
        own = str(ctypes.CDLL(None).responsibility_get_pid_responsible_for_pid(os.getpid()))
    except AttributeError:
        own = ""
os.write(fd, f"{os.getpid()} {own} {os.environ.get('PROBE')} {' '.join(sys.argv[1:])}".encode())
sys.exit(7)
"""


class SelfResponsible(unittest.TestCase):
    def launch(self, argv):
        read, write = os.pipe()
        try:
            process = subprocess.Popen(M.self_responsible(argv), env={"PROBE": "kept", "MARKS_FD": str(write)},
                                       stdin=subprocess.DEVNULL, pass_fds=(write,), start_new_session=True)
        finally:
            os.close(write)
        out = b""
        while chunk := os.read(read, 4096):
            out += chunk
        os.close(read)
        return process, process.wait(timeout=30), out.decode().split(" ")

    def test_pid_argv_env_status_and_descriptor_pass_through(self):
        process, status, (pid, responsible, probe, *args) = self.launch([sys.executable, "-I", "-c", CHILD, "a b", "c"])
        self.assertEqual(status, 7)
        self.assertEqual(int(pid), process.pid)
        self.assertEqual(probe, "kept")
        self.assertEqual(args, ["a", "b", "c"])
        if sys.platform == "darwin" and responsible:
            self.assertEqual(int(responsible), process.pid)

    def test_unchanged_off_macos(self):
        argv = ["/bin/true", "x"]
        with unittest.mock.patch.object(M.sys, "platform", "linux"):
            self.assertEqual(M.self_responsible(argv), argv)


import unittest.mock  # noqa: E402

if __name__ == "__main__":
    unittest.main()
