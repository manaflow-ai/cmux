"""scripts/ci/cmux_tui_client_identity.py: a published cmux-tui client built at another commit with the same
cmux-tui and Ghostty trees is accepted; any other identity is refused. Both workflows that verify a published
client call it (run 46857805735: cloud-chat-proof.yml refused a same-tree build reload-build.yml accepted)."""
from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/cmux_tui_client_identity.py"


def git(repo: Path, *args: str) -> str:
    env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t",
           "GIT_COMMITTER_EMAIL": "t@t", "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_SYSTEM": os.devnull}
    return subprocess.run(["git", "-C", str(repo), *args], check=True, capture_output=True, text=True,
                          env=env).stdout.strip()


def commit(repo: Path, path: str, text: str) -> str:
    f = repo / path
    f.parent.mkdir(parents=True, exist_ok=True)
    f.write_text(text)
    git(repo, "add", "-A")
    git(repo, "commit", "-q", "-m", path)
    return git(repo, "rev-parse", "HEAD")


class ClientIdentityTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.repo = Path(self.tmp.name)
        git(self.repo, "init", "-q")
        self.built = commit(self.repo, "cmux-tui/a.rs", "one")      # the build the client reports
        self.alias = commit(self.repo, "docs/x.md", "doc only")      # same cmux-tui tree: its alias
        self.changed = commit(self.repo, "cmux-tui/a.rs", "two")     # another cmux-tui tree

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def run_script(self, identity: str, client_commit: str, tree_rev: str) -> subprocess.CompletedProcess:
        probe = json.dumps({"build_identity": identity})
        return subprocess.run([sys.executable, "-I", str(SCRIPT), probe, client_commit, tree_rev], cwd=self.repo,
                              capture_output=True, text=True)

    def test_the_commit_itself_is_accepted(self) -> None:
        r = self.run_script(self.alias, self.alias, self.alias)
        self.assertEqual((r.returncode, r.stdout.strip()), (0, self.alias), r.stderr)

    def test_a_same_tree_build_is_accepted_and_named(self) -> None:
        r = self.run_script(self.built, self.alias, self.alias)
        self.assertEqual((r.returncode, r.stdout.strip()), (0, self.built), r.stderr)
        self.assertIn("same cmux-tui and Ghostty trees", r.stderr)

    def test_another_tree_is_refused(self) -> None:
        r = self.run_script(self.built, self.changed, self.changed)
        self.assertEqual(r.returncode, 1)
        self.assertIn("wrong build identity", r.stderr)

    def test_no_identity_is_refused(self) -> None:
        r = self.run_script("", self.alias, self.alias)
        self.assertEqual(r.returncode, 1)

    def test_every_workflow_that_verifies_a_published_client_uses_the_script(self) -> None:
        for wf in ("cloud-chat-proof.yml", "reload-build.yml"):
            text = (ROOT / ".github/workflows" / wf).read_text()
            self.assertIn("scripts/ci/cmux_tui_client_identity.py", text, wf)
            self.assertNotIn('raise SystemExit("published cmux-tui client has the wrong build identity")', text, wf)


if __name__ == "__main__":
    unittest.main()
