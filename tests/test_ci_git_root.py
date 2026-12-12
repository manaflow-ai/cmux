#!/usr/bin/env python3
"""scripts/ci/git_root.py: a commit read from git objects answers like the same tree extracted to disk.

The CI selectors (choose_ci_suite.py, reverse_test_impact.py) take a root; a caller replaying many commits used to
extract a tree of thousands of files per commit, one fseventsd event each. `--head` reads the commit's objects instead.
"""

from __future__ import annotations

import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))

import reverse_test_impact as rti  # noqa: E402
from git_root import GitRoot  # noqa: E402

FILES = {
    "cmuxTests/AlphaTests.swift": "import XCTest\nfinal class AlphaTests: XCTestCase {}\n",
    "cmuxTests/sub/BetaTests.swift": "import XCTest\nfinal class BetaTests: XCTestCase {}\n",
    "cmuxUITests/UiTests.swift": "final class UiTests {}\n",
    "Sources/App.swift": "struct App {}\n",
    ".github/workflows/ci-macos.yml": "name: CI macOS\n",
    "README.md": "x\n",
}


class GitRootTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.repo = Path(self.tmp.name) / "repo"
        self.repo.mkdir()
        env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t",
               "GIT_COMMITTER_EMAIL": "t@t"}
        for rel, text in FILES.items():
            (self.repo / rel).parent.mkdir(parents=True, exist_ok=True)
            (self.repo / rel).write_text(text, encoding="utf-8")
        for args in (["init", "-q"], ["add", "-A"], ["commit", "-qm", "x"]):
            subprocess.run(["git", "-C", str(self.repo), *args], check=True, capture_output=True, env=env)
        # A later commit the working tree no longer shows: the root reads the commit, not the folder.
        (self.repo / "cmuxTests/AlphaTests.swift").write_text("changed\n", encoding="utf-8")
        self.git_root = GitRoot(str(self.repo), "HEAD")

    def test_it_answers_as_the_tree_on_disk_does(self):
        disk = self.repo
        for rel in ("cmuxTests", "cmuxTests/sub", "Sources/App.swift", "README.md", "missing", "cmuxTests/missing.swift"):
            self.assertEqual((self.git_root / rel).is_dir(), (disk / rel).is_dir(), rel)
            self.assertEqual((self.git_root / rel).is_file(), (disk / rel).is_file(), rel)
            self.assertEqual((self.git_root / rel).exists(), (disk / rel).exists(), rel)
        for folder, pattern in (("cmuxTests", "**/*.swift"), ("cmuxUITests", "**/*.swift"), ("Sources", "*.swift")):
            got = [p.relative_to(self.git_root).as_posix() for p in (self.git_root / folder).glob(pattern)]
            want = [p.relative_to(disk).as_posix() for p in sorted((disk / folder).glob(pattern))]
            self.assertEqual(got, want, (folder, pattern))
        got = [p.relative_to(self.git_root).as_posix() for p in (self.git_root / "cmuxUITests").rglob("*.swift")]
        self.assertEqual(got, ["cmuxUITests/UiTests.swift"])
        self.assertEqual((self.git_root / ".github/workflows/ci-macos.yml").read_text(encoding="utf-8"),
                         "name: CI macOS\n")

    def test_it_reads_the_commit_not_the_folder(self):
        text = (self.git_root / "cmuxTests/AlphaTests.swift").read_text(encoding="utf-8")
        self.assertIn("AlphaTests: XCTestCase", text)

    def test_reverse_test_impact_reads_the_same_files_from_either(self):
        subprocess.run(["git", "-C", str(self.repo), "checkout", "-q", "--", "."], check=True)
        with tempfile.TemporaryDirectory() as scratch:
            rti.extract_revision(self.repo, "HEAD", Path(scratch))
            self.assertEqual(rti.read_root(self.git_root), rti.read_root(Path(scratch)))

    def test_it_writes_nothing(self):
        before = sorted(p for p in Path(self.tmp.name).rglob("*"))
        list((self.git_root / "cmuxTests").glob("**/*.swift"))
        (self.git_root / "Sources/App.swift").read_text(encoding="utf-8")
        self.assertEqual(sorted(p for p in Path(self.tmp.name).rglob("*")), before)


if __name__ == "__main__":
    unittest.main()
