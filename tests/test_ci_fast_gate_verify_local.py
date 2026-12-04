#!/usr/bin/env python3
"""fast_gate_verify_local.py: verify-local checks on a feat-cmux-next pull request, scoped to its changed paths
(hosted#738), with a failure the base shares reported as a note."""

from __future__ import annotations

import importlib.util
import os
import subprocess
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/fast_gate_verify_local.py"

RECIPE = textwrap.dedent('''
    CHECKS = (
        ("groups", "static_analysis", "Groups", ["python3", "scripts/check-groups.py"]),
        ("strings", "static_analysis", "Strings", ["python3", "scripts/check-strings.py"]),
    )
    CHECK_INPUTS = {"groups": ("Packages/*",), "strings": ("*.xcstrings",)}
''')
# A check that fails when its marker file says "bad".
CHECK = "import sys, pathlib; sys.exit(1 if pathlib.Path('{marker}').read_text().strip() == 'bad' else 0)\n"


def load():
    spec = importlib.util.spec_from_file_location("fast_gate_verify_local", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class Selection(unittest.TestCase):
    def test_only_declared_inputs_select_and_unknown_paths_select_nothing(self):
        module = load()
        checks = (("groups", "", "", ["python3", "scripts/check-groups.py"]),
                  ("strings", "", "", ["python3", "scripts/check-strings.py"]))
        inputs = {"groups": ("Packages/*",), "strings": ("*.xcstrings",)}
        self.assertEqual(module.select(["cmux-tui/src/main.rs", "README.md"], checks, inputs), {})
        self.assertEqual(module.select(["Packages/A/Package.swift", "x/L.xcstrings"], checks, inputs),
                         {"groups": ["Packages/A/Package.swift"], "strings": ["x/L.xcstrings"]})
        self.assertEqual(module.select(["scripts/check-strings.py"], checks, inputs),
                         {"strings": ["scripts/check-strings.py"]})


class Behavior(unittest.TestCase):
    def setUp(self):
        self.repo = Path(tempfile.mkdtemp(prefix="static-gate-test-"))
        self.addCleanup(subprocess.run, ["rm", "-rf", str(self.repo)])
        self.env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.com",
                    "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.com"}
        self.git("init", "-q", "-b", "feat-cmux-next")
        self.write({"scripts/verify-local.py": RECIPE,
                    "scripts/check-groups.py": CHECK.format(marker="Packages/marker"),
                    "scripts/check-strings.py": CHECK.format(marker="L.xcstrings"),
                    "Packages/marker": "ok\n", "L.xcstrings": "ok\n", "other.txt": "one\n"})
        self.base = self.commit("base")

    def git(self, *args: str) -> str:
        return subprocess.run(["git", "-C", str(self.repo), *args], check=True, capture_output=True, text=True,
                              env=self.env).stdout.strip()

    def write(self, files: dict[str, str]) -> None:
        for name, text in files.items():
            path = self.repo / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text)

    def commit(self, message: str) -> str:
        self.git("add", "-A")
        self.git("commit", "-q", "-m", message)
        return self.git("rev-parse", "HEAD")

    def run_gate(self) -> subprocess.CompletedProcess:
        return subprocess.run([sys.executable, str(SCRIPT), "--base", self.base, "--repo", str(self.repo)],
                              capture_output=True, text=True, env=self.env)

    def test_a_change_outside_every_check_input_runs_nothing(self):
        self.write({"other.txt": "two\n"})
        self.commit("unrelated")
        done = self.run_gate()
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn("nothing to run", done.stdout)

    def test_a_pull_request_that_breaks_a_check_fails_and_names_it(self):
        self.write({"Packages/marker": "bad\n"})
        self.commit("break groups")
        done = self.run_gate()
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertIn("this pull request breaks groups", done.stdout)
        self.assertNotIn("strings (selected", done.stdout)

    def test_a_failure_the_base_shares_is_a_note(self):
        self.write({"L.xcstrings": "bad\n"})
        self.base = self.commit("base red")
        self.write({"L.xcstrings": "bad\n\n"})
        self.commit("touch strings")
        done = self.run_gate()
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn("::warning::static checks: strings fails on BASE", done.stdout)
        self.assertEqual(self.git("worktree", "list").count("\n"), 0, "the base worktree is removed")


if __name__ == "__main__":
    unittest.main()
