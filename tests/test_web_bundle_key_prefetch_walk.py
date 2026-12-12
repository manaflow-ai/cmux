#!/usr/bin/env python3
"""web-bundle-key.py prefetches, in a sparse blob-less clone, only the blobs its import walk reads, a wave at a time.

The first prefetch (#80583) fetched every scanned source of the whole index: 16,104 blobs on feat-cmux-next
(web/, backend/, workers/, webviews' tests and galleries) where the walk reads 4,438, 129 s of fetch and
index-pack on a Mac, and cmux#77485's "plan the look" still ran past its 600 s bound twice (exit 124, jobs
150315309803 and 150388552444). This builds a blob-less sparse clone, runs imported_inputs, and checks which blob
ids each fetch asked for: the walk's files and the files they import, never a test or an unrelated tree.

    python3 tests/test_web_bundle_key_prefetch_walk.py
"""
from __future__ import annotations

import importlib.util
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
ENV = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1",
       "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.test",
       "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.test"}
FILES = {
    "webviews/src/a.ts": 'import { b } from "./b";\nimport { u } from "../../web/services/u";\n',
    "webviews/src/b.ts": "export const b = 1;\n",
    "webviews/src/a.test.ts": 'import { a } from "./a";\n',
    "web/services/u.ts": 'import { w } from "./w";\nexport const u = w;\n',
    "web/services/w.ts": "export const w = 1;\n",
    "web/other/unrelated.ts": "export const nothing = 0;\n",
    "backend/server.ts": "export const server = 0;\n",
}
READ = ("webviews/src/a.ts", "webviews/src/b.ts", "web/services/u.ts", "web/services/w.ts")
NOT_READ = ("webviews/src/a.test.ts", "web/other/unrelated.ts", "backend/server.ts")


def git(root: Path, *args: str) -> str:
    return subprocess.run(["git", "-C", str(root), *args], check=True, capture_output=True, text=True,
                          env=ENV).stdout


def load():
    spec = importlib.util.spec_from_file_location("wbk_prefetch_walk", ROOT / "scripts/cmux-next/web-bundle-key.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class PrefetchWalkTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="wbk-prefetch-")
        self.addCleanup(tmp.cleanup)
        origin = Path(tmp.name) / "origin"
        origin.mkdir()
        git(origin, "init", "-q", "-b", "main")
        for rel, text in FILES.items():
            (origin / rel).parent.mkdir(parents=True, exist_ok=True)
            (origin / rel).write_text(text)
        git(origin, "add", "-A")
        git(origin, "commit", "-q", "-m", "fixture")
        git(origin, "config", "uploadpack.allowFilter", "true")
        git(origin, "config", "uploadpack.allowAnySHA1InWant", "true")
        self.oid = {rel: git(origin, "rev-parse", f"HEAD:{rel}").strip() for rel in FILES}
        self.root = Path(tmp.name) / "clone"
        subprocess.run(["git", "clone", "-q", "--filter=blob:none", "--no-checkout", f"file://{origin}",
                        str(self.root)], check=True, capture_output=True, env=ENV)
        git(self.root, "sparse-checkout", "set", "--no-cone", "/scripts/")
        git(self.root, "checkout", "-q", "main")
        self.assertFalse((self.root / "webviews").exists())

    def test_fetches_only_what_the_walk_reads(self):
        wbk = load()
        asked: list[set[str]] = []
        real = wbk.subprocess.run

        def run(args, *a, **kw):
            if "fetch" in args and "--stdin" in args:
                asked.append(set((kw.get("input") or "").split()))
            return real(args, *a, **kw)

        wbk.subprocess.run = run
        try:
            found = wbk.imported_inputs(str(self.root))
        finally:
            wbk.subprocess.run = real
        self.assertIn("web/services/u.ts", found)
        self.assertIn("web/services/w.ts", found)
        fetched = set().union(*asked) if asked else set()
        for rel in READ:
            self.assertIn(self.oid[rel], fetched, rel)
        for rel in NOT_READ:
            self.assertNotIn(self.oid[rel], fetched, rel)
        # One fetch per wave of the walk (webviews/, then its imports, then theirs), never one per file.
        self.assertLessEqual(len(asked), 3, asked)


if __name__ == "__main__":
    unittest.main()
