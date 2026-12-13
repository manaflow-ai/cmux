"""setup-cmux-tui-rust fetches the .gitignore blobs a sparse, blobless checkout skipped.

Cargo's gix walk reads a skip-worktree .gitignore from the object store when it meets an untracked
directory (the in-tree target/), and a blobless checkout never fetched it: every fresh sparse checkout
failed "Failed to update the excludes stack to see if a path is excluded" (nightly rust helpers,
2026-12-11..13). The step fetches exactly those blobs.
"""

from __future__ import annotations

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
ACTION = ROOT / ".github/actions/setup-cmux-tui-rust"
SCRIPT = ACTION / "sparse-gitignore-blobs.sh"


def git(*args: str, cwd: Path) -> str:
    env = {**os.environ, "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": os.devnull,
           "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t",
           "GIT_COMMITTER_EMAIL": "t@t"}
    return subprocess.run(["git", *args], cwd=cwd, env=env, check=True, capture_output=True, text=True).stdout


def blob_present(repo: Path, rev_path: str) -> bool:
    oid = git("rev-parse", rev_path, cwd=repo).strip()
    env = {**os.environ, "GIT_NO_LAZY_FETCH": "1"}
    out = subprocess.run(["git", "cat-file", "--batch-check"], cwd=repo, env=env, input=oid + "\n",
                         capture_output=True, text=True).stdout
    return "missing" not in out


class SparseGitignoreBlobs(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp())
        src = self.tmp / "src"
        src.mkdir()
        git("init", "-q", "-b", "main", ".", cwd=src)
        (src / ".gitignore").write_text("/target\n")
        (src / "pkg").mkdir()
        (src / "pkg/lib.rs").write_text("\n")
        (src / "other").mkdir()
        (src / "other/.gitignore").write_text("*.tmp\n")
        git("add", "-A", cwd=src)
        git("commit", "-qm", "c", cwd=src)
        git("config", "uploadpack.allowFilter", "true", cwd=src)
        git("config", "uploadpack.allowAnySHA1InWant", "true", cwd=src)
        self.work = self.tmp / "work"
        git("clone", "-q", "--no-checkout", "--filter=blob:none", f"file://{src}", str(self.work), cwd=self.tmp)
        git("config", "core.sparseCheckout", "true", cwd=self.work)
        (self.work / ".git/info/sparse-checkout").write_text("/pkg/\n")
        git("checkout", "-q", "main", cwd=self.work)

    def run_script(self) -> str:
        return subprocess.run(["bash", str(SCRIPT), str(self.work)], check=True, capture_output=True,
                              text=True).stdout

    def test_fetches_the_skipped_gitignore_blobs_once(self) -> None:
        self.assertFalse((self.work / ".gitignore").exists())
        self.assertFalse(blob_present(self.work, "HEAD:.gitignore"))
        self.assertIn("fetched 2 skipped .gitignore blob(s)", self.run_script())
        self.assertTrue(blob_present(self.work, "HEAD:.gitignore"))
        self.assertTrue(blob_present(self.work, "HEAD:other/.gitignore"))
        self.assertFalse((self.work / ".gitignore").exists(), "the sparse set itself is unchanged")
        self.assertIn("all 2 skipped .gitignore blobs present", self.run_script())

    def test_does_nothing_outside_a_sparse_checkout(self) -> None:
        git("config", "core.sparseCheckout", "false", cwd=self.work)
        self.assertEqual(self.run_script(), "")
        self.assertFalse(blob_present(self.work, "HEAD:.gitignore"))

    def test_the_action_runs_it_before_cargo(self) -> None:
        text = (ACTION / "action.yml").read_text()
        self.assertIn("sparse-gitignore-blobs.sh", text)
        self.assertLess(text.index("sparse-gitignore-blobs.sh"), text.index("Install pinned Rust toolchain"))


if __name__ == "__main__":
    unittest.main()
