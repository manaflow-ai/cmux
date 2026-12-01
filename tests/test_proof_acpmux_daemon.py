#!/usr/bin/env python3
"""proof_acpmux_daemon: which daemon holds a run's acpmux socket, and the run's own daemon."""
from __future__ import annotations

import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "cmux-next"))
import proof_acpmux_daemon as pad  # noqa: E402

HOME = Path("/tmp/ccp-acp-test")
SOCK = str(HOME / "acpmux.sock")
APP_EXE = "/Applications/cmux NEXT DEV.app/Contents/Resources/bin/acpmux"


def fake_run(holders: dict[int, str]):
    """lsof names `holders` (pid -> exe) on SOCK, plus an unrelated socket; ps and --version answer for them."""
    def run(command, **_):
        if command[0] == "/usr/sbin/lsof":
            lines = ["p1", "n/tmp/other.sock"]
            for pid in holders:
                lines += [f"p{pid}", f"n{SOCK}", f"n{SOCK}"]
            return subprocess.CompletedProcess(command, 0, "\n".join(lines) + "\n", "")
        if command[0] == "/bin/ps":
            pid = int(command[-1])
            value = holders[pid] if command[2] == "comm=" else "Tue Dec  1 15:39:00 2026"
            return subprocess.CompletedProcess(command, 0, value + "\n", "")
        return subprocess.CompletedProcess(command, 0, "acpmux 0.1.0 (33a53da8)\n", "")
    return run


class AnsweringTests(unittest.TestCase):
    def test_names_each_holder_once_with_its_build(self):
        held = pad.answering(HOME, Path(APP_EXE), run=fake_run({4242: APP_EXE}))
        self.assertIsNone(held["foreign"])
        self.assertEqual(held["socket"], SOCK)
        self.assertEqual([(d["pid"], d["exe"], d["version"]) for d in held["daemons"]],
                         [(4242, APP_EXE, "acpmux 0.1.0 (33a53da8)")])

    def test_another_build_s_daemon_is_foreign(self):
        held = pad.answering(HOME, Path(APP_EXE), run=fake_run({77: "/Applications/cmux NIGHTLY.app/x/acpmux"}))
        self.assertIn("pid 77", held["foreign"])

    def test_a_daemon_other_than_the_run_s_own_is_foreign(self):
        held = pad.answering(HOME, Path(APP_EXE), own_pid=4242, run=fake_run({4243: APP_EXE}))
        self.assertIn("not the daemon this run started (pid 4242)", held["foreign"])
        self.assertIsNone(pad.answering(HOME, Path(APP_EXE), own_pid=4242, run=fake_run({4242: APP_EXE}))["foreign"])

    def test_no_holder_and_no_lsof_are_not_foreign(self):
        self.assertEqual(pad.answering(HOME, Path(APP_EXE), run=fake_run({}))["daemons"], [])

        def no_lsof(command, **_):
            raise FileNotFoundError(command[0])
        self.assertIsNone(pad.answering(HOME, Path(APP_EXE), run=no_lsof)["foreign"])


class StartTests(unittest.TestCase):
    def test_refuses_a_home_whose_socket_already_exists(self):
        with tempfile.TemporaryDirectory() as home:
            (Path(home) / "acpmux.sock").write_text("")
            proc, why = pad.start(Path(sys.executable), Path(home), {},
                                  popen=lambda *a, **k: self.fail("started a daemon"))
            self.assertIsNone(proc)
            self.assertIn("exists before this run started", why)

    def test_switch_reaches_only_the_daemon_env(self):
        env = pad.daemon_env(HOME, Path("/Users/runner"), {"ACPMUX_CI_ANTHROPIC_CHECK_BASE": "http://127.0.0.1:9"})
        self.assertEqual(env["ACPMUX_SOCKET"], SOCK)
        self.assertEqual(env["ACPMUX_CI_ANTHROPIC_CHECK_BASE"], "http://127.0.0.1:9")
        self.assertFalse([k for k in env if k.startswith("CMUX_")])


if __name__ == "__main__":
    unittest.main()
