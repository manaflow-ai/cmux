#!/usr/bin/env python3
"""Affected-test discovery keeps Git path records intact, including quoted paths."""

from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import affected_tests  # noqa: E402


class AffectedGitPaths(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.git("init", "-q")

    def git(self, *args):
        return subprocess.run(["git", "-C", str(self.root), *args],
                              check=True, capture_output=True)

    def write(self, path, content):
        target = self.root / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(content, encoding="utf-8")

    def stage(self):
        self.git("add", "-A")

    def test_git_records_preserve_whitespace_and_non_ascii_names(self):
        names = ["tests/test space.py", "tests/test_普通.py", "tests/test\tname.py",
                 "tests/test\nname.py", "tests/test\rname.py", 'tests/test"quote.py']
        for name in names:
            self.write(name, "needle\n")
        self.stage()
        self.assertCountEqual(affected_tests.git_path_records(
            self.root, "grep", "-l", "-z", "-F", "needle", "--", "tests"), names)
        self.assertCountEqual(affected_tests.git_path_records(
            self.root, "diff", "--cached", "--name-only", "-z"), names)
        self.assertEqual(affected_tests.git_path_records(
            self.root, "grep", "-l", "-z", "-F", "absent", "--", "tests", check=False), [])

    def test_named_document_tests_keep_complete_paths(self):
        swift = "Packages/My Package/Tests/ExampleTests/case space.swift"
        web = "webviews/test/case space.test.ts"
        python = "tests/test_普通.py"
        for path in (swift, web, python):
            self.write(path, "fixture-data.md\n")
        self.stage()
        self.assertEqual(affected_tests.tests_naming(self.root, ["docs/fixture-data.md"]),
                         ({"Packages/My Package": ["ExampleTests"]}, ["test/case space.test.ts"], [python]))

    def test_web_app_reason_keeps_the_matching_test_path(self):
        path = "web/tests/a test.ts"
        self.write(path, "fixture-data.md\n")
        self.stage()
        self.assertEqual(affected_tests.web_app_reached(self.root, ["docs/fixture-data.md"]), [path])

    def test_rust_reference_can_read_a_source_with_spaces(self):
        self.write("docs/fixture-data.md", "fixture\n")
        self.write("cmux-tui/crates/demo/src/a b.rs",
                   'const DOC: &str = include_str!("../../../../docs/fixture-data.md");\n')
        self.stage()
        self.assertIn("docs/fixture-data.md", affected_tests.rust_references(self.root))


if __name__ == "__main__":
    unittest.main()
