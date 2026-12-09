"""cmux-next-ios-sim.sh's listperf base worktree survives a step killed before its EXIT trap ran (hermetic).

2026-12-03, an AWS Mac's step-warm/slot-2: listperf step 8998954a was killed on cancel (SIGKILL), so its EXIT trap
never removed $work/base-src. The next checkout cleared the folder but left the worktree registered, and the next
listperf (ad817338) failed `git worktree add`: "is a missing but already registered worktree". The script now
removes and prunes a stale base-src before it adds the worktree again.
"""
from pathlib import Path
import subprocess
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/ci/cmux-next-ios-sim.sh"


def add_block():
    """The script's lines from the stale-registration cleanup through its `git worktree add` of base-src."""
    script = SCRIPT.read_text()
    end = script.index('git worktree add --quiet --detach "$base_src" "$listperf_base" || exit 1')
    start = script.rindex('git worktree remove --force "$base_src"', 0, end)
    end = script.index("\n", end)
    return script[start:end]


def git(cwd, *args):
    return subprocess.run(["git", "-C", str(cwd), *args], check=True, capture_output=True, text=True).stdout


class BaseWorktreeTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="cmux-ios-sim-base-wt-")
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name) / "wsrc"
        self.root.mkdir()
        git(self.root, "init", "-q")
        git(self.root, "-c", "user.email=t@example.com", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "base")
        self.base = git(self.root, "rev-parse", "HEAD").strip()
        self.work = self.root / ".build" / "ios-sim"
        self.work.mkdir(parents=True)
        self.base_src = self.work / "base-src"

    def add(self):
        script = 'set -e\nbase_src="$1"\nlistperf_base="$2"\n' + add_block() + "\n"
        return subprocess.run(["bash", "-c", script, "add", str(self.base_src), self.base],
                              cwd=self.root, capture_output=True, text=True, stdin=subprocess.DEVNULL)

    def assert_added(self, result):
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue((self.base_src / ".git").exists())
        self.assertIn(str(self.base_src), git(self.root, "worktree", "list"))

    def test_a_missing_but_registered_base_src_is_added_again(self):
        git(self.root, "worktree", "add", "--quiet", "--detach", str(self.base_src), self.base)
        subprocess.run(["rm", "-rf", str(self.base_src)], check=True)  # the next checkout cleared .build
        plain = subprocess.run(["git", "-C", str(self.root), "worktree", "add", "--quiet", "--detach",
                                str(self.base_src), self.base], capture_output=True, text=True)
        self.assertNotEqual(plain.returncode, 0)
        self.assertIn("missing but already registered worktree", plain.stderr)
        self.assert_added(self.add())

    def test_a_base_src_left_in_place_is_replaced(self):
        git(self.root, "worktree", "add", "--quiet", "--detach", str(self.base_src), self.base)
        (self.base_src / "leftover").write_text("x")
        self.assert_added(self.add())
        self.assertFalse((self.base_src / "leftover").exists())

    def test_a_clean_slot_adds_it(self):
        self.assert_added(self.add())


if __name__ == "__main__":
    unittest.main()
