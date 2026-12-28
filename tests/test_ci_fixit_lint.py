#!/usr/bin/env python3
"""scripts/ci/oops/fixit_lint.py: a red web lint whose own safe fixes clear it writes the fixit-compile patch.

Leo, 2026-11-22: "should've been caught and fixed faster. hell, maybe even should've been automatic. how are our
fixit type things for lint errors and random nonsense?"
"""
from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
import multiprocessing
import threading
import time
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "ci" / "oops" / "fixit_lint.py"

# A fake web lint: --fix rewrites "BAD" to "ok" in every changed file (and touches a non-source file and a file the
# pull request does not change); a check is red while any changed file still says BAD, or FAKE_STILL_RED is set.
FAKE_LINT = r'''
import os, subprocess, sys
args = sys.argv[1:]
base = args[args.index("--base") + 1]
head = args[args.index("--head") + 1]
changed = [p for p in subprocess.run(["git", "diff", "--name-only", base, head], capture_output=True, text=True,
                                     check=True).stdout.splitlines() if p]
if "--fix" in args:
    for p in changed + ["untouched.ts"]:
        if os.path.exists(p):
            text = open(p).read()
            open(p, "w").write(text.replace("BAD", "ok"))
    open("notes.md", "a").write("fixed\n")
    sys.exit(0)
if os.environ.get("FAKE_STILL_RED"):
    sys.exit(1)
sys.exit(1 if any("BAD" in open(p).read() for p in changed if os.path.exists(p)) else 0)
'''


def git(repo: Path, *args: str) -> str:
    return subprocess.run(["git", "-C", str(repo), *args], capture_output=True, text=True, check=True,
                          timeout=60).stdout.strip()


class FixitLintTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.repo = self.root / "repo"
        self.repo.mkdir()
        self.out = self.root / "out"
        self.lint = self.root / "fake_lint.py"
        self.lint.write_text(FAKE_LINT)
        git(self.repo, "init", "-q", "-b", "main")
        for k, v in (("user.name", "t"), ("user.email", "t@example.com")):
            git(self.repo, "config", k, v)
        (self.repo / "untouched.ts").write_text("const a = 'BAD';\n")
        (self.repo / "notes.md").write_text("notes\n")
        git(self.repo, "add", "-A")
        git(self.repo, "commit", "-qm", "base")
        self.base = git(self.repo, "rev-parse", "HEAD")
        (self.repo / "app.ts").write_text("export const x = 'BAD';\n")
        (self.repo / "notes.md").write_text("notes\nmore\n")
        git(self.repo, "add", "-A")
        git(self.repo, "commit", "-qm", "head")
        self.merge = git(self.repo, "rev-parse", "HEAD")

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def run_fix(self, **env: str) -> subprocess.CompletedProcess:
        full = {k: v for k, v in os.environ.items() if not k.startswith(("FIXIT_COMPILE", "GITHUB_"))}
        full.update({"FIXIT_COMPILE_HEAD_SHA": "a" * 40, **env})
        full = {k: v for k, v in full.items() if v != ""}
        return subprocess.run([sys.executable, str(SCRIPT), "run", "--base", self.base, "--merge", self.merge,
                               "--repo", str(self.repo), "--lint", str(self.lint), "--out", str(self.out),
                               "--seconds", "60"], capture_output=True, text=True, env=full, timeout=120)

    def assert_left_at_merge(self) -> None:
        self.assertEqual(git(self.repo, "rev-parse", "HEAD"), self.merge)
        self.assertEqual(git(self.repo, "status", "--porcelain", "--untracked-files=no"), "")

    def test_safe_fix_that_clears_the_red_writes_the_fixit_compile_patch(self) -> None:
        result = self.run_fix()
        self.assertEqual(result.returncode, 0, result.stderr)
        record = json.loads((self.out / "web-lint.json").read_text())
        self.assertEqual(record["fixer"], "fixit-compile")
        self.assertEqual(record["class"], "mechanical")
        self.assertEqual(record["files"], ["app.ts"])
        self.assertEqual(record["head_sha"], "a" * 40)
        self.assertEqual(record["compiled_sha"], self.merge)
        patch = (self.out / "web-lint.patch").read_text()
        self.assertIn("+export const x = 'ok';", patch)
        # Edits outside the pull request's source files never reach the patch.
        self.assertNotIn("notes.md", patch)
        self.assertNotIn("untouched.ts", patch)
        self.assertIn("CI_OOPS=", result.stdout)
        self.assert_left_at_merge()
        # The patch applies to the pull request's tree.
        subprocess.run(["git", "-C", str(self.repo), "apply", "--check", str(self.out / "web-lint.patch")],
                       check=True, timeout=60)

    def test_still_red_after_the_fix_writes_nothing(self) -> None:
        result = self.run_fix(FAKE_STILL_RED="1")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse((self.out / "web-lint.patch").exists())
        self.assertIn("still red", result.stdout)
        self.assert_left_at_merge()

    def test_off_without_the_ci_head_sha(self) -> None:
        result = self.run_fix(FIXIT_COMPILE_HEAD_SHA="")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("off", result.stdout)
        self.assertFalse(self.out.exists())
        self.assert_left_at_merge()

    def test_off_with_fixit_compile_zero(self) -> None:
        result = self.run_fix(FIXIT_COMPILE="0")
        self.assertIn("off", result.stdout)
        self.assertFalse(self.out.exists())

    def test_dirty_checkout_is_left_alone(self) -> None:
        (self.repo / "app.ts").write_text("export const x = 'mine';\n")
        result = self.run_fix()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("edits before the fix", result.stdout)
        self.assertEqual((self.repo / "app.ts").read_text(), "export const x = 'mine';\n")
        self.assertFalse(self.out.exists())



def _available_cpus():
    try:
        cpus = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        cpus = os.cpu_count() or 1
    try:
        raw = Path("/sys/fs/cgroup/cpu.max").read_text(encoding="utf-8").strip().split()
        if len(raw) == 2 and raw[0] != "max":
            quota, period = int(raw[0]), int(raw[1])
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, (quota + period - 1) // period))
    except (OSError, ValueError):
        pass
    return max(1, cpus)


def _run_one_parallel_test(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    suite = unittest.TestSuite([cls(method_name)])
    result = unittest.TestResult()
    suite.run(result)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _run_parallel_main():
    t0 = time.monotonic()
    loader = unittest.defaultTestLoader
    work = []
    seen = set()
    for obj in list(globals().values()):
        if (
            isinstance(obj, type)
            and issubclass(obj, unittest.TestCase)
            and obj is not unittest.TestCase
            and obj.__module__ == __name__
            and globals().get(obj.__name__) is obj
            and obj not in seen
        ):
            seen.add(obj)
            for method in loader.getTestCaseNames(obj):
                work.append((obj.__name__, method))
    work.sort()
    workers = min(len(work), min(_available_cpus(), 8))
    if workers < 2:
        unittest.main()
        return 0

    total_run = 0
    all_failures = []
    all_errors = []
    total_skipped = 0
    total_xfail = 0
    total_xpass = 0

    ctx = multiprocessing.get_context("fork")
    pool = ctx.Pool(processes=workers)
    try:
        for ran, fails, errs, sk, xf, xp in pool.imap_unordered(_run_one_parallel_test, work, chunksize=1):
            total_run += ran
            all_failures.extend(fails)
            all_errors.extend(errs)
            total_skipped += sk
            total_xfail += xf
            total_xpass += xp
    except BaseException:
        pool.terminate()
        pool.join()  # bounded: fork workers run finite test methods
        raise
    else:
        pool.close()
        pool.join()  # bounded: fork workers run finite test methods

    elapsed = time.monotonic() - t0
    out = sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"ERROR: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"FAIL: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    out.write("-" * 70 + "\n")
    out.write(f"Ran {total_run} test{'' if total_run == 1 else 's'} in {elapsed:.3f}s\n\n")
    infos = []
    ok = not all_failures and not all_errors and not total_xpass
    out.write("OK" if ok else "FAILED")
    if all_failures:
        infos.append(f"failures={len(all_failures)}")
    if all_errors:
        infos.append(f"errors={len(all_errors)}")
    if total_skipped:
        infos.append(f"skipped={total_skipped}")
    if total_xfail:
        infos.append(f"expected failures={total_xfail}")
    if total_xpass:
        infos.append(f"unexpected successes={total_xpass}")
    if infos:
        out.write(f" ({', '.join(infos)})")
    out.write("\n")
    out.flush()
    return 0 if ok else 1


if __name__ == "__main__":
    if (
        unittest.main is unittest.TestProgram
        and set(sys.argv[1:]).issubset({"-v", "--verbose"})
        and os.environ.get('TEST_CI_FIXIT_LINT_SERIAL') != "1"
        and _available_cpus() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main())
    unittest.main()
