#!/usr/bin/env python3
"""scripts/cmux-next/loop.py: which rung a change takes, the slot choice, and the working-tree snapshot."""
import importlib.util
import os
import subprocess
import tempfile
import unittest

ROOT = os.path.realpath(os.path.join(os.path.dirname(__file__), ".."))
spec = importlib.util.spec_from_file_location("loop", os.path.join(ROOT, "scripts", "cmux-next", "loop.py"))
loop = importlib.util.module_from_spec(spec)
spec.loader.exec_module(loop)

APP = "Packages/macOS/CmuxNext/Sources/CmuxNextOnboarding/Views/OnboardingCardView.swift"


class Classify(unittest.TestCase):
    def test_swift_edit_is_live(self):
        self.assertEqual(loop.classify([("M", APP)]), "swift-live")

    def test_new_swift_file_rebuilds(self):
        self.assertEqual(loop.classify([("A", APP.replace("OnboardingCardView", "New"))]), "rebuild")

    def test_non_cmuxnext_swift_rebuilds(self):
        self.assertEqual(loop.classify([("M", "Packages/Shared/CmuxHomeCore/Sources/CmuxHomeCore/A.swift")]), "rebuild")

    def test_rust_only_swaps(self):
        self.assertEqual(loop.classify([("M", "cmux-tui/crates/cmux-tui/src/bin/cmux-tui/identify.rs")]), "rust-swap")

    def test_rust_and_swift_rebuild(self):
        self.assertEqual(loop.classify([("M", APP), ("M", "cmux-tui/crates/a/src/lib.rs")]), "rebuild")

    def test_docs_only_is_none(self):
        self.assertEqual(loop.classify([("M", "docs/cmux-next/warm-loop.md"), ("A", "tests/test_x.py")]), "none")

    def test_docs_beside_swift_stays_live(self):
        self.assertEqual(loop.classify([("M", APP), ("M", "docs/x.md")]), "swift-live")


class Choose(unittest.TestCase):
    def test_free_then_branch_then_load(self):
        slots = [
            {"host": "a", "slot": "a", "ready": True, "busy": True, "branch": "x", "load": [1]},
            {"host": "b", "slot": "a", "ready": True, "busy": False, "branch": "y", "load": [2]},
            {"host": "c", "slot": "a", "ready": True, "busy": False, "branch": "x", "load": [9]},
            {"host": "d", "slot": "a", "ready": False, "busy": False, "branch": "x", "load": [0]},
        ]
        self.assertEqual(loop.choose(slots, "x")["host"], "c")
        self.assertEqual(loop.choose(slots, "z")["host"], "b")
        self.assertIsNone(loop.choose([], "x"))


class Snapshot(unittest.TestCase):
    def git(self, repo, *args):
        return subprocess.run(["git", "-C", repo, *args], check=True, capture_output=True, text=True).stdout.strip()

    def test_clean_is_head_and_dirty_carries_untracked(self):
        with tempfile.TemporaryDirectory() as repo:
            self.git(repo, "init", "-q")
            self.git(repo, "config", "user.email", "t@example.com")
            self.git(repo, "config", "user.name", "t")
            for name in ("a.txt", "b.txt"):
                with open(os.path.join(repo, name), "w") as f:
                    f.write(name)
            self.git(repo, "add", ".")
            self.git(repo, "commit", "-qm", "base")
            head = self.git(repo, "rev-parse", "HEAD")
            self.assertEqual(loop.snapshot_commit(loop.Path(repo)), head)
            with open(os.path.join(repo, "a.txt"), "w") as f:
                f.write("edited")
            with open(os.path.join(repo, "new.txt"), "w") as f:
                f.write("new")
            snap = loop.snapshot_commit(loop.Path(repo))
            self.assertNotEqual(snap, head)
            self.assertEqual(self.git(repo, "show", f"{snap}:a.txt"), "edited")
            self.assertEqual(self.git(repo, "show", f"{snap}:new.txt"), "new")
            self.assertEqual(self.git(repo, "show", f"{snap}:b.txt"), "b.txt")
            # The real index is untouched.
            self.assertIn("?? new.txt", self.git(repo, "status", "--porcelain"))

    def test_sparse_checkout_keeps_absent_files(self):
        with tempfile.TemporaryDirectory() as repo:
            self.git(repo, "init", "-q")
            self.git(repo, "config", "user.email", "t@example.com")
            self.git(repo, "config", "user.name", "t")
            os.makedirs(os.path.join(repo, "in"))
            os.makedirs(os.path.join(repo, "out"))
            for name in ("in/a.txt", "out/b.txt"):
                with open(os.path.join(repo, name), "w") as f:
                    f.write(name)
            self.git(repo, "add", ".")
            self.git(repo, "commit", "-qm", "base")
            self.git(repo, "sparse-checkout", "set", "in")
            with open(os.path.join(repo, "in/a.txt"), "w") as f:
                f.write("edited")
            snap = loop.snapshot_commit(loop.Path(repo))
            self.assertEqual(self.git(repo, "show", f"{snap}:out/b.txt"), "out/b.txt")
            self.assertEqual(self.git(repo, "show", f"{snap}:in/a.txt"), "edited")


if __name__ == "__main__":
    unittest.main()
