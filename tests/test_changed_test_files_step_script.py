#!/usr/bin/env python3
"""changed_test_files --run: a shell script named like a test that has its own test beside it runs that test.

cmux#85273 (2026-12-16) changed scripts/cef/test-embedder-step.sh, a cmux-ci step whose name matches the shell test
pattern; run with no arguments it prints its usage and exits 2, so the check failed the pull request on a file that is
not a test. Its test is scripts/cef/tests/test-embedder-step.test.sh: a change to the step now runs that test."""
from __future__ import annotations

import shutil
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import changed_test_files as ctf  # noqa: E402

STEP = "scripts/cef/test-embedder-step.sh"
OWN = "scripts/cef/tests/test-embedder-step.test.sh"


def tree(files: dict[str, str], *, cleanup=None) -> Path:
    root = Path(tempfile.mkdtemp())
    if cleanup is not None:
        cleanup(shutil.rmtree, root, ignore_errors=True)
    for rel, text in files.items():
        (root / rel).parent.mkdir(parents=True, exist_ok=True)
        (root / rel).write_text(text)
    return root


class StepScriptRunsItsOwnTest(unittest.TestCase):
    def test_a_step_with_its_own_test_runs_that_test(self):
        root = tree({STEP: 'echo "usage: PACKAGE SOURCES FORK_REF" >&2; exit 2\n', OWN: 'echo "step: ok"\n'}, cleanup=self.addCleanup)
        self.assertEqual(ctf.command(STEP, root), (["bash", OWN], root))
        _, ok, out = ctf.run_one(STEP, root, 60)
        self.assertTrue(ok, out)
        self.assertIn("step: ok", out)

    def test_its_own_test_failing_fails_the_step(self):
        root = tree({STEP: "exit 0\n", OWN: 'echo "FAIL: summary line" >&2; exit 1\n'}, cleanup=self.addCleanup)
        _, ok, out = ctf.run_one(STEP, root, 60)
        self.assertFalse(ok, out)

    def test_a_shell_test_with_no_own_test_runs_itself(self):
        root = tree({"a/test-x.sh": "exit 3\n"}, cleanup=self.addCleanup)
        self.assertEqual(ctf.command("a/test-x.sh", root)[0], ["bash", "a/test-x.sh"])
        self.assertFalse(ctf.run_one("a/test-x.sh", root, 60)[1])


if __name__ == "__main__":
    unittest.main()
