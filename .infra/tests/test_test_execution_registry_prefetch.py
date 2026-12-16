#!/usr/bin/env python3
"""A blobless clone's base registry reads: prefetch_at fetches the missing blobs in one request,
and extract_tree_at writes the base tree with one batch read instead of `git archive` (which took
83 s in agent-preflight's clone, past its 30 s bound)."""

from __future__ import annotations

import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))

import test_execution_registry as registry  # noqa: E402


def git(cwd: Path, *args: str, env: dict[str, str] | None = None) -> str:
    return subprocess.run(["git", *args], cwd=cwd, check=True, text=True, capture_output=True,
                          env=env).stdout


class PrefetchAtTest(unittest.TestCase):
    def test_a_blobless_clone_gets_every_fragment_blob_in_one_fetch(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            origin = Path(tmp) / "origin"
            (origin / "tests" / "test-execution.d").mkdir(parents=True)
            git(origin, "init", "-q", "-b", "main")
            git(origin, "config", "uploadpack.allowFilter", "true")
            git(origin, "config", "uploadpack.allowAnySHA1InWant", "true")
            for area in ("app", "bench", "check"):
                (origin / "tests" / "test-execution.d" / f"{area}.toml").write_text(
                    f'[[test]]\npath = "tests/test_{area}.py"\nlane = "direct"\n')
            git(origin, "add", "-A")
            git(origin, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "base")

            clone = Path(tmp) / "clone"
            git(Path(tmp), "clone", "-q", "--no-checkout", "--filter=blob:none",
                origin.resolve().as_uri(), str(clone))
            no_lazy = {**os.environ, "GIT_NO_LAZY_FETCH": "1"}
            fragment = "HEAD:tests/test-execution.d/app.toml"
            self.assertNotEqual(
                subprocess.run(["git", "cat-file", "-e", fragment], cwd=clone, env=no_lazy,
                               capture_output=True).returncode, 0,
                "the clone should start without the fragment blobs")

            registry.prefetch_at(clone, "HEAD", [registry.LEGACY, f"{registry.FRAGMENTS}/"])

            for area in ("app", "bench", "check"):
                git(clone, "cat-file", "-e", f"HEAD:tests/test-execution.d/{area}.toml", env=no_lazy)
            paths = sorted(str(entry["path"]) for entry in registry.load_tree_at(clone, "HEAD"))
            self.assertEqual(paths, ["tests/test_app.py", "tests/test_bench.py", "tests/test_check.py"])

    def test_extract_tree_at_writes_the_base_files_of_a_blobless_clone(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            origin = Path(tmp) / "origin"
            (origin / "tests" / "deep").mkdir(parents=True)
            (origin / ".github").mkdir()
            git(origin, "init", "-q", "-b", "main")
            git(origin, "config", "uploadpack.allowFilter", "true")
            git(origin, "config", "uploadpack.allowAnySHA1InWant", "true")
            (origin / "tests" / "deep" / "a.py").write_bytes(b"print('a')\n")
            (origin / "tests" / "run.sh").write_text("#!/bin/sh\n")
            (origin / "tests" / "run.sh").chmod(0o755)
            (origin / ".github" / "w.yml").write_text("on: push\n")
            (origin / "other.txt").write_text("not asked for\n")
            git(origin, "add", "-A")
            git(origin, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "base")
            clone = Path(tmp) / "clone"
            git(Path(tmp), "clone", "-q", "--no-checkout", "--filter=blob:none",
                origin.resolve().as_uri(), str(clone))
            dest = Path(tmp) / "dest"
            dest.mkdir()

            registry.extract_tree_at(clone, "HEAD", ["tests", ".github"], dest)

            self.assertEqual((dest / "tests" / "deep" / "a.py").read_bytes(), b"print('a')\n")
            self.assertTrue(os.access(dest / "tests" / "run.sh", os.X_OK))
            self.assertEqual((dest / ".github" / "w.yml").read_text(), "on: push\n")
            self.assertFalse((dest / "other.txt").exists())

    def test_a_full_clone_is_left_alone(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            git(repo, "init", "-q")
            registry.prefetch_at(repo, "HEAD", ["tests"])  # no promisor remote, no commit: no error


if __name__ == "__main__":
    unittest.main()
