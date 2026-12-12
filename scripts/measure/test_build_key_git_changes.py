#!/usr/bin/env python3
"""Real Git fixtures for immutable replay change inputs."""
import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

SCRIPT = Path(__file__).with_name("build-key-git-changes.py")
spec = importlib.util.spec_from_file_location("git_changes", SCRIPT)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)


class GitChangesTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.repo = Path(self.tmp.name)
        self.git("init", "-q")
        self.git("config", "user.name", "Fixture")
        self.git("config", "user.email", "fixture@example.invalid")
        self.git("config", "commit.gpgsign", "false")
        (self.repo / "nested").mkdir()
        (self.repo / "nested" / "a.rs").write_text("one\n")
        (self.repo / "old.rs").write_text("old\n")
        (self.repo / "Cargo.toml").write_text("[workspace]\n")
        self.base = self.commit()

    def git(self, *args):
        return subprocess.check_output(["git", "-C", str(self.repo), *args], stderr=subprocess.PIPE).decode().strip()

    def commit(self):
        self.git("add", "-A")
        self.git("commit", "-qm", "fixture", "--allow-empty")
        return self.git("rev-parse", "HEAD")

    def test_exact_tree_and_dirty_checkout_are_separate(self):
        path = self.repo / "nested" / "a.rs"
        path.write_text("two\n")
        target = self.commit()
        path.write_text("dirty\n")
        (self.repo / "untracked.rs").write_text("dirty\n")
        result = mod.compare(self.repo / "nested", self.base, target)
        self.assertEqual(result["changes"], ["$ROOT/nested/a.rs"])
        self.assertEqual(result["graph_change_hints"], [])
        self.assertEqual(result["baseline_commit"], self.base)
        self.assertEqual(result["target_commit"], target)
        self.assertEqual(path.read_text(), "dirty\n")
        self.assertEqual(mod.compare(self.repo, target, target)["changes"], [])

    def test_rename_deletion_and_unusual_paths(self):
        (self.repo / "old.rs").rename(self.repo / "new name\n雪.rs")
        (self.repo / "nested" / "a.rs").unlink()
        target = self.commit()
        changes = mod.compare(self.repo, self.base, target)["changes"]
        self.assertEqual(changes, ["$ROOT/nested/a.rs", "$ROOT/new name\n雪.rs", "$ROOT/old.rs"])

    def test_manifest_and_gitlink_are_hints(self):
        (self.repo / "Cargo.toml").write_text("[workspace]\nresolver = \"2\"\n")
        first = self.commit()
        self.git("update-index", "--add", "--cacheinfo", "160000," + self.base + ",vendor")
        self.git("commit", "-qm", "gitlink")
        target = self.git("rev-parse", "HEAD")
        result = mod.compare(self.repo, self.base, target)
        self.assertEqual(result["graph_change_hints"], ["$ROOT/Cargo.toml", "$ROOT/vendor"])
        self.assertEqual(mod.compare(self.repo, first, target)["changes"], ["$ROOT/vendor"])

    def test_cli_replay_compatible_and_fail_closed(self):
        (self.repo / "nested" / "a.rs").write_text("two\n")
        target = self.commit()
        cmd = [sys.executable, str(SCRIPT), self.base, target, "--repo", str(self.repo)]
        result = subprocess.run(cmd, check=True, capture_output=True, text=True)
        self.assertEqual(json.loads(result.stdout), ["$ROOT/nested/a.rs"])
        result = subprocess.run(cmd + ["--report"], check=True, capture_output=True, text=True)
        self.assertEqual(json.loads(result.stdout)["target_commit"], target)
        cmd[2] = "missing-commit"
        result = subprocess.run(cmd, capture_output=True, text=True)
        self.assertEqual((result.returncode, result.stdout), (2, ""))


if __name__ == "__main__":
    unittest.main()
