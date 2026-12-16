"""require-console-user.sh names a runner with no console user and lets one with a console user through."""

import os
import subprocess
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/ci/require-console-user.sh"


def run(read: str) -> subprocess.CompletedProcess:
    env = dict(os.environ, CMUX_CONSOLE_USER_CMD=read, CMUX_NEXT_RUNNER="mac-std-test")
    return subprocess.run(["bash", str(SCRIPT)], env=env, capture_output=True, text=True)


class RequireConsoleUser(unittest.TestCase):
    def test_no_console_user_fails_with_a_named_error(self) -> None:
        done = run("true")
        self.assertEqual(done.returncode, 1)
        self.assertIn("no-console-user", done.stdout)
        self.assertIn("mac-std-test", done.stdout)

    def test_a_failed_read_fails_closed(self) -> None:
        self.assertEqual(run("false").returncode, 1)

    def test_a_console_user_passes(self) -> None:
        done = run("echo cmux")
        self.assertEqual(done.returncode, 0)
        self.assertIn("console user: cmux", done.stdout)


if __name__ == "__main__":
    unittest.main()
