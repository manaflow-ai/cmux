# test-category: guard why=Land gates run the ci-stable overlay's scripts/ci, not the merge tree's own
"""The land-gates merge worktree carries the checkout's ci-stable overlay of scripts/ci (RFD 0284).

cmux#79347 at 3e79c292 (2026-12-10): the pool's land gates laid ci-stable over the checkout, then merged it into
feat-cmux-next's tip in a fresh worktree and ran that tree's own scripts/ci, which lacked command_lines and
apt-retry.sh: 63 test files red that ci-stable passes. After: the overlaid files are laid over the merge tree.
"""
from __future__ import annotations

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / "scripts" / "ci" / "feat-parity-check.sh"
STEPS = """import sys
TABLE = "t"
def load(table): return table
def controller_land_gates(table, changed): return ["overlaid"]
if __name__ == "__main__":
    print("ci_steps: %s" % VERSION)
    sys.exit(0 if VERSION == "ci-stable" else 1)
"""


def git(cwd, *args):
    return subprocess.run(["git", "-C", str(cwd), "-c", "user.name=t", "-c", "user.email=t@t", *args],
                          check=True, capture_output=True, text=True).stdout.strip()


class LandGatesCarryTheOverlay(unittest.TestCase):
    def setUp(self):
        self.dir = Path(tempfile.mkdtemp())
        origin = self.dir / "origin.git"
        git(self.dir, "init", "-q", "--bare", "-b", "feat-cmux-next", str(origin))
        self.work = self.dir / "work"
        git(self.dir, "clone", "-q", str(origin), str(self.work))
        (self.work / "scripts" / "ci").mkdir(parents=True)
        (self.work / "scripts" / "ci" / "ci_steps.py").write_text('VERSION = "stale tree"\n' + STEPS)
        (self.work / "a.txt").write_text("a\n")
        git(self.work, "add", "-A")
        git(self.work, "commit", "-qm", "base")
        self.base = git(self.work, "rev-parse", "HEAD")
        git(self.work, "push", "-q", "origin", "HEAD:feat-cmux-next")
        (self.work / "b.txt").write_text("b\n")
        git(self.work, "add", "-A")
        git(self.work, "commit", "-qm", "the pull request")

    def gates(self):
        env = dict(os.environ, CMUX_CI_STEP_KEY="test")
        return subprocess.run(["bash", str(SCRIPT), "land-gates", self.base], cwd=self.work, env=env,
                              capture_output=True, text=True, timeout=120)

    def test_the_overlay_reaches_the_merge_tree(self):
        (self.work / "scripts" / "ci" / "ci_steps.py").write_text('VERSION = "ci-stable"\n' + STEPS)
        (self.work / "scripts" / "ci" / "apt-retry.sh").write_text("# new in ci-stable\n")
        got = self.gates()
        self.assertEqual(got.returncode, 0, got.stdout + got.stderr)
        self.assertIn("2 scripts/ci file(s) of this checkout's ci-stable overlay laid over it", got.stdout)
        self.assertIn("ci_steps: ci-stable", got.stdout)

    def test_no_overlay_runs_the_tree_as_before(self):
        got = self.gates()
        self.assertEqual(got.returncode, 1, got.stdout + got.stderr)
        self.assertNotIn("overlay laid over it", got.stdout)


if __name__ == "__main__":
    unittest.main()
