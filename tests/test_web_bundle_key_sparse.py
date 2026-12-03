#!/usr/bin/env python3
"""web-bundle-key.py --inputs names the same files in a sparse checkout that leaves out /web/ as in a full one.

hot-verify's web tree is sparse without /web/; it resolved an import outside webviews/ by what was on disk, so it
named `web/services/upstreamError` (no .ts, a pattern no file matches) and skipped that file's own imports. The
look's dev server then failed to resolve failureCopy.ts's import (#64602, 2026-12-03).

    python3 tests/test_web_bundle_key_sparse.py
"""
from __future__ import annotations

import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
KEY = ROOT / "scripts/cmux-next/web-bundle-key.py"
ENV = {**{k: v for k, v in os.environ.items() if not k.startswith("GIT_")}, "GIT_CONFIG_GLOBAL": os.devnull,
       "GIT_CONFIG_NOSYSTEM": "1", "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t",
       "GIT_COMMITTER_EMAIL": "t@t"}


def git(cwd: Path, *args: str) -> None:
    subprocess.run(["git", "-C", str(cwd), *args], check=True, capture_output=True, env=ENV)


def inputs(tree: Path) -> list[str]:
    done = subprocess.run([sys.executable, str(tree / "scripts/cmux-next/web-bundle-key.py"), str(tree), "--inputs"],
                          capture_output=True, text=True, check=True, env=ENV)
    return [p for p in done.stdout.split() if p.startswith("web/")]


class SparseInputs(unittest.TestCase):
    def test_a_tree_without_web_names_the_files_and_their_imports(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp, "repo")
            files = {
                "webviews/src/a/failureCopy.ts": 'import { x } from "../../../web/services/upstreamError";\n',
                "web/services/upstreamError.ts": 'import { y } from "./codes";\nexport const x = y;\n',
                "web/services/codes.ts": "export const y = 1;\n",
            }
            for rel, text in files.items():
                (repo / rel).parent.mkdir(parents=True, exist_ok=True)
                (repo / rel).write_text(text)
            (repo / "scripts/cmux-next").mkdir(parents=True)
            shutil.copy(KEY, repo / "scripts/cmux-next/web-bundle-key.py")
            git(repo, "init", "-q", "-b", "main")
            git(repo, "add", "-A")
            git(repo, "commit", "-q", "-m", "m")
            full = inputs(repo)
            self.assertEqual(full, ["web/services/codes.ts", "web/services/upstreamError.ts"])
            sparse = Path(tmp, "sparse")
            git(repo, "worktree", "add", "-q", "--detach", "--no-checkout", str(sparse), "HEAD")
            git(sparse, "sparse-checkout", "set", "--no-cone", "/*", "!/web/")
            git(sparse, "checkout", "-q", "HEAD")
            self.assertFalse((sparse / "web").exists())
            self.assertEqual(inputs(sparse), full)


if __name__ == "__main__":
    unittest.main()
