"""host.sh's submodule_at_gitlink puts a submodule at the superproject's gitlink, or fails loudly.

A pair (2026-12-12): `git submodule update --init --depth 1 ghostty-next` exited 0 and left ghostty-next at eec9bac4
while the tip's gitlink was 75b1fa09, so every pair build failed for three days. This test makes `git submodule
update` a silent no-op (submodule.sub.update=none) and checks that the function still lands on the gitlink by fetching
the sha by name, and that a gitlink the remote does not have fails with a message.
"""
from __future__ import annotations

import os
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
HOST_SH = ROOT / "scripts" / "ios-live" / "host.sh"


def function_source(name: str) -> str:
    text = HOST_SH.read_text(encoding="utf-8")
    m = re.search(rf"^{name}\(\) {{\n.*?^}}\n", text, re.S | re.M)
    assert m, f"{name} not in host.sh"
    return m.group(0)


ENV = dict(os.environ, GIT_CONFIG_NOSYSTEM="1", GIT_AUTHOR_NAME="t", GIT_AUTHOR_EMAIL="t@t", GIT_COMMITTER_NAME="t",
           GIT_COMMITTER_EMAIL="t@t", GIT_CONFIG_COUNT="1", GIT_CONFIG_KEY_0="protocol.file.allow",
           GIT_CONFIG_VALUE_0="always")


def git(cwd: Path, *args: str) -> str:
    return subprocess.run(["git", *args], cwd=cwd, env=ENV, check=True, capture_output=True, text=True).stdout.strip()


class SubmoduleAtGitlinkTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.up = self.tmp / "up"
        self.up.mkdir()
        git(self.up, "init", "-q", "-b", "main")
        git(self.up, "config", "uploadpack.allowAnySHA1InWant", "true")
        (self.up / "f").write_text("a\n")
        git(self.up, "add", "f")
        git(self.up, "commit", "-q", "-m", "a")
        self.old = git(self.up, "rev-parse", "HEAD")
        self.sup = self.tmp / "sup"
        self.sup.mkdir()
        git(self.sup, "init", "-q", "-b", "main")
        git(self.sup, "submodule", "add", "-q", self.up.as_uri(), "sub")
        git(self.sup, "commit", "-q", "-m", "sub at a")
        # The upstream moves on and the superproject's gitlink follows; the checked-out submodule stays at a.
        (self.up / "f").write_text("b\n")
        git(self.up, "commit", "-q", "-am", "b")
        self.new = git(self.up, "rev-parse", "HEAD")
        git(self.sup, "update-index", "--cacheinfo", f"160000,{self.new},sub")
        git(self.sup, "commit", "-q", "-m", "sub at b")
        # The class: `git submodule update` exits 0 and moves nothing.
        git(self.sup, "config", "submodule.sub.update", "none")
        self.assertEqual(git(self.sup / "sub", "rev-parse", "HEAD"), self.old)

    def run_fn(self) -> subprocess.CompletedProcess:
        script = function_source("submodule_at_gitlink") + "\nsubmodule_at_gitlink sub\n"
        return subprocess.run(["bash", "-c", script], cwd=self.sup, env=ENV, capture_output=True, text=True)

    def test_silent_noop_update_is_caught_and_fetched_by_sha(self) -> None:
        done = self.run_fn()
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("fetching it by name", done.stderr)
        self.assertEqual(git(self.sup / "sub", "rev-parse", "HEAD"), self.new)
        self.assertEqual(git(self.sup, "status", "--short"), "")

    def test_at_gitlink_already_is_quiet(self) -> None:
        self.assertEqual(self.run_fn().returncode, 0)
        done = self.run_fn()
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertNotIn("fetching", done.stderr)

    def test_gitlink_the_remote_lacks_fails_loudly(self) -> None:
        git(self.sup, "update-index", "--cacheinfo", f"160000,{'1' * 40},sub")
        done = self.run_fn()
        self.assertNotEqual(done.returncode, 0)
        self.assertIn("could not fetch", done.stderr)
        self.assertEqual(git(self.sup / "sub", "rev-parse", "HEAD"), self.old)


if __name__ == "__main__":
    unittest.main()
