#!/usr/bin/env python3
"""Index traversal work for web-bundle-key.py preserves the exact old candidate sets."""
from __future__ import annotations

import importlib.util
import os
import random
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("web_bundle_key_index", ROOT / "scripts/cmux-next/web-bundle-key.py")
key = importlib.util.module_from_spec(spec)
spec.loader.exec_module(key)


def reference_directories(files):
    return {"/".join(parts[:i]) for f in files for parts in [f.split("/")[:-1]]
            for i in range(1, len(parts) + 1)}


class IndexTraversalTests(unittest.TestCase):
    def test_directory_closure_matches_old_path_prefixes(self):
        rng = random.Random(12639)
        paths = {"root.txt", "a/b/c", "a/b/d", "a/space name/x", "unicode/é/y", "one/two"}
        paths.update("/".join(str(rng.randrange(20)) for _ in range(rng.randint(1, 7)))
                     for _ in range(2000))
        self.assertEqual(key.tracked_directories(paths), reference_directories(paths))
        self.assertEqual(key.tracked_directories([]), set())
        self.assertEqual(key.tracked_directories(["root.txt"]), set())

    def test_prefetch_wave_selects_exact_old_candidates_without_index_scan(self):
        class LookupOnly(dict):
            def items(self):
                raise AssertionError("prefetch must not scan the entire staged index")
        with tempfile.TemporaryDirectory() as root:
            Path(root, "present").write_text("already on disk")
            staged = {
                "a/missing": ("100644", "a"),
                "a/same-blob": ("100644", "a"),
                "exec": ("100755", "b"),
                "present": ("100644", "c"),
                "link": ("120000", "d"),
                "submodule": ("160000", "e"),
                "unrequested": ("100644", "f"),
            }
            rels = set(staged) - {"unrequested"} | {"untracked"}
            expected = {oid for rel, (mode, oid) in staged.items()
                        if rel in rels and mode in ("100644", "100755")
                        and not os.path.isfile(os.path.join(root, rel))}
            with patch.object(key, "staged_blobs", return_value=LookupOnly(staged)):
                self.assertEqual(key.missing_regular_blob_oids(root, rels), expected)
                self.assertEqual(key.missing_regular_blob_oids(root, set()), set())


if __name__ == "__main__":
    unittest.main()
