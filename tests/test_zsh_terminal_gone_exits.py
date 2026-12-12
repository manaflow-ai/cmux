#!/usr/bin/env python3
"""A zsh whose terminal is gone ends at its next prompt hook instead of running it.

Build Macs, 2026-11-29: 9 login -zsh shells, PPID 1, their ttys revoked when the fuzz
harness's DEV app died, spun at 99% CPU for days in precmd's command substitutions
(preprompt > callhookfunc > _cmux_precmd > prefork). _cmux_exit_if_terminal_gone checks
isatty(0) for a shell that had a $TTY and exits; a shell that never had one (`zsh -c`,
the tests here) and a shell on a live tty keep running the hooks.
"""

from __future__ import annotations

import os
import pty
import shutil
import subprocess
import unittest
from pathlib import Path

INTEGRATION = Path(__file__).resolve().parents[1] / "Resources/shell-integration/cmux-zsh-integration.zsh"
# zsh sets $TTY itself at startup (from the terminal it was started on) and ignores the
# environment's, so the driver sets it as a login shell's would have been.
DRIVER = 'TTY="$2"; source "$1" >/dev/null 2>&1; {hook} >/dev/null 2>&1; print -r -- after-hook'


class ZshTerminalGone(unittest.TestCase):
    def setUp(self) -> None:
        self.zsh = shutil.which("zsh")
        if self.zsh is None:
            self.skipTest("zsh not installed")

    def run_hook(self, hook: str, *, tty: str | None, stdin) -> subprocess.CompletedProcess:
        env = {k: v for k, v in os.environ.items() if not k.startswith("CMUX_")}
        return subprocess.run([self.zsh, "-f", "-c", DRIVER.format(hook=hook), "_", str(INTEGRATION), tty or ""],
                              stdin=stdin, capture_output=True, text=True, timeout=30, env=env)

    def test_hooks_exit_when_the_terminal_is_gone(self) -> None:
        for hook in ("_cmux_precmd", "_cmux_preexec 'ls'"):
            with self.subTest(hook=hook):
                done = self.run_hook(hook, tty="/dev/ttys999", stdin=subprocess.DEVNULL)
                self.assertEqual(done.returncode, 129, done)
                self.assertNotIn("after-hook", done.stdout)

    def test_hooks_run_without_a_terminal_the_shell_never_had(self) -> None:
        done = self.run_hook("_cmux_precmd", tty=None, stdin=subprocess.DEVNULL)
        self.assertIn("after-hook", done.stdout, done)

    def test_hooks_run_on_a_live_terminal(self) -> None:
        master, slave = pty.openpty()
        try:
            done = self.run_hook("_cmux_precmd", tty=os.ttyname(slave), stdin=slave)
        finally:
            os.close(slave)
            os.close(master)
        self.assertIn("after-hook", done.stdout, done)

    def test_hooks_run_while_startup_holds_stdin_on_dev_null(self) -> None:
        # Powerlevel10k's instant prompt points stdin at /dev/null until its own precmd
        # hook, which runs after _cmux_precmd, while $TTY is still a live terminal (#69892).
        master, slave = pty.openpty()
        try:
            for hook in ("_cmux_precmd", "_cmux_preexec 'ls'"):
                with self.subTest(hook=hook):
                    done = self.run_hook(hook, tty=os.ttyname(slave), stdin=subprocess.DEVNULL)
                    self.assertIn("after-hook", done.stdout, done)
        finally:
            os.close(slave)
            os.close(master)

    def test_last_status_is_read_before_the_guard(self) -> None:
        body = INTEGRATION.read_text(encoding="utf-8")
        start = body.index("_cmux_precmd() {\n")
        first_lines = body[start:].splitlines()[1:3]
        self.assertEqual(first_lines[0].strip(), "local last_status=$?")
        self.assertEqual(first_lines[1].strip(), "_cmux_exit_if_terminal_gone")


if __name__ == "__main__":
    unittest.main()
