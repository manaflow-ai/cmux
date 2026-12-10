#!/usr/bin/env python3
"""app_input_digest.py reuses per-commit work across a walk: product keeps once per distinct crate graph, cmux-tui
tree inputs and Xcode project blobs; the CI closure once per distinct CI file set. A walk of 60 commits redid all of
it per commit and ran the NIGHTLY pointer shadow past its 5-minute step (cmux base red). The cached digest must be
the uncached one."""
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

CI = Path(__file__).resolve().parents[1] / "scripts" / "ci"
sys.path.insert(0, str(CI))


def git(repo, *args):
    return subprocess.run(["git", "-C", repo, *args], check=True, capture_output=True, text=True).stdout.strip()


class DigestCache(unittest.TestCase):
    def setUp(self):
        import app_input_digest
        self.mod = app_input_digest
        for cache in (self.mod._KEEPS, self.mod._CLOSURES, self.mod._DECISIONS):
            cache.clear()
        self.tmp = tempfile.TemporaryDirectory()
        self.repo = self.tmp.name
        git(self.repo, "init", "-q")
        git(self.repo, "config", "user.email", "t@example.com")
        git(self.repo, "config", "user.name", "t")
        self.commits = []
        files = {
            ".github/workflows/nightly.yml": "run: scripts/ci/a.sh\n",
            "scripts/ci/a.sh": "echo a\n",
            "scripts/ci/unused.sh": "echo u\n",
            "Sources/x.swift": "let x = 1\n",
            "docs/readme.md": "doc\n",
            "cmux.xcodeproj/project.pbxproj": 'path = "web/data/k.json"; sourceTree = SOURCE_ROOT;\n',
        }
        self.commit(files)
        self.commit({"Sources/x.swift": "let x = 2\n"})
        self.commit({"docs/readme.md": "doc 2\n"})
        self.commit({".github/workflows/nightly.yml": "run: scripts/ci/a.sh scripts/ci/unused.sh\n"})
        self.cwd = os.getcwd()
        os.chdir(self.repo)
        # The real product_keeps reads cmux's scripts/cmux-next, which this repository lacks; this stand-in reads,
        # like it, only a KEEP_SOURCES blob at rev (the Xcode project's SOURCE_ROOT paths).
        self.real_keeps = self.mod.fingerprint.product_keeps
        self.mod.fingerprint.product_keeps = lambda root, rev: self.mod.fingerprint.project_files(root, rev)

    def tearDown(self):
        self.mod.fingerprint.product_keeps = self.real_keeps
        os.chdir(self.cwd)
        self.tmp.cleanup()

    def commit(self, files):
        for path, body in files.items():
            full = Path(self.repo) / path
            full.parent.mkdir(parents=True, exist_ok=True)
            full.write_text(body)
        git(self.repo, "add", "-A")
        git(self.repo, "commit", "-q", "-m", f"c{len(self.commits)}")
        self.commits.append(git(self.repo, "rev-parse", "HEAD"))

    def uncached(self, rev):
        entries = self.mod.tree_entries(rev)
        ci = self.mod.ci_closure(entries)
        keeps = self.mod.fingerprint.product_keeps(".", rev)
        import hashlib
        h = hashlib.sha256(self.mod.SCHEMA.encode() + b"\n")
        lines = sorted(f"{m} {k} {o}\t{p}" for p, (m, k, o) in entries.items()
                       if k in ("blob", "commit") and self.mod.digest_reads(p, keeps, ci))
        for line in lines:
            h.update(line.encode() + b"\n")
        return h.hexdigest()

    def test_cached_walk_equals_uncached_and_reuses_work(self):
        calls = {"keeps": 0, "closure": 0}
        keeps, closure = self.mod.fingerprint.product_keeps, self.mod.ci_closure

        def counting_keeps(root, rev):
            calls["keeps"] += 1
            return keeps(root, rev)

        def counting_closure(entries):
            calls["closure"] += 1
            return closure(entries)
        self.mod.fingerprint.product_keeps, self.mod.ci_closure = counting_keeps, counting_closure
        try:
            cached = [self.mod.digest_for(c) for c in self.commits]
        finally:
            self.mod.fingerprint.product_keeps, self.mod.ci_closure = keeps, closure
        self.assertEqual(cached, [self.uncached(c) for c in self.commits])
        self.assertEqual(calls["keeps"], 1)  # no commit changes the graph, tui inputs or project blob
        self.assertEqual(calls["closure"], 2)  # only the last commit changes a CI file
        self.assertEqual(cached[1] == cached[2], True)  # a docs-only change keeps the digest
        self.assertNotEqual(cached[0], cached[1])
        self.assertNotEqual(cached[2], cached[3])  # nightly.yml now names unused.sh


if __name__ == "__main__":
    unittest.main()
