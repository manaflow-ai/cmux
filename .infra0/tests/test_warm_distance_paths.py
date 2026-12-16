#!/usr/bin/env python3
"""Real Git cases for exact warm-distance path and interface classification."""
import sys
from pathlib import Path
import subprocess
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/ci/warm_distance.py"
sys.path.insert(0, str(SCRIPT.parent))
import warm_distance as mod  # by name: one module object (tests/test_script_module_loads.py)


class WarmDistancePaths(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.repo = Path(tmp.name)
        self.git("init", "-q")
        self.git("config", "user.name", "Fixture")
        self.git("config", "user.email", "fixture@example.invalid")
        self.git("config", "commit.gpgsign", "false")
        self.git("config", "core.quotePath", "true")
        (self.repo / "Packages").mkdir()
        (self.repo / "Sources").mkdir()
        self.commit()

    def git(self, *args):
        return subprocess.run(["git", "-C", str(self.repo), *args],
                              capture_output=True, check=True, timeout=10).stdout.decode().strip()

    def commit(self):
        self.git("add", "-A")
        self.git("commit", "-qm", "fixture", "--allow-empty")
        return self.git("rev-parse", "HEAD")

    def write(self, path, text):
        (self.repo / path).write_text(text, encoding="utf-8")

    def test_quoted_unicode_and_control_characters_keep_exact_paths(self):
        path = "Packages/雪\r\nInterface.swift"
        hot = "Sources/hot name\t.swift"
        self.write(path, "public struct Before {}\n")
        self.write(hot, "let before = 1\n")
        base = self.commit()
        self.write(path, "public struct After {}\n")
        self.write(hot, "let after = 2\n")
        head = self.commit()
        self.assertEqual(mod.pull_request_files(self.repo, base, fetch=False), ([path, hot], True))
        result = mod.tree_features(self.repo, base, head, [hot])
        self.assertEqual(result, {"app_swift_files": 2, "package_swift_files": 1,
                                  "package_interface": True, "hot_files": [hot]})

    def test_literal_pathspec_avoids_bracket_glob(self):
        path = "Packages/Type[1].swift"
        other = "Packages/Type1.swift"
        self.write(path, "public struct Before {}\n")
        self.write(other, "let value = 1\n")
        base = self.commit()
        self.write(path, "public struct After {}\n")
        head = self.commit()
        self.assertIs(mod.diff_interface(self.repo, base, head, [path]), True)
        self.assertIs(mod.diff_interface(self.repo, base, head, [other]), False)

    def test_subdirectory_uses_repository_relative_names(self):
        path = "Packages/Interface.swift"
        self.write(path, "public struct Before {}\n")
        base = self.commit()
        self.write(path, "public struct After {}\n")
        head = self.commit()
        self.git("config", "diff.relative", "true")
        subdir = self.repo / "Packages"
        self.assertEqual(mod.pull_request_files(subdir, base, fetch=False), ([path], True))
        self.assertEqual(mod.tree_features(subdir, base, head, [path])["hot_files"], [path])

    def test_unknown_commit_remains_unknown(self):
        self.assertIsNone(mod.pull_request_files(self.repo, "0" * 40, fetch=False))
        self.assertIsNone(mod.tree_features(self.repo, "0" * 40, "HEAD", []))


if __name__ == "__main__":
    unittest.main()
