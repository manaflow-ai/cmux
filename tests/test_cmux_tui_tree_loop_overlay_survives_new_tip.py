"""The tree loop's pass survives a tip that changed a file the ci-stable overlay laid.

The pass lays ci-stable's scripts/ci over its checkout (RFD 0284), so those files are local changes. Run
49438980843 (2026-12-15) then switched the worktree to a newer tip that had changed two of them (#83850) and died
on "Your local changes ... would be overwritten by checkout". The key script reads the tip's tree from git
objects, so the pass keys the fetched tip without moving the worktree.

Run: python3 tests/test_cmux_tui_tree_loop_overlay_survives_new_tip.py
"""
from __future__ import annotations

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/cmux-tui-tree-loop.yml"


def keying_prefix() -> str:
    job = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))["jobs"]["pass"]
    script = next(str(s["run"]) for s in job["steps"] if "gh workflow run" in str(s.get("run", "")))
    end = script.index("base=https://files.cmux.com")
    return script[:end] + 'echo "KEY=$key"\n'


def git(cwd: Path, *args: str) -> str:
    env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t",
           "GIT_COMMITTER_EMAIL": "t@t", "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
    return subprocess.run(["git", *args], cwd=cwd, env=env, check=True, capture_output=True, text=True).stdout.strip()


class TreeLoopOverlaySurvivesNewTip(unittest.TestCase):
    def test_new_tip_changing_an_overlaid_file_still_keys(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            origin = base / "origin"
            origin.mkdir()
            git(origin, "init", "-q", "-b", "feat-cmux-next")
            key_script = origin / "scripts/ci/cmux_tui_tree_key.py"
            key_script.parent.mkdir(parents=True)
            key_script.write_text("import subprocess, sys\n"
                                  "print(subprocess.check_output(['git', 'rev-parse', sys.argv[1] + '^{tree}'],"
                                  " text=True).strip())\n")
            overlaid = origin / "scripts/ci/focused_tests.py"
            overlaid.write_text("checkout = 1\n")
            git(origin, "add", "-A")
            git(origin, "commit", "-q", "-m", "first")

            work = base / "work"
            git(base, "clone", "-q", "--branch", "feat-cmux-next", str(origin), str(work))
            # The ci-stable overlay: the checkout's own copy is replaced in place.
            (work / "scripts/ci/focused_tests.py").write_text("ci_stable = 1\n")

            # A newer tip lands before the pass fetches, changing the overlaid file.
            overlaid.write_text("checkout = 2\n")
            git(origin, "commit", "-q", "-am", "newer tip")
            tip = git(origin, "rev-parse", "HEAD")
            tree = git(origin, "rev-parse", "HEAD^{tree}")

            done = subprocess.run(["bash", "-c", keying_prefix()], cwd=work, capture_output=True, text=True,
                                  env={**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"})
            self.assertEqual(done.returncode, 0, done.stderr)
            self.assertIn(f"KEY={tree}", done.stdout, f"the pass must key the fetched tip {tip}")
            self.assertEqual((work / "scripts/ci/focused_tests.py").read_text(), "ci_stable = 1\n",
                             "the overlaid ci-stable copy must stay in place")


if __name__ == "__main__":
    unittest.main()
