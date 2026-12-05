#!/usr/bin/env python3
"""prepush-gate.py pr_only_refusal: a push that updates manaflow-ai/cmux's feat-cmux-next is refused before any check
runs, with the pull request procedure. Lawrence, 2026-12-03: "from now on, we can no longer push to feat-cmux-next, we
must do PRs properly and have dev builds for me to dogfood."

  python3 scripts/cmux-next/tests/test_prepush_pr_only.py
"""
from __future__ import annotations

import importlib.util
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

# tests/git_fixture_env.py turns off git's background maintenance in temp repos.
_git_fixture_env = importlib.util.spec_from_file_location(
    "git_fixture_env",
    os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "..", "tests", "git_fixture_env.py"),
)
git_fixture_env = importlib.util.module_from_spec(_git_fixture_env)
_git_fixture_env.loader.exec_module(git_fixture_env)

HERE = Path(__file__).resolve().parent
SPEC = importlib.util.spec_from_file_location("prepush_gate", HERE.parent / "prepush-gate.py")
assert SPEC and SPEC.loader
gate = importlib.util.module_from_spec(SPEC)
sys.modules["prepush_gate"] = gate
SPEC.loader.exec_module(gate)

SHA = "0123456789abcdef0123456789abcdef01234567"
ZERO = "0" * 40


class PROnlyTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.repo = Path(self.tmp.name)
        subprocess.run(["git", "init", "-q", str(self.repo)], check=True)
        for name, url in {"canonical": "https://github.com/manaflow-ai/cmux.git",
                          "ssh": "git@github.com:manaflow-ai/cmux.git",
                          "fork": "https://github.com/someone/cmux.git",
                          "hq": "https://github.com/manaflow-ai/cmuxterm-hq.git"}.items():
            subprocess.run(["git", "-C", str(self.repo), "remote", "add", name, url], check=True)

    def tearDown(self):
        self.tmp.cleanup()

    def refused(self, remote: str, remote_ref: str, local_sha: str = SHA) -> bool:
        line = f"refs/heads/topic {local_sha} {remote_ref} {ZERO}"
        return bool(gate.pr_only_refusal(self.repo, [line], remote))

    def test_a_push_to_the_canonical_feat_cmux_next_is_refused_with_the_pr_procedure(self):
        for remote in ("canonical", "ssh", "https://github.com/manaflow-ai/cmux", "git@github.com:manaflow-ai/cmux.git"):
            self.assertTrue(self.refused(remote, "refs/heads/feat-cmux-next"), remote)
        message = gate.pr_only_refusal(self.repo, [f"HEAD {SHA} refs/heads/feat-cmux-next {ZERO}"], "canonical")
        self.assertIn("gh pr create --repo manaflow-ai/cmux --base feat-cmux-next", message)
        self.assertIn("Dev build", message)

    def test_a_branch_a_fork_another_repo_or_a_delete_goes_on(self):
        self.assertFalse(self.refused("canonical", "refs/heads/my-task"))
        self.assertFalse(self.refused("canonical", "refs/heads/feat-cmux-next-my-task"))
        self.assertFalse(self.refused("fork", "refs/heads/feat-cmux-next"))
        self.assertFalse(self.refused("hq", "refs/heads/feat-cmux-next"))
        self.assertFalse(self.refused("/tmp/some/origin.git", "refs/heads/feat-cmux-next"))
        self.assertFalse(self.refused("no-such-remote", "refs/heads/feat-cmux-next"))
        self.assertFalse(self.refused("canonical", "refs/heads/feat-cmux-next", local_sha=ZERO))
        self.assertFalse(gate.pr_only_refusal(self.repo, ["garbage"], "canonical"))


if __name__ == "__main__":
    unittest.main()
