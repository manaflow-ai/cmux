#!/usr/bin/env python3
"""web-bundle-key.py --inputs names an import a sparse checkout left off the disk by its real file, and hot-verify's
look tree refuses to start a dev server that lacks one.

cmux#72893 (2026-12-02): a look's tree leaves web/ out (hot-verify.py WEB_SPARSE). failureCopy.ts imports
`../../../../web/services/upstreamError`, which resolved to no file there, so --inputs named it without its .ts,
the sparse pattern matched nothing, and the look's after shots were Vite's "Failed to resolve import" overlay
(Leo: "the screenshots/gifs (lack of gifs?) dont make sense").

    python3 tests/test_web_bundle_key_sparse_imports.py
"""
from __future__ import annotations

import importlib.util
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
KEY = ROOT / "scripts/cmux-next/web-bundle-key.py"
sys.path.insert(0, str(ROOT / "scripts/cmux-next"))
# tests/script_module.py, loaded by path: one module object per script file across test files.
_script_module_spec = importlib.util.spec_from_file_location(
    "_script_module", __import__("pathlib").Path(__file__).resolve().parents[1] / "tests" / "script_module.py")
_script_module = importlib.util.module_from_spec(_script_module_spec)
_script_module_spec.loader.exec_module(_script_module)
hv = _script_module.load(ROOT / "scripts/cmux-next/hot-verify.py", "hot_verify_sparse")

ENV = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1",
       "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.test",
       "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.test"}
FILES = {
    "webviews/src/a/failureCopy.ts": 'import { isCapacity } from "../../../web/services/upstreamError";\n',
    "web/services/upstreamError.ts": 'import { words } from "./words";\nexport const isCapacity = words;\n',
    "web/services/words.ts": "export const words = 1;\n",
    "web/big/unrelated.bin": "left out\n",
}


def git(root: Path, *args: str) -> str:
    return subprocess.run(["git", "-C", str(root), *args], check=True, capture_output=True, text=True,
                          env=ENV).stdout


class SparseImportsTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="wbk-sparse-")
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name) / "repo"
        self.root.mkdir()
        git(self.root, "init", "-q", "-b", "main")
        for rel, text in FILES.items():
            (self.root / rel).parent.mkdir(parents=True, exist_ok=True)
            (self.root / rel).write_text(text)
        git(self.root, "add", "-A")
        git(self.root, "commit", "-q", "-m", "fixture")
        git(self.root, "sparse-checkout", "set", "--no-cone", "/*", "!/web/")
        self.assertFalse((self.root / "web").exists())

    def inputs(self) -> list[str]:
        done = subprocess.run([sys.executable, str(KEY), str(self.root), "--inputs"], capture_output=True,
                              text=True, env=ENV, timeout=120)
        self.assertEqual(done.returncode, 0, done.stderr)
        return done.stdout.split()

    def test_an_import_off_the_disk_is_named_by_its_file_and_its_own_imports_follow(self):
        named = self.inputs()
        self.assertIn("web/services/upstreamError.ts", named)
        self.assertIn("web/services/words.ts", named)  # read from git's index, its imports are inputs too
        self.assertNotIn("web/services/upstreamError", named)
        self.assertFalse(any(p.startswith("web/big") for p in named))

    def test_the_named_inputs_put_the_file_on_disk_and_the_look_tree_passes(self):
        named = self.inputs()
        extra = [f"/{p}" for p in named if not p.startswith(":")]
        git(self.root, "sparse-checkout", "set", "--no-cone", "/*", "!/web/", *extra)
        self.assertTrue((self.root / "web/services/upstreamError.ts").is_file())
        hv.missing_inputs(self.root, named)

    def test_a_look_tree_missing_an_input_is_refused_before_its_dev_server_starts(self):
        with self.assertRaises(hv.LookError) as raised:
            hv.missing_inputs(self.root, ["webviews", "web/services/upstreamError.ts", ":(glob)x/*.md"])
        self.assertIn("web/services/upstreamError.ts", str(raised.exception))


if __name__ == "__main__":
    unittest.main()
