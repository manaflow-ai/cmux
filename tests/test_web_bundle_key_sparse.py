#!/usr/bin/env python3
"""web-bundle-key.py on a sparse checkout: an import of a file the checkout left off disk still resolves.

cmux#72893's hot-verify look served a Vite "Failed to resolve import" overlay: its web tree excluded /web/, the
resolver tested the disk, so `../../web/services/upstreamError` (a .ts) resolved to no file and the sparse patterns
named the bare path, which matches nothing.

    python3 tests/test_web_bundle_key_sparse.py
"""
from __future__ import annotations

import importlib.util
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("web_bundle_key_sparse", ROOT / "scripts/cmux-next/web-bundle-key.py")
key = importlib.util.module_from_spec(spec)
spec.loader.exec_module(key)


def git(repo: Path, *args: str) -> None:
    subprocess.run(["git", "-C", str(repo), "-c", "user.email=t@t", "-c", "user.name=t", *args], check=True,
                   capture_output=True)


def write(repo: Path, rel: str, text: str) -> None:
    (repo / rel).parent.mkdir(parents=True, exist_ok=True)
    (repo / rel).write_text(text)


class SparseResolveTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.repo = Path(self.tmp.name)
        git(self.repo, "init", "-q")
        write(self.repo, "webviews/src/a/copy.ts", 'import { x } from "../../../web/services/upstream";\n')
        write(self.repo, "web/services/upstream.ts", 'export * from "./deeper/shared";\nexport const x = 1;\n')
        write(self.repo, "web/services/deeper/shared/index.ts", "export const y = 2;\n")
        write(self.repo, "web/other/unused.ts", "export const z = 3;\n")
        git(self.repo, "add", "-A")
        git(self.repo, "commit", "-qm", "i")

    def inputs(self) -> list[str]:
        key._TRACKED.clear()
        return key.imported_inputs(str(self.repo))

    def sparse(self) -> None:
        git(self.repo, "sparse-checkout", "set", "--no-cone", "/*", "!/web/")
        self.assertFalse((self.repo / "web").exists())

    def test_inputs_are_the_same_on_a_sparse_tree_and_a_full_one(self) -> None:
        full = self.inputs()
        self.assertIn("web/services/upstream.ts", full)
        self.sparse()
        self.assertEqual(self.inputs(), full)

    def test_an_import_is_followed_through_a_file_off_disk(self) -> None:
        self.sparse()
        self.assertIn("web/services/deeper/shared/index.ts", self.inputs())

    def test_no_input_is_a_bare_extensionless_path(self) -> None:
        self.sparse()
        self.assertNotIn("web/services/upstream", self.inputs())

    def test_a_missing_import_still_falls_back_to_its_bare_target(self) -> None:
        write(self.repo, "webviews/src/a/gone.ts", 'import "../../../web/nope";\n')
        git(self.repo, "add", "-A")
        self.assertIn("web/nope", self.inputs())

    def test_an_untracked_file_on_disk_still_resolves(self) -> None:
        write(self.repo, "web/new.ts", "export {};\n")
        write(self.repo, "webviews/src/a/new.ts", 'import "../../../web/new";\n')
        self.assertIn("web/new.ts", self.inputs())


if __name__ == "__main__":
    unittest.main()
