#!/usr/bin/env python3
"""A guard that cannot judge a sparse checkout is never the pull request's red.

2026-12-15: cmux#85114 changed two symbol files (Packages/iOS/CmuxTabsKit, cmux-next-ios/CmuxMobileKit) and failed
"static checks (changed inputs)" twice on controller placement: the checkout is sparse, check-connection-notices.py
exits 2 "cannot judge this tree: 2256 tracked file(s) are not on disk", the base side is a full `git archive` export and
passes, so judge() said "this pull request turns it red". Now a sparse checkout's reds run again on a full export of
HEAD, and a guard's own "cannot judge" is a warning, never the pull request's red.
"""
from __future__ import annotations

import contextlib
import io
import subprocess
import sys
import tempfile
import unittest
import unittest.mock
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import fast_gate_static_checks as mod  # noqa: E402

# Refuses a tree with a tracked file off disk, as check-connection-notices.py does; else fails only on "BAD" in app/.
GUARD = """import pathlib, subprocess, sys
root = pathlib.Path(sys.argv[1])
names = subprocess.run(["git", "-C", str(root), "ls-files"], capture_output=True, text=True).stdout.split()
missing = [n for n in names if not (root / n).exists()]
if missing:
    print(f"guard: cannot judge this tree: {len(missing)} tracked file(s) are not on disk")
    sys.exit(2)
bad = [p.name for p in (root / "app").iterdir() if "BAD" in p.read_text()]
for b in bad:
    print(f"app/{b}: BAD")
sys.exit(1 if bad else 0)
"""


def git(repo, *args):
    return subprocess.run(["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@t", *args],
                          check=True, capture_output=True, text=True).stdout


class SparseCheckoutIsNoRed(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.repo = Path(self.tmp.name) / "repo"
        for d in ("app", "heavy", "tools"):
            (self.repo / d).mkdir(parents=True)
        git(self.repo, "init", "-q")
        (self.repo / "tools" / "guard.py").write_text(GUARD)
        (self.repo / "app" / "a.swift").write_text("fine\n")
        (self.repo / "heavy" / "big.txt").write_text("left out of the sparse checkout\n")
        git(self.repo, "add", "-A")
        git(self.repo, "commit", "-q", "-m", "parent")
        (self.repo / "app" / "a.swift").write_text("fine 2\n")
        git(self.repo, "commit", "-q", "-am", "base")
        self.base = git(self.repo, "rev-parse", "HEAD").strip()
        guards = [("Probe guard", ["python3", "-I", "tools/guard.py", "{root}"], ("app/",))]
        patcher = unittest.mock.patch.object(mod, "GUARDS", guards)
        patcher.start()
        self.addCleanup(patcher.stop)

    def pr(self, text):
        (self.repo / "app" / "a.swift").write_text(text)
        git(self.repo, "commit", "-q", "-am", "head")
        # The placement's sparse checkout: a tracked path skip-worktree and off disk.
        git(self.repo, "update-index", "--skip-worktree", "heavy/big.txt")
        (self.repo / "heavy" / "big.txt").unlink()
        self.assertTrue(mod.sparse(self.repo))

    def main(self):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            rc = mod.main(["--repo", str(self.repo), "--base", self.base, "--head", "HEAD"])
        return rc, out.getvalue()

    def test_a_clean_change_on_a_sparse_checkout_passes(self):
        self.pr("head view\n")
        rc, out = self.main()
        self.assertEqual(rc, 0, out)
        self.assertIn("run again on a full export", out)
        self.assertNotIn("turns it red", out)

    def test_a_real_finding_on_a_sparse_checkout_still_fails(self):
        self.pr("BAD\n")
        rc, out = self.main()
        self.assertEqual(rc, 1, out)
        self.assertIn("this pull request turns it red", out)

    def test_a_guard_that_cannot_judge_is_a_warning_not_the_prs_red(self):
        merge = (2, "connection notices: cannot judge this tree: 2256 tracked file(s) are not on disk", 1.0)
        self.assertEqual(mod.judge({"Connection notices": merge}, {"Connection notices": (0, "", 1.0)}), [])
        self.assertEqual(mod.judge({"G": (2, "usage: guard ROOT", 1.0)}, {"G": (0, "", 1.0)}), ["G"])

    def test_a_guard_still_unable_to_judge_gives_no_verdict_not_green(self):
        # The full export of HEAD failed, so the guard's only result is its sparse-tree refusal: that is no verdict
        # (exit 3, feat-parity-check.sh's setup fault the fleet retries elsewhere), never a pass. 2026-12-16, cmux#85367
        # at 6c0e920b: the same refusal was a head red the fleet served again on the run's rerun.
        self.pr("head view\n")
        real = mod.export

        def export(repo, rev, into):
            if Path(into).name.startswith("static-checks-head-"):
                raise OSError("no space left on device")
            return real(repo, rev, into)

        with unittest.mock.patch.object(mod, "export", export):
            rc, out = self.main()
        self.assertEqual(rc, 3, out)
        self.assertIn("cannot judge this tree", out)
        self.assertNotIn("turns it red", out)

    def test_a_full_checkout_is_not_sparse(self):
        self.assertFalse(mod.sparse(self.repo))


if __name__ == "__main__":
    unittest.main()
