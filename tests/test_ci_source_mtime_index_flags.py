#!/usr/bin/env python3
"""Source-mtime replay must hash files hidden by Git's index flags."""

import importlib.util
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location(
    "source_mtimes", ROOT / "scripts/blacksmith-testbox-source-mtimes.py"
)
S = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(S)

OLD_NS = 1_700_000_000_000_000_000
NEW_NS = OLD_NS + 10_000_000_000


class SourceMtimeIndexFlags(unittest.TestCase):
    def test_flagged_changed_bytes_stay_fresh(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp).resolve() / "repo"
            repo.mkdir()
            target = repo.parent / "target"
            target.mkdir()
            manifest = target / "source-mtimes.tsv"

            def git(*args):
                return subprocess.check_output(
                    ["git", "-C", str(repo), *args], stderr=subprocess.STDOUT
                )

            git("init", "-q")
            git("config", "core.autocrlf", "false")
            names = ("assume_changed", "skip_changed", "assume_clean",
                     "skip_clean", "ordinary_changed", "ordinary_clean")
            for name in names:
                path = repo / name
                path.write_bytes(b"old\n")
                os.utime(path, ns=(OLD_NS, OLD_NS))
            git("add", "--", *names)
            git("update-index", "--assume-unchanged", "assume_changed", "assume_clean")
            git("update-index", "--skip-worktree", "skip_changed", "skip_clean")
            self.assertEqual(S.record(str(repo), str(manifest)), 0)

            for name in names:
                path = repo / name
                if name.endswith("_changed"):
                    path.write_bytes(b"new\n")
                os.utime(path, ns=(NEW_NS, NEW_NS))

            # Git deliberately omits the flagged edits from diff-files.
            dirty = git("diff-files", "--name-only").splitlines()
            self.assertIn(b"ordinary_changed", dirty)
            self.assertNotIn(b"assume_changed", dirty)
            self.assertNotIn(b"skip_changed", dirty)
            known = S.git_clean_blobs(str(repo))
            self.assertEqual(known, {"ordinary_clean": S.blob_id(str(repo / "ordinary_clean"))})

            self.assertEqual(S.restore(str(repo), str(manifest)), 0)
            for name in names:
                with self.subTest(name=name):
                    path = repo / name
                    expected = NEW_NS if name.endswith("_changed") else OLD_NS
                    self.assertEqual(path.stat().st_mtime_ns, expected)
                    self.assertEqual(path.read_bytes(),
                                     b"new\n" if name.endswith("_changed") else b"old\n")


if __name__ == "__main__":
    unittest.main()
