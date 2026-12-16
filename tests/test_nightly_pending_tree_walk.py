"""Pending-tree candidate walk: exact contiguous keys, oldest first, bounded processes."""

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/ci/nightly-steps/resolve-tree-pending.sh"
FAKE_KEY = '''import os
import subprocess
import sys


def git(*args):
    return subprocess.check_output(["git", *args], text=True).strip()


def tree_key(revision, version="v2"):
    assert version == "v2"
    with open(os.environ["KEY_CALLS"], "a") as log:
        log.write(f"{os.getpid()} {git('rev-parse', revision)}\\n")
    return git("rev-parse", f"{revision}:payload")


if __name__ == "__main__":
    assert sys.argv[1:3] == ["--version", "v2"]
    print(tree_key(sys.argv[3]))
'''


class PendingTreeWalkTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.git("init", "-q")
        self.git("config", "user.name", "Fixture")
        self.git("config", "user.email", "fixture@example.invalid")
        self.git("config", "core.hooksPath", "/dev/null")
        (self.root / "scripts/ci").mkdir(parents=True)
        (self.root / "scripts/ci/cmux_tui_tree_key.py").write_text(FAKE_KEY)
        (self.root / "scripts/cmux-next").mkdir()
        (self.root / "scripts/cmux-next/pin-cmux-tui.sh").write_text('exit "${VERIFY_RC:-1}"\n')

    def git(self, *args):
        return subprocess.check_output(["git", *args], cwd=self.root, text=True).strip()

    def commit(self, payload):
        path = self.root / "payload"
        if payload is None:
            path.unlink(missing_ok=True)
        else:
            path.write_text(payload)
        self.git("add", "-A")
        self.git("commit", "--allow-empty", "-qm", "fixture")
        return self.git("rev-parse", "HEAD")

    def resolve(self, **overrides):
        env = {**os.environ, "TIP_SHA": self.git("rev-parse", "HEAD"),
               "TRACK": "nightly-next", "GITHUB_REF": "refs/heads/nightly-next",
               "NIGHTLY_COMPILE_ARCHS": "arm64", "CMUX_TUI_TREE_REQUIRE_X86_64": "0",
               "VERIFY_RC": "1", "GITHUB_OUTPUT": str(self.root / "out"),
               "GITHUB_STEP_SUMMARY": str(self.root / "summary"),
               "KEY_CALLS": str(self.root / "calls"), **overrides}
        subprocess.run(["bash", str(SCRIPT)], cwd=self.root, env=env,
                              capture_output=True, text=True, check=True, stdin=subprocess.DEVNULL, timeout=300)
        result = dict(line.split("=", 1) for line in (self.root / "out").read_text().splitlines())
        calls = [line.split() for line in (self.root / "calls").read_text().splitlines()]
        return result, calls

    def test_long_same_key_walk_uses_one_ancestry_process(self):
        commits = [self.commit("same") for _ in range(42)]
        result, calls = self.resolve()
        self.assertEqual(result["candidates"].split(), commits[-40:])
        self.assertEqual(result["source_commit"], commits[-1])
        self.assertEqual(result["fallback"], "")
        self.assertEqual([sha for _, sha in calls], list(reversed(commits[-40:])))
        self.assertEqual(len({pid for pid, _ in calls}), 2)

    def test_stops_at_first_different_key(self):
        self.commit("same")
        different = self.commit("different")
        first = self.commit("same")
        tip = self.commit("same")
        result, calls = self.resolve()
        self.assertEqual(result["candidates"].split(), [first, tip])
        self.assertEqual([sha for _, sha in calls], [tip, first, different])

    def test_failed_key_keeps_only_verified_prefix(self):
        self.commit("same")
        absent = self.commit(None)
        tip = self.commit("same")
        result, calls = self.resolve(VERIFY_RC="2")
        self.assertEqual(result["candidates"], tip)
        self.assertEqual([sha for _, sha in calls], [tip, absent])
        self.assertEqual(result["tree_pending"], "true")

    def test_published_tip_skips_walk(self):
        tip = self.commit("same")
        result, calls = self.resolve(VERIFY_RC="0")
        self.assertEqual(result, {"tree_pending": "false"})
        self.assertEqual([sha for _, sha in calls], [tip])

    def test_intel_rc_dry_run_skips_walk(self):
        tip = self.commit("same")
        result, calls = self.resolve(TRACK="rc", GITHUB_REF="refs/heads/rc-dry/fixture")
        self.assertEqual(result, {"tree_pending": "false"})
        self.assertEqual([sha for _, sha in calls], [tip])


if __name__ == "__main__":
    unittest.main()
