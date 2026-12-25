#!/usr/bin/env python3
"""check-no-godfiles.sh in a blobless clone fetches only what it measures, in batches, from any remote.

agent-preflight runs the check in a blobless checkout whose remote is named `pr-head`. There:
- `--base` archived the whole package and cmux-tui at the base, thousands of blobs fetched before
  the first line was counted: no-godfiles "timed out after 12s" (run 49665636337, 2026-12-15);
- the blob prefetch asked only `remote.origin.promisor`, so it was skipped and every blob the
  grower read was its own lazy fetch.
"""

from __future__ import annotations

import functools
import multiprocessing
import os
import shutil
import subprocess
import sys
import tempfile
import threading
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
        ["git", *args], cwd=cwd, env=env or ENV, check=True, capture_output=True, text=True, timeout=60
    ).stdout.strip()


def commit_files(repo: Path, files: dict[str, str], msg: str) -> str:
    for rel, text in files.items():
        p = repo / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(text, encoding="utf-8")
    git(repo, "add", "-A")
    git(repo, "commit", "-q", "-m", msg)
    return git(repo, "rev-parse", "HEAD")


def _usable_cpus() -> int:
    try:
        return len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        return os.cpu_count() or 1


_FORK_RESULTS: dict[tuple[str, str], tuple[str, str] | None] = {}
_FORK_CLASSES: dict[str, type[unittest.TestCase]] = {}


def _fork_case(fn):
    @functools.wraps(fn)
    def wrapper(self):
        if getattr(self, "_running_in_pool", False):
            return fn(self)
        key = (type(self).__name__, fn.__name__)
        if key not in _FORK_RESULTS:
            return fn(self)
        outcome = _FORK_RESULTS[key]
        if outcome is not None:
            kind, detail = outcome
            if kind == "skip":
                self.skipTest(detail)
            self.fail(detail)

    wrapper._is_fork_case = True
    return wrapper


def _run_fork_case(item):
    cls_name, method_name = item
    cls = _FORK_CLASSES[cls_name]
    inst = cls(methodName=method_name)
    inst._running_in_pool = True
    res = unittest.TestResult()
    inst.run(res)
    if res.skipped:
        return item, ("skip", res.skipped[0][1])
    problems = [f"{test}\n{tb}" for test, tb in (*res.failures, *res.errors)]
    if problems:
        return item, ("fail", "\n".join(problems))
    return item, None


def _run_cases_in_fork_pool(*classes: type[unittest.TestCase]) -> None:
    if sys.platform == "win32" or threading.active_count() != 1:
        return
    if getattr(sys.modules.get(__name__), "_run_fork_case", None) is not _run_fork_case:
        return
    items = []
    for cls in classes:
        _FORK_CLASSES[cls.__name__] = cls
        for name, val in vars(cls).items():
            if getattr(val, "_is_fork_case", False) and (cls.__name__, name) not in _FORK_RESULTS:
                items.append((cls.__name__, name))
    if len(items) < 2:
        return
    workers = min(len(items), _usable_cpus())
    if workers < 2:
        return
    try:
        ctx = multiprocessing.get_context("fork")
    except ValueError:
        return
    try:
        pool = ctx.Pool(processes=workers)
    except (OSError, ValueError):
        return
    try:
        results = pool.map(_run_fork_case, items)
        pool.close()
        pool.join()
    except BaseException:
        pool.terminate()
        pool.join()
        raise
    for key, outcome in results:
        _FORK_RESULTS[key] = outcome


class BloblessGodfilesTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        _run_cases_in_fork_pool(cls)

    def setUp(self) -> None:
        if not getattr(self, "_running_in_pool", False) and (type(self).__name__, self._testMethodName) in _FORK_RESULTS:
            return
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

    @_fork_case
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

    @_fork_case
    def test_grown_file_still_fails_against_a_narrowed_base(self) -> None:
        others = {f"cmux-tui/src/m{i}.rs": f"fn f{i}() {{}}\n" for i in range(20)}
        base = commit_files(self.src, {**others, "cmux-tui/src/big_probe.rs": BIG}, "base")
        head = commit_files(self.src, {"cmux-tui/src/big_probe.rs": BIG + "// more\n" * 50}, "head")
        dst = self.blobless(["--depth=1", base], ["--depth=2", head])
        self.checkout(dst, head, "cmux-tui/src/big_probe.rs")
        proc, _ = self.run_check(dst, "--base", base, "--only", "rust", "--file", "cmux-tui/src/big_probe.rs")
        self.assertEqual(proc.returncode, 1, proc.stdout + proc.stderr)
        self.assertIn("big_probe.rs", proc.stdout + proc.stderr)

    @_fork_case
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


    @_fork_case
    def test_base_with_file_for_rust_without_only_flag_has_no_cd_error(self) -> None:
        # Regression: --base REF --file <rust_file> (without --only rust) used to call pkg_rel
        # against a temp base_tree lacking Packages/macOS/CmuxNext and print a `cd: ... No such file` error.
        pkg_file = "Packages/macOS/CmuxNext/Sources/Demo/Demo.swift"
        base = commit_files(self.src, {
            pkg_file: "struct Demo {\n}\n",
            "cmux-tui/src/big_probe.rs": BIG,
        }, "base")
        head = commit_files(self.src, {
            "cmux-tui/src/big_probe.rs": BIG.replace("line 0", "line zero"),
        }, "head")
        proc = subprocess.run(
            ["bash", str(SCRIPT), "--base", base, "--file", "cmux-tui/src/big_probe.rs",
             str(self.src / "Packages/macOS/CmuxNext")],
            cwd=self.src, env=ENV, capture_output=True, text=True, timeout=60,
        )
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertNotIn("No such file or directory", proc.stderr)

    @_fork_case
    def test_base_without_file_measures_swift_types_and_catches_extension_growth(self) -> None:
        decl = "struct BigType {\n" + "".join(f"    let a{i} = {i}\n" for i in range(600)) + "}\n"
        ext_base = "extension BigType {\n" + "".join(f"    func f{i}() {{}}\n" for i in range(420)) + "}\n"
        ext_grow = "extension BigType {\n" + "".join(f"    func f{i}() {{}}\n" for i in range(450)) + "}\n"
        base = commit_files(self.src, {
            "Packages/macOS/CmuxNext/Sources/Demo/BigType.swift": decl,
            "Packages/macOS/CmuxNext/Sources/Demo/BigType+Ext.swift": ext_base,
            "cmux-tui/src/big_probe.rs": BIG,
        }, "base")
        # Touch an unrelated file: inherited Swift file, Swift type, and Rust file debt must all pass.
        commit_files(self.src, {"Packages/macOS/CmuxNext/Sources/Demo/Small.swift": "let x = 1\n"}, "clean")
        proc = subprocess.run(
            ["bash", str(SCRIPT), "--base", base, str(self.src / "Packages/macOS/CmuxNext")],
            cwd=self.src, env={**ENV, "GODFILES_NO_BLAME": "1"}, capture_output=True, text=True, timeout=60,
        )
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertIn("Demo/BigType", proc.stdout)
        # Grow BigType via its extension file: must fail on the grown swift-type.
        commit_files(self.src, {"Packages/macOS/CmuxNext/Sources/Demo/BigType+Ext.swift": ext_grow}, "grow-ext")
        proc2 = subprocess.run(
            ["bash", str(SCRIPT), "--base", base, str(self.src / "Packages/macOS/CmuxNext")],
            cwd=self.src, env={**ENV, "GODFILES_NO_BLAME": "1"}, capture_output=True, text=True, timeout=60,
        )
        self.assertEqual(proc2.returncode, 1, proc2.stdout + proc2.stderr)
        self.assertIn("god type: type Demo/BigType", proc2.stdout + proc2.stderr)


    @_fork_case
    def test_base_skips_fetching_unchanged_over_budget_files(self) -> None:
        # An unchanged over-budget Rust file and Swift file/type at base need 0 base blob fetches
        # while a grown sibling file in the same commit is still caught.
        decl = "struct KeptType {\n" + "".join(f"    let a{i} = {i}\n" for i in range(600)) + "}\n"
        ext = "extension KeptType {\n" + "".join(f"    func f{i}() {{}}\n" for i in range(450)) + "}\n"
        base = commit_files(self.src, {
            "Packages/macOS/CmuxNext/Sources/KeptMod/KeptType.swift": decl,
            "Packages/macOS/CmuxNext/Sources/KeptMod/KeptType+Ext.swift": ext,
            "cmux-tui/src/unchanged_big.rs": BIG,
            "cmux-tui/src/growing_big.rs": BIG,
        }, "base")
        head = commit_files(self.src, {
            "cmux-tui/src/growing_big.rs": BIG + "// grown\n" * 20,
        }, "grow-one")
        dst = self.blobless(["--depth=1", base], ["--depth=2", head])
        git(dst, "checkout", "-q", "--detach", head)
        before = self.missing_blobs(dst, base)
        proc = subprocess.run(
            ["bash", str(SCRIPT), "--base", base, str(dst / "Packages/macOS/CmuxNext")],
            cwd=dst, env={**ENV, "GODFILES_NO_BLAME": "1"}, capture_output=True, text=True, timeout=60,
        )
        self.assertEqual(proc.returncode, 1, proc.stdout + proc.stderr)
        self.assertIn("growing_big.rs", proc.stdout)
        self.assertNotIn("god file: cmux-tui/src/unchanged_big.rs", proc.stdout)
        self.assertNotIn("god type: type KeptMod/KeptType", proc.stdout)
        fetched = before - self.missing_blobs(dst, base)
        # Only growing_big.rs changed, so at most 1 base blob is fetched (0 for unchanged_big.rs & KeptMod).
        self.assertLessEqual(fetched, 1, f"fetched {fetched} base blobs despite only 1 changed file")


    @_fork_case
    def test_base_fast_path_handles_delete_plus_add_in_blobless_clone(self) -> None:
        # Without --no-renames, git diff under GIT_NO_LAZY_FETCH=1 can fail or fetch blobs
        # on delete+add when rename detection tries to read the deleted file's base blob.
        base = commit_files(self.src, {
            "cmux-tui/src/unchanged_big.rs": BIG,
            "cmux-tui/src/old_removed.rs": "fn legacy() {}\n" * 40,
            "Packages/macOS/CmuxNext/.keep": "",
        }, "base")
        (self.src / "cmux-tui/src/old_removed.rs").unlink()
        head = commit_files(self.src, {
            "cmux-tui/src/new_added.rs": "fn fresh() {}\n" * 40,
        }, "delete-and-add")
        dst = self.blobless(["--depth=1", base], ["--depth=2", head])
        git(dst, "checkout", "-q", "--detach", head)
        before = self.missing_blobs(dst, base)
        proc, fetches = self.run_check(dst, "--base", base, "--only", "rust")
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertEqual(fetches, 0, f"expected 0 lazy fetches on delete+add with unchanged debt, got {fetches}")
        self.assertEqual(before - self.missing_blobs(dst, base), 0)


if __name__ == "__main__":
    unittest.main()
