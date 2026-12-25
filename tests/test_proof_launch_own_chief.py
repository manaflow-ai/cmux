"""A proof that launches a cmux app on a CI Mac gives it its own Chief home, never the runner account's.

cloud-chat-proof's production half launched the published NIGHTLY on the runner account's HOME. The app opened
that account's Chief home (~/.cmux/chief/default) on its ~/.acpmux, and the Chief read its kept inbox and ran
turns on the CI runner (run 49577929093). A CI runner runs CI, never a person's Chief.
"""

from __future__ import annotations

import importlib.util
import os
import shutil
import sys
import unittest
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parents[1] / "scripts" / "cmux-next"
sys.path.insert(0, str(SCRIPTS))

import app_launch_env  # noqa: E402


def load(name: str, file: str):
    spec = importlib.util.spec_from_file_location(name, SCRIPTS / file)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def env_pairs(argv: list[str]) -> dict[str, str]:
    """The `--env KEY=VALUE` pairs of an `open` command, before `--args`."""
    head = argv[:argv.index("--args")] if "--args" in argv else argv
    return dict(head[i + 1].split("=", 1) for i, word in enumerate(head) if word == "--env")


class OwnChiefHomeTests(unittest.TestCase):
    def test_a_scratch_chief_home_is_private_short_and_not_the_accounts(self):
        home = app_launch_env.scratch_chief_home()
        try:
            self.assertTrue(home.startswith("/tmp/ccp-chief-"), home)
            self.assertLess(len(home), 40, "sockets under the home fit macOS's 104 bytes")
            self.assertEqual(os.stat(home).st_mode & 0o777, 0o700)
            self.assertNotIn("/.cmux/chief/", home)
        finally:
            shutil.rmtree(home, ignore_errors=True)

    def test_the_args_name_an_isolated_explicit_home(self):
        pairs = env_pairs(app_launch_env.own_chief_args("/tmp/ccp-chief-x"))
        self.assertEqual(pairs, {"CMUX_NEXT_CHIEF_ISOLATED": "1", "CMUX_NEXT_CHIEF_HOME": "/tmp/ccp-chief-x"})

    def test_the_matrix_launch_gives_the_app_its_own_chief_home(self):
        matrix = load("cloud_chat_matrix_under_test", "cloud-chat-matrix.py")
        argv = matrix.launch_argv("/tmp/x/cmux NIGHTLY.app", "/tmp/s.sock", None, "prod", "/tmp/c.json",
                                  "/tmp/ccp-chief-y")
        pairs = env_pairs(argv)
        self.assertEqual(pairs.get("CMUX_NEXT_CHIEF_HOME"), "/tmp/ccp-chief-y")
        self.assertEqual(pairs.get("CMUX_NEXT_CHIEF_ISOLATED"), "1")


if __name__ == "__main__":
    unittest.main()
