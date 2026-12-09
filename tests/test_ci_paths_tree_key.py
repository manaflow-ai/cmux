#!/usr/bin/env python3
"""scripts/ci/paths_tree_key.py: the input-tree key of a job (its workflow's pull_request.paths, an also-file, a Vitest shard)."""
from __future__ import annotations

import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))

import paths_tree_key as K  # noqa: E402

WORKFLOW = """name: w

on:
  pull_request:
    types: [opened, synchronize]
    paths:
      - backend/**
      # a comment between entries
      - "libs/a/**"
      - 'web/x.ts'
      - .github/workflows/w.yml
  push:
    branches: [main]
    paths:
      - other/**

jobs:
  t:
    runs-on: ubuntu-24.04
    steps:
      - run: true
"""


def git(cwd: Path, *args: str) -> str:
    return subprocess.run(["git", "-C", str(cwd), *args], capture_output=True, text=True, check=True).stdout.strip()


class ParseTest(unittest.TestCase):
    def test_reads_only_the_pull_request_paths(self):
        self.assertEqual(K.pull_request_paths(WORKFLOW),
                         ["backend/**", "libs/a/**", "web/x.ts", ".github/workflows/w.yml"])

    def test_no_paths_is_no_list(self):
        self.assertIsNone(K.pull_request_paths("on:\n  pull_request:\n    types: [opened]\njobs: {}\n"))
        self.assertIsNone(K.pull_request_paths("on:\n  push:\n    paths:\n      - a/**\n"))

    def test_pathspec(self):
        self.assertEqual(K.pathspec("backend/**"), "backend")
        self.assertEqual(K.pathspec("web/x.ts"), "web/x.ts")
        for pattern in ("!backend/**", "**/*.md", "backend/*.ts", "a/b?"):
            self.assertIsNone(K.pathspec(pattern), pattern)

    def test_backend_workflow_has_a_key(self):
        # The workflow this was written for: every pattern maps to a path, so its shards get a key.
        text = (ROOT / ".github/workflows/backend.yml").read_text(encoding="utf-8")
        patterns = K.pull_request_paths(text)
        self.assertTrue(patterns and "backend/**" in patterns)
        self.assertTrue(all(K.pathspec(p) for p in patterns), patterns)


class KeyTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.repo = Path(self.tmp.name)
        git(self.repo, "init", "-q")
        git(self.repo, "config", "user.email", "t@example.com")
        git(self.repo, "config", "user.name", "t")
        self.write(".github/workflows/w.yml", WORKFLOW)
        self.write("backend/a.ts", "a")
        self.write("libs/a/b.ts", "b")
        self.write("docs/readme.md", "d")
        self.first = self.commit()

    def tearDown(self):
        self.tmp.cleanup()

    def write(self, rel: str, text: str):
        path = self.repo / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")

    def commit(self) -> str:
        git(self.repo, "add", "-A")
        git(self.repo, "commit", "-q", "-m", "c")
        return git(self.repo, "rev-parse", "HEAD")

    def key(self, commit: str, job: str = "t-1") -> str | None:
        return K.key(".github/workflows/w.yml", job, commit, cwd=str(self.repo))

    def test_a_change_outside_the_paths_keeps_the_key(self):
        self.write("docs/readme.md", "changed")
        self.assertEqual(self.key(self.first), self.key(self.commit()))

    def test_a_change_to_any_input_is_a_new_key(self):
        before = self.key(self.first)
        for rel in ("backend/a.ts", "libs/a/b.ts", "web/x.ts"):  # web/x.ts: absent, then present
            self.write(rel, "new " + rel)
            after = self.key(self.commit())
            self.assertNotEqual(before, after, rel)
            before = after

    def test_the_workflow_file_is_an_input(self):
        before = self.key(self.first)
        self.write(".github/workflows/w.yml", WORKFLOW.replace("runs-on: ubuntu-24.04", "runs-on: ubuntu-22.04"))
        self.assertNotEqual(before, self.key(self.commit()))

    def test_each_job_has_its_own_key(self):
        self.assertNotEqual(self.key(self.first, "t-1"), self.key(self.first, "t-2"))

    def test_an_unmapped_pattern_gives_no_key(self):
        self.write(".github/workflows/w.yml", WORKFLOW.replace("- 'web/x.ts'", "- 'web/*.ts'"))
        self.assertIsNone(self.key(self.commit()))

    def test_also_file_paths_are_inputs(self):
        self.write("tools/pin.txt", "1")
        self.write("ci/also.txt", "# extra\ntools/pin.txt\nskip: backend/a.ts\nnot-read: x/y.ts\n")
        first = self.commit()
        with_also = K.key(".github/workflows/w.yml", "t-1", first, cwd=str(self.repo), also_file="ci/also.txt")
        self.assertNotEqual(with_also, self.key(first))
        self.write("tools/pin.txt", "2")
        second = self.commit()
        self.assertNotEqual(with_also, K.key(".github/workflows/w.yml", "t-1", second, cwd=str(self.repo),
                                             also_file="ci/also.txt"))
        self.assertEqual(self.key(first), self.key(second))  # without the list the pin is no input

    def test_a_bad_also_line_gives_no_key(self):
        for line in ("../x", "/etc/passwd", "a/*.ts", "!b"):
            self.write("ci/also.txt", line + "\n")
            self.assertIsNone(K.key(".github/workflows/w.yml", "t-1", self.commit(), cwd=str(self.repo),
                                    also_file="ci/also.txt"), line)

    def shard_key(self, commit: str, shard: str) -> str | None:
        return K.key(".github/workflows/w.yml", "t", commit, cwd=str(self.repo), vitest_root="backend/api",
                     vitest_shard=shard)

    def test_a_test_file_change_reruns_only_its_shard(self):
        for n in range(9):
            self.write(f"backend/api/test/t{n}.test.ts", f"test {n}")
        self.write("backend/api/test/helper.ts", "h")
        first = self.commit()
        before = {i: self.shard_key(first, f"{i}/3") for i in (1, 2, 3)}
        self.assertEqual(len(set(before.values())), 3)
        tests = [f"backend/api/test/t{n}.test.ts" for n in range(9)]
        target = K.vitest_shard_files(tests, "backend/api", 2, 3)[0]
        self.write(target, "changed")
        second = self.commit()
        after = {i: self.shard_key(second, f"{i}/3") for i in (1, 2, 3)}
        self.assertEqual([before[i] == after[i] for i in (1, 2, 3)], [True, False, True])
        self.write("backend/api/test/helper.ts", "h2")  # a shared helper is every shard's input
        third = self.commit()
        self.assertTrue(all(self.shard_key(third, f"{i}/3") != after[i] for i in (1, 2, 3)))

    def test_the_split_matches_vitest(self):
        # Vitest 4 BaseSequencer.calculateShardRange: 10 files in 4 shards are 3, 3, 2, 2, in sha1 order.
        tests = [f"r/test/f{n}.test.ts" for n in range(10)]
        parts = [K.vitest_shard_files(tests, "r", i, 4) for i in (1, 2, 3, 4)]
        self.assertEqual([len(p) for p in parts], [3, 3, 2, 2])
        self.assertEqual(sorted(sum(parts, [])), sorted(tests))
        import hashlib
        order = sorted(tests, key=lambda p: hashlib.sha1(("/" + p[2:]).encode()).hexdigest())
        self.assertEqual(sum(parts, []), order)

    def test_an_unknown_commit_gives_no_key(self):
        self.assertIsNone(self.key("0" * 40))


if __name__ == "__main__":
    unittest.main()
