#!/usr/bin/env python3
"""check-no-godfiles.sh in a blobless clone fetches only what it measures, in batches, from any remote.

agent-preflight runs the check in a blobless checkout whose remote is named `pr-head`. There:
- `--base` archived the whole package and cmux-tui at the base, thousands of blobs fetched before
  the first line was counted: no-godfiles "timed out after 12s" (run 49665636337, 2026-12-15);
- the blob prefetch asked only `remote.origin.promisor`, so it was skipped and every blob the
  grower read was its own lazy fetch.
"""

from __future__ import annotations

import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "cmux-next" / "check-no-godfiles.sh"
ENV = {
    **os.environ,
    "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.com",
    "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.com",
    "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1",
}
BIG = "".join(f"// line {i}\n" for i in range(1105))


def git(cwd: Path, *args: str, env: dict[str, str] | None = None) -> str:
    return subprocess.run(
        ["git", *args], cwd=cwd, env=env or ENV, check=True, capture_output=True, text=True
    ).stdout.strip()


def commit_files(repo: Path, files: dict[str, str], msg: str) -> str:
    for rel, text in files.items():
        p = repo / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(text, encoding="utf-8")
    git(repo, "add", "-A")
    git(repo, "commit", "-q", "-m", msg)
    return git(repo, "rev-parse", "HEAD")


class BloblessGodfilesTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="godfiles-blobless-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.src = self.tmp / "src"
        self.src.mkdir()
        git(self.src, "init", "-q")
        git(self.src, "config", "uploadpack.allowFilter", "true")
        git(self.src, "config", "uploadpack.allowAnySHA1InWant", "true")

    def blobless(self, *fetches: list[str]) -> Path:
        # As agent-preflight's checkout does it: a remote named pr-head, fetched blobless.
        dst = self.tmp / "pr-head"
        dst.mkdir()
        git(dst, "init", "-q")
        git(dst, "remote", "add", "pr-head", self.src.as_uri())
        for args in fetches:
            git(dst, "fetch", "-q", "--no-tags", "--filter=blob:none", "pr-head", *args)
        return dst

    def checkout(self, dst: Path, rev: str, path: str) -> None:
        git(dst, "sparse-checkout", "set", "--no-cone", f"/{path}")
        git(dst, "checkout", "-q", "--detach", rev)

    def run_check(self, dst: Path, *args: str) -> tuple[subprocess.CompletedProcess[str], int]:
        trace = self.tmp / "trace.txt"
        trace.unlink(missing_ok=True)
        proc = subprocess.run(
            ["bash", str(SCRIPT), *args, str(dst)],
            cwd=dst, env={**ENV, "GIT_TRACE": str(trace)}, capture_output=True, text=True, timeout=120,
        )
        lines = trace.read_text(encoding="utf-8", errors="replace").splitlines() if trace.exists() else []
        fetches = sum(1 for line in lines if "run_command:" in line and " fetch " in line)
        return proc, fetches

    def missing_blobs(self, dst: Path, rev: str) -> int:
        out = git(dst, "rev-list", "--objects", "--missing=print", "--no-walk", rev,
                  env={**ENV, "GIT_NO_LAZY_FETCH": "1"})
        return sum(1 for line in out.splitlines() if line.startswith("?"))

    def test_base_side_fetches_only_the_named_files(self) -> None:
        others = {f"cmux-tui/src/m{i}.rs": f"fn f{i}() {{}}\n" for i in range(200)}
        base = commit_files(self.src, {**others, "cmux-tui/src/big_probe.rs": BIG}, "base")
        head = commit_files(self.src, {"cmux-tui/src/big_probe.rs": BIG.replace("line 0", "line zero")}, "head")
        dst = self.blobless(["--depth=1", base], ["--depth=2", head])
        self.checkout(dst, head, "cmux-tui/src/big_probe.rs")
        before = self.missing_blobs(dst, base)
        proc, _ = self.run_check(dst, "--base", base, "--only", "rust", "--file", "cmux-tui/src/big_probe.rs")
        # The base's own debt, touched but not grown, is not this change's failure.
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        fetched = before - self.missing_blobs(dst, base)
        self.assertLessEqual(fetched, 1, f"the base side fetched {fetched} blobs to judge one file")

    def test_grown_file_still_fails_against_a_narrowed_base(self) -> None:
        others = {f"cmux-tui/src/m{i}.rs": f"fn f{i}() {{}}\n" for i in range(20)}
        base = commit_files(self.src, {**others, "cmux-tui/src/big_probe.rs": BIG}, "base")
        head = commit_files(self.src, {"cmux-tui/src/big_probe.rs": BIG + "// more\n" * 50}, "head")
        dst = self.blobless(["--depth=1", base], ["--depth=2", head])
        self.checkout(dst, head, "cmux-tui/src/big_probe.rs")
        proc, _ = self.run_check(dst, "--base", base, "--only", "rust", "--file", "cmux-tui/src/big_probe.rs")
        self.assertEqual(proc.returncode, 1, proc.stdout + proc.stderr)
        self.assertIn("big_probe.rs", proc.stdout + proc.stderr)

    def test_grower_prefetches_from_a_promisor_remote_not_named_origin(self) -> None:
        text = "fn a() {}\n"
        for i in range(12):
            text += "".join(f"// c{i} {j}\n" for j in range(100))
            head = commit_files(self.src, {"cmux-tui/src/big_probe.rs": text}, f"c{i}")
        dst = self.blobless([head])
        self.checkout(dst, head, "cmux-tui/src/big_probe.rs")
        proc, fetches = self.run_check(dst, "--only", "rust", "--file", "cmux-tui/src/big_probe.rs")
        self.assertEqual(proc.returncode, 1, proc.stdout + proc.stderr)
        # One prefetch for every revision the grower reads, not one lazy fetch per blob.
        self.assertLessEqual(fetches, 2, f"{fetches} fetches for one file's history")


if __name__ == "__main__":
    unittest.main()
