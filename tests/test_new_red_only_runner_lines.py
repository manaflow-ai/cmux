#!/usr/bin/env python3
"""scripts/ci/new_red_only.sh judges a shell-guard run by which guards failed, not by its setup chatter.

shell_guards_reading_changes.py prints `FAILED <guard> (exit N)` per red guard and no unittest ids, so red_lines
compared every output line. The head's run printed submodule-init and iOS simulator lines the base run did not
(a simulator UDID keeps its hex letters after the digit mask), and cmux#70150, a Cargo.toml-only change, failed
twice with "adds failures the base lacks" listing only those lines while head and base failed the same guard.
"""

import os
import pathlib
import subprocess
import tempfile
import textwrap
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "scripts" / "ci" / "new_red_only.sh"


class RunnerLines(unittest.TestCase):
    def run_pair(self, base_guards, head_guards, head_noise):
        with tempfile.TemporaryDirectory() as tmp:
            repo = pathlib.Path(tmp)
            env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t",
                   "GIT_COMMITTER_EMAIL": "t@t", "RUNNER_TEMP": tmp}

            def git(*args):
                subprocess.run(["git", *args], cwd=repo, env=env, check=True, capture_output=True)

            def commit(guards, noise, message):
                lines = "".join(f"echo {line!r}\n" for line in noise)
                lines += "".join(f"echo 'FAILED {g} (exit 1)'\n" for g in guards)
                (repo / "guards.sh").write_text(f"#!/bin/bash\n{lines}exit 1\n")
                git("add", "-A")
                git("commit", "-qm", message)

            git("init", "-q")
            commit(base_guards, ["2 changed path(s) select 3 shell guard(s)"], "base")
            commit(head_guards, ["2 changed path(s) select 3 shell guard(s)", *head_noise], "head")
            return subprocess.run(["bash", str(SCRIPT), "shell-guards", "--", "bash", "guards.sh"], cwd=repo,
                                  env=env, capture_output=True, text=True)

    def test_setup_lines_only_the_head_printed_are_not_new_failures(self):
        noise = ["Submodule 'ghostty-next' (https://example.invalid/g.git) registered for path 'ghostty-next'",
                 "ios-live: made cmux-ios-live-1 (4AF3C2E1-9B7D-4E2A-AF10-C3D2B1E0F9AB): iPhone 17 Pro"]
        run = self.run_pair(["tests/test_a.sh"], ["tests/test_a.sh"], noise)
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertIn("red on the base too", run.stdout)

    def test_a_guard_the_base_passes_is_still_the_changes_red(self):
        run = self.run_pair(["tests/test_a.sh"], ["tests/test_a.sh", "tests/test_b.sh"], [])
        self.assertNotEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertIn("FAILED tests/test_b.sh (exit 1)", run.stdout)


if __name__ == "__main__":
    unittest.main()
