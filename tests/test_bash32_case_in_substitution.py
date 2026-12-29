#!/usr/bin/env python3
"""Detector: a case pattern without its `(` inside $( ) is named by check-bash32-parse.sh --every.

macOS /bin/bash 3.2 reads a command substitution to its first unquoted `)`, so `$(case $l in '' | *) ;; esac)`
ends at the pattern's `)`. `bash -n` passes it; the line fails when it runs. gh_budget_wait.sh's job_deadline did
this in every nightly job that read the GitHub API (run 48347851786, 2026-12-09: "command substitution: line 162:
syntax error near unexpected token", then "l: unbound variable"), and gh_app_token.sh and job_deadline.sh held the
same line. This runs the check on a bad and a good script, and, on a Mac, runs both under /bin/bash.
"""
from __future__ import annotations

import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
CHECK = ROOT / "scripts/ci/check-bash32-parse.sh"

BAD = """#!/bin/bash
v="$(l="$(cat /nonexistent 2>/dev/null)"; case "$l" in '' | *[!0-9]*) ;; *) echo "$l" ;; esac)"
echo "$v"
"""
GOOD = """#!/bin/bash
v="$(l=5; case "$l" in ('' | *[!0-9]*) ;; (*) echo "$l" ;; esac)"
echo "$v"
k="$(sh -c 'case "$1" in a) echo a ;; esac' sh a)"
x=$(echo 1); case "$x" in 1) echo one ;; esac
"""


def check(scripts: dict[str, str]) -> subprocess.CompletedProcess[str]:
    git_env = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
    with tempfile.TemporaryDirectory() as tmp:
        for name, body in scripts.items():
            (Path(tmp) / name).write_text(body)
        subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "init", "-q", tmp], check=True, env=git_env)
        subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "-C", tmp, "add", "."], check=True, env=git_env)
        return subprocess.run(["bash", str(CHECK), "--every", "--no-parse"], cwd=tmp, capture_output=True, text=True,
                              env={"CMUX_PARSE_ROOT": tmp, "PATH": "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin",
                                   "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"},
                              stdin=subprocess.DEVNULL, timeout=300)


class CaseInSubstitution(unittest.TestCase):
    def test_the_bad_line_is_named(self):
        done = check({"bad.sh": BAD})
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertIn("bad.sh,line=2::a case pattern without its (", done.stderr)

    def test_parenthesized_quoted_and_outside_patterns_pass(self):
        done = check({"good.sh": GOOD})
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)

    def test_the_fixed_scripts_pass(self):
        names = ("gh_budget_wait.sh", "gh_app_token.sh", "job_deadline.sh")
        done = check({n: (ROOT / "scripts/ci" / n).read_text() for n in names})
        self.assertNotIn("a case pattern without its (", done.stderr)

    @unittest.skipUnless(Path("/bin/bash").exists() and "3.2" in subprocess.run(
        ["/bin/bash", "-c", "echo $BASH_VERSION"], capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=300).stdout, "needs macOS /bin/bash 3.2")
    def test_bash32_really_fails_the_bad_line_and_runs_the_good_one(self):
        with tempfile.TemporaryDirectory() as tmp:
            for name, body in (("bad.sh", BAD), ("good.sh", GOOD)):
                (Path(tmp) / name).write_text(body)
            self.assertEqual(subprocess.run(["/bin/bash", "-n", f"{tmp}/bad.sh"], stdin=subprocess.DEVNULL, timeout=300).returncode, 0)
            bad = subprocess.run(["/bin/bash", f"{tmp}/bad.sh"], capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=300)
            self.assertIn("syntax error", bad.stderr)
            good = subprocess.run(["/bin/bash", f"{tmp}/good.sh"], capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=300)
            self.assertEqual(good.stderr, "")
            self.assertEqual(good.stdout.split()[0], "5")


if __name__ == "__main__":
    unittest.main()
