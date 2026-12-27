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

    def _make_git_spy(self, log_file: Path) -> str:
        import shlex, shutil
        real_git = shutil.which("git", path="/opt/homebrew/bin:/usr/bin:/bin") or shutil.which("git")
        assert real_git is not None
        spy_dir = self.dir / f"spy-{log_file.stem}"
        spy_dir.mkdir(exist_ok=True)
        spy = spy_dir / "git"
        spy.write_text(
            "#!/usr/bin/env bash\n"
            "printf '%s\\n' \"$*\" >> " + shlex.quote(str(log_file)) + "\n"
            f"exec {shlex.quote(real_git)} \"$@\"\n",
            encoding="utf-8",
        )
        spy.chmod(0o755)
        return str(spy_dir) + os.pathsep + "/opt/homebrew/bin:/usr/bin:/bin"

    def _fetch_lines(self, log_file: Path) -> list[str]:
        if not log_file.is_file():
            return []
        return [l for l in log_file.read_text(encoding="utf-8").splitlines() if " fetch " in f" {l} "]

    def test_a_remote_that_does_not_answer_is_said_and_judged_at_the_recorded_base(self):
        self.head()
        git(self.work, "remote", "set-url", "origin", str(self.dir / "gone.git"))
        env = dict(os.environ, CMUX_CI_STEP_KEY="test")
        got = subprocess.run(["bash", str(SCRIPT), "land-gates", self.recorded], cwd=self.work, env=env,
                             capture_output=True, text=True, timeout=120)
        self.assertIn(f"did not answer for feat-cmux-next; judged at the recorded base {self.recorded[:12]}", got.stderr)
        self.assertEqual(got.returncode, 1, got.stdout + got.stderr)

    def test_unchanged_tip_skips_fetch(self):
        self.head()
        log_file = self.dir / "unchanged.log"
        env = dict(os.environ, CMUX_CI_STEP_KEY="test", PATH=self._make_git_spy(log_file))
        got = subprocess.run(["bash", str(SCRIPT), "land-gates", self.recorded], cwd=self.work, env=env,
                             capture_output=True, text=True, timeout=120)
        self.assertEqual(got.returncode, 1, got.stdout + got.stderr)
        self.assertEqual(self._fetch_lines(log_file), [], f"unexpected fetch when tip unchanged: {self._fetch_lines(log_file)}")

    def test_alternates_checkout_fetches_incrementally_without_depth_1000(self):
        # Mirror has recorded + pr head (like /cache/git/manaflow-ai/cmux.git on owned workers).
        self.head()
        pr_head = git(self.work, "rev-parse", "HEAD")
        git(self.work, "push", "-q", "origin", "HEAD:refs/heads/pr-head")
        mirror = self.dir / "mirror.git"
        git(self.dir, "clone", "-q", "--bare", str(self.origin), str(mirror))
        # Now advance origin/feat-cmux-next AFTER the mirror snapshot (fix_on_base).
        self.fix_on_base()
        # Create an alternates-backed detached checkout with no origin remote, matching ci_step.go.
        alt_work = self.dir / "alt-work"
        git(self.dir, "init", "-q", str(alt_work))
        (alt_work / ".git" / "objects" / "info" / "alternates").write_text(str(mirror / "objects") + "\n", encoding="utf-8")
        git(alt_work, "checkout", "-q", "--detach", pr_head)
        log_file = self.dir / "alt-fetch.log"
        env = dict(os.environ, CMUX_CI_STEP_KEY="test", CMUX_CI_STEP_GIT_BASE=str(self.origin),
                   PATH=self._make_git_spy(log_file))
        # Point origin URL at self.origin via remote so feat-parity-check uses it directly.
        git(alt_work, "remote", "add", "origin", str(self.origin))
        got = subprocess.run(["bash", str(SCRIPT), "land-gates", self.recorded], cwd=alt_work, env=env,
                             capture_output=True, text=True, timeout=120)
        self.assertEqual(got.returncode, 0, got.stdout + got.stderr)
        self.assertIn("judged once, at the tip", got.stdout)
        fetches = self._fetch_lines(log_file)
        self.assertTrue(fetches, "expected an incremental fetch for the new tip")
        for line in fetches:
            self.assertNotIn("--depth=", line, f"non-shallow alternates checkout must not pass --depth=: {line}")
            self.assertIn(f"--negotiation-tip={self.recorded}", line, f"expected --negotiation-tip: {line}")
        self.assertEqual(git(alt_work, "rev-parse", "--is-shallow-repository"), "false")

    def test_alternates_checkout_with_tip_in_mirror_skips_fetch(self):
        # Both pr_head and moved feat-cmux-next tip are already in the mirror alternates -> 0 fetches.
        self.head()
        pr_head = git(self.work, "rev-parse", "HEAD")
        git(self.work, "push", "-q", "origin", "HEAD:refs/heads/pr-head")
        self.fix_on_base()
        mirror = self.dir / "mirror-fresh.git"
        git(self.dir, "clone", "-q", "--bare", str(self.origin), str(mirror))
        alt_work = self.dir / "alt-fresh"
        git(self.dir, "init", "-q", str(alt_work))
        (alt_work / ".git" / "objects" / "info" / "alternates").write_text(str(mirror / "objects") + "\n", encoding="utf-8")
        git(alt_work, "checkout", "-q", "--detach", pr_head)
        git(alt_work, "remote", "add", "origin", str(self.origin))
        log_file = self.dir / "alt-fresh.log"
        env = dict(os.environ, CMUX_CI_STEP_KEY="test", PATH=self._make_git_spy(log_file))
        got = subprocess.run(["bash", str(SCRIPT), "land-gates", self.recorded], cwd=alt_work, env=env,
                             capture_output=True, text=True, timeout=120)
        self.assertEqual(got.returncode, 0, got.stdout + got.stderr)
        self.assertIn("judged once, at the tip", got.stdout)
        self.assertEqual(self._fetch_lines(log_file), [], f"expected 0 fetches when tip is in alternates: {self._fetch_lines(log_file)}")

    def test_shallow_checkout_uses_progressive_depth_not_1000(self):
        # Build >55 commits of history so --depth=50 in required_base keeps the repo shallow
        # (matching Blacksmith shallow depth-1 clones of manaflow-ai/cmux).
        git(self.work, "checkout", "-q", "-B", "deep-base", self.recorded)
        for i in range(55):
            (self.work / "a.yml").write_text(f"a-{i}\n")
            git(self.work, "commit", "-qam", f"base-{i}")
        deep_recorded = git(self.work, "rev-parse", "HEAD")
        git(self.work, "push", "-q", "-f", "origin", "HEAD:feat-cmux-next")
        # PR branch from deep_recorded
        git(self.work, "checkout", "-q", "-B", "pr-shallow", deep_recorded)
        (self.work / "b.txt").write_text("b\n")
        git(self.work, "add", "-A")
        git(self.work, "commit", "-qm", "pr-shallow")
        git(self.work, "push", "-q", "origin", "HEAD:refs/heads/pr-shallow")
        # Advance feat-cmux-next by 1 commit fixing the base red
        git(self.work, "checkout", "-q", "-B", "fix-deep", deep_recorded)
        (self.work / "listed.txt").write_text("a.yml\n")
        git(self.work, "commit", "-qam", "fix-deep")
        git(self.work, "push", "-q", "origin", "HEAD:feat-cmux-next")

        shallow = self.dir / "shallow-work"
        git(self.dir, "clone", "-q", "--depth=1", "--branch", "pr-shallow", "file://" + str(self.origin), str(shallow))
        self.assertEqual(git(shallow, "rev-parse", "--is-shallow-repository"), "true")
        log_file = self.dir / "shallow-fetch.log"
        env = dict(os.environ, CMUX_CI_STEP_KEY="test", PATH=self._make_git_spy(log_file))
        got = subprocess.run(["bash", str(SCRIPT), "land-gates", deep_recorded], cwd=shallow, env=env,
                             capture_output=True, text=True, timeout=120)
        self.assertEqual(got.returncode, 0, got.stdout + got.stderr)
        self.assertIn("judged once, at the tip", got.stdout)
        fetches = self._fetch_lines(log_file)
        self.assertTrue(fetches)
        for line in fetches:
            self.assertNotIn("--depth=1000", line, f"shallow fetch escalated unnecessarily to --depth=1000: {line}")
            self.assertNotIn("--unshallow", line, f"shallow fetch escalated unnecessarily to --unshallow: {line}")
        self.assertTrue(
            any(f"--negotiation-tip={deep_recorded}" in line and "--depth=" not in line for line in fetches),
            f"expected negotiated delta fetch without --depth truncation in {fetches}",
        )
        self.assertEqual(git(shallow, "rev-parse", "--is-shallow-repository"), "true")

    def test_shallow_checkout_fetches_moved_tip_without_retruncating_merge_base(self):
        git(self.work, "checkout", "-q", "-B", "feat-cmux-next", self.recorded)
        for i in range(6):
            (self.work / f"base-{i}.txt").write_text(f"{i}\n")
            git(self.work, "add", f"base-{i}.txt")
            git(self.work, "commit", "-qm", f"base {i}")
        recorded_after = git(self.work, "rev-parse", "HEAD")
        git(self.work, "push", "-q", "origin", "HEAD:feat-cmux-next")
        git(self.work, "checkout", "-q", "-B", "pr-shallow", self.recorded)
        (self.work / "pr-shallow.txt").write_text("ok\n")
        git(self.work, "add", "pr-shallow.txt")
        git(self.work, "commit", "-qm", "pr shallow")
        pr_head = git(self.work, "rev-parse", "HEAD")
        git(self.work, "push", "-q", "origin", "HEAD:refs/heads/pr-shallow")
        git(self.work, "checkout", "-q", "-B", "feat-cmux-next", recorded_after)
        (self.work / "listed.txt").write_text("a.yml\n")
        git(self.work, "commit", "-qam", "fix on tip")
        for i in range(3):
            (self.work / f"tip-{i}.txt").write_text(f"{i}\n")
            git(self.work, "add", f"tip-{i}.txt")
            git(self.work, "commit", "-qm", f"tip {i}")
        git(self.work, "push", "-q", "origin", "HEAD:feat-cmux-next")
        git(self.origin, "config", "uploadpack.allowAnySHA1InWant", "true")

        shallow = self.dir / "shallow-work"
        git(self.dir, "init", "-q", str(shallow))
        git(shallow, "remote", "add", "origin", self.origin.as_uri())
        git(shallow, "fetch", "-q", "--depth=1", "origin", pr_head)
        git(shallow, "checkout", "-q", "--detach", "FETCH_HEAD")
        self.assertEqual(git(shallow, "rev-parse", "--is-shallow-repository"), "true")

        log_file = self.dir / "shallow-fetch.log"
        env = dict(os.environ, CMUX_CI_STEP_KEY="test", PATH=self._make_git_spy(log_file))
        got = subprocess.run(["bash", str(SCRIPT), "land-gates", recorded_after], cwd=shallow, env=env,
                             capture_output=True, text=True, timeout=120)
        self.assertEqual(got.returncode, 0, got.stdout + got.stderr)
        self.assertIn("judged once, at the tip", got.stdout)
        fetches = self._fetch_lines(log_file)
        self.assertFalse(any("--unshallow" in line for line in fetches), f"unexpected --unshallow: {fetches}")
        self.assertFalse(any("--depth=25" in line for line in fetches), f"unexpected --depth=25 truncation: {fetches}")


if __name__ == "__main__":
    unittest.main()
