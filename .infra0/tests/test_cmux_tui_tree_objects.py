"""Exact tree lookups avoid redundant Git processes without changing key identity."""

import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import cmux_tui_tree_key as key


class TreeObjectLookupTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.git("init", "-q")
        for path, text in (
            ("schemas/a/f", "schema"),
            ("top", "blob"),
            ("cmux-tui/src/lib.rs", "runtime"),
            ("cmux-tui/docs/readme.md", "docs"),
        ):
            file = self.root / path
            file.parent.mkdir(parents=True, exist_ok=True)
            file.write_text(text)
        self.git("add", ".")
        self.git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                 "-c", "core.hooksPath=/dev/null", "commit", "-qm", "fixture")
        root = mock.patch.object(key, "ROOT", self.root)
        root.start()
        self.addCleanup(root.stop)

    def git(self, *args):
        return subprocess.check_output(["git", "-C", str(self.root), *args], text=True).strip()

    def lookup(self, paths, calls):
        with mock.patch.object(key, "run_bounded", wraps=key.run_bounded) as run:
            found = key.tree_objects("HEAD", paths)
        self.assertIsNotNone(found)
        self.assertEqual(run.call_count, calls)
        for path, (_, _, oid) in found.items():
            self.assertEqual(oid, self.git("rev-parse", f"HEAD:{path}"))
        return found, run

    def test_complete_first_listing(self):
        found, _ = self.lookup(["top", "schemas", "top"], 1)
        self.assertEqual(set(found), {"top", "schemas"})

    def test_overlapping_parent_is_retried_by_itself(self):
        found, run = self.lookup(["top", "schemas", "schemas/a/f"], 2)
        self.assertEqual(set(found), {"top", "schemas", "schemas/a/f"})
        self.assertEqual(run.call_args.args[0][-2:], ["--", "schemas"])

    def test_missing_input_remains_unresolved(self):
        found, _ = self.lookup(["schemas", "schemas/a/f", "absent"], 2)
        self.assertEqual(set(found), {"schemas", "schemas/a/f"})

    def test_failed_listing_retains_per_path_fallback(self):
        with mock.patch.object(key, "run_bounded",
                               side_effect=subprocess.CalledProcessError(1, ["git", "ls-tree"])):
            self.assertIsNone(key.tree_objects("HEAD", ["schemas"]))

    def test_keys_match_the_per_path_oracle(self):
        inputs = self.root / "fixture.inputs"
        inputs.write_text("tree cmux-tui\ntree schemas\nblob schemas/a/f\nblob top\nblob absent\n")
        with mock.patch.object(key, "INPUTS", inputs):
            for version in key.KEY_VERSIONS:
                actual = key.tree_key("HEAD", version)
                with mock.patch.object(key, "tree_objects", return_value=None):
                    expected = key.tree_key("HEAD", version)
                self.assertEqual(actual, expected, version)


if __name__ == "__main__":
    unittest.main()
