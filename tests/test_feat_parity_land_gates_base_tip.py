# test-category: guard why=A land-gates red at the recorded base is judged at the base's moved tip, once
"""A land-gates red merged into the recorded base is judged again at the base branch's tip when it moved on.

cmux#78774 at 31106a1c (2026-12-09 23:12Z): the controller's land gates merged it into its recorded base 355fb131,
where tests/test_ci_workflows_registered.py still listed workflows #76734 deleted; #78666 fixed that list on
feat-cmux-next at 22:25Z, so the PR read red for a base red the land would never merge into. After: the red is
re-read at the tip; only a red there is the PR's.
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
def controller_land_gates(table, changed): return ["registered"]
if __name__ == "__main__":
    from pathlib import Path
    print("ci_steps argv:", " ".join(sys.argv[1:]))
    gone = [n for n in Path("listed.txt").read_text().split() if not Path(n).exists()]
    print("registered: gone from the tree:", gone)
    sys.exit(1 if gone else 0)
"""


def git(cwd, *args):
    return subprocess.run(["git", "-C", str(cwd), "-c", "user.name=t", "-c", "user.email=t@t", *args],
                          check=True, capture_output=True, text=True).stdout.strip()


class LandGatesReadAtTheTip(unittest.TestCase):
    def setUp(self):
        self.dir = Path(tempfile.mkdtemp())
        self.origin = self.dir / "origin.git"
        git(self.dir, "init", "-q", "--bare", "-b", "feat-cmux-next", str(self.origin))
        self.work = self.dir / "work"
        git(self.dir, "clone", "-q", str(self.origin), str(self.work))
        (self.work / "scripts" / "ci").mkdir(parents=True)
        (self.work / "scripts" / "ci" / "ci_steps.py").write_text(STEPS)
        (self.work / "a.yml").write_text("a\n")
        (self.work / "listed.txt").write_text("a.yml gone.yml\n")  # the recorded base's own red: gone.yml is listed
        git(self.work, "add", "-A")
        git(self.work, "commit", "-qm", "base with a stale list")
        self.recorded = git(self.work, "rev-parse", "HEAD")
        git(self.work, "push", "-q", "origin", "HEAD:feat-cmux-next")

    def fix_on_base(self):
        git(self.work, "checkout", "-q", "-b", "fix", self.recorded)
        (self.work / "listed.txt").write_text("a.yml\n")
        git(self.work, "commit", "-qam", "the list fixed on the base (#78666)")
        git(self.work, "push", "-q", "origin", "HEAD:feat-cmux-next")

    def head(self, *, breaks=False):
        git(self.work, "checkout", "-q", "-B", "pr", self.recorded)
        (self.work / "b.txt").write_text("b\n")
        if breaks:
            (self.work / "listed.txt").write_text("a.yml gone.yml\nmine.yml\n")
        git(self.work, "add", "-A")
        git(self.work, "commit", "-qm", "the pull request")

    def gates(self):
        env = dict(os.environ, CMUX_CI_STEP_KEY="test")
        return subprocess.run(["bash", str(SCRIPT), "land-gates", self.recorded], cwd=self.work, env=env,
                              capture_output=True, text=True, timeout=120)

    def test_a_base_red_the_tip_fixed_is_not_the_prs(self):
        self.fix_on_base()
        self.head()
        got = self.gates()
        self.assertEqual(got.returncode, 0, got.stdout + got.stderr)
        self.assertIn("judged once, at the tip", got.stdout)
        self.assertEqual(got.stdout.count("registered: gone from the tree"), 1, got.stdout)  # one pass, not two
        self.assertIn("feat-parity-check: green", got.stdout)

    def test_a_red_at_the_tip_too_is_the_prs(self):
        self.fix_on_base()
        self.head(breaks=True)
        got = self.gates()
        self.assertEqual(got.returncode, 1, got.stdout + got.stderr)
        self.assertEqual(got.stdout.count("registered: gone from the tree"), 1, got.stdout)
        self.assertIn("feat-parity-check: RED", got.stdout)

    def test_no_newer_tip_keeps_the_red(self):
        self.head()
        got = self.gates()
        self.assertEqual(got.returncode, 1, got.stdout + got.stderr)
        self.assertNotIn("judged once, at the tip", got.stdout)
        self.assertIn("--fail-fast", got.stdout)


if __name__ == "__main__":
    unittest.main()
