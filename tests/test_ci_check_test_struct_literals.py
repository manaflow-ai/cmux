#!/usr/bin/env python3
"""scripts/ci/check_test_struct_literals.py: a new test literal that names every field of another file's struct fails.

Replays the two E0063 base reds of 2026-11-27 (CapacityFallback.asked, cmux#63023) and 2026-11-28
(UpdateOptions.same_build_installed, cmux#65161): a test written before a field existed names the old fields.
"""
from __future__ import annotations

import importlib.util
import os
import subprocess
import tempfile
import unittest
from pathlib import Path
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
import multiprocessing
import sys
import threading
import time
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/check_test_struct_literals.py"
_spec = importlib.util.spec_from_file_location("check_test_struct_literals", SCRIPT)
lits = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(lits)

ENV = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.com", "GIT_COMMITTER_NAME": "t",
       "GIT_COMMITTER_EMAIL": "t@example.com", "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_SYSTEM": os.devnull}

STORE = """
/// A chat's model switch.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CapacityFallback {
    pub from: String,
    pub to: String,
    pub asked: bool,
}

#[derive(Debug, Default)]
pub struct Options {
    pub a: bool,
    pub b: bool,
    pub c: Option<String>,
}

pub struct Pair { pub x: u8, pub y: u8 }
"""


def run(repo: Path, *args: str) -> subprocess.CompletedProcess:
    return subprocess.run(["python3", "-I", str(SCRIPT), "--repo", str(repo), *args], capture_output=True, text=True, stdin=subprocess.DEVNULL)


class Gate(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.repo = Path(self.tmp.name)
        self.git("init", "-q", "-b", "main")
        self.write("crates/a/src/store.rs", STORE)
        self.write("crates/a/tests/old.rs", "fn t() { let _ = CapacityFallback { from: f(), to: f(), asked: false }; }\n")
        self.git("add", "-A")
        self.git("commit", "-qm", "base")
        self.base = self.git("rev-parse", "HEAD").strip()

    def tearDown(self):
        self.tmp.cleanup()

    def git(self, *args: str) -> str:
        return subprocess.run(["git", "-C", str(self.repo), *args], env=ENV, capture_output=True, text=True,
                              check=True).stdout

    def write(self, path: str, text: str):
        (self.repo / path).parent.mkdir(parents=True, exist_ok=True)
        (self.repo / path).write_text(text)

    def change(self, path: str, text: str) -> subprocess.CompletedProcess:
        self.write(path, text)
        self.git("add", "-A")
        self.git("commit", "-qm", "pr")
        return run(self.repo, "check", "--base", self.base)

    def test_the_capacity_fallback_red_fails(self):
        r = self.change("crates/a/tests/new.rs", "fn t() {\n    let _ = CapacityFallback {\n        from: f(),\n"
                        "        to: f(),\n        asked: false,\n    };\n}\n")
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn("crates/a/tests/new.rs:2", r.stdout)
        self.assertIn("derive(Default)", r.stdout)

    def test_a_default_struct_with_rest_passes(self):
        r = self.change("crates/a/tests/new.rs", "fn t() { let _ = Options { a: true, ..Default::default() }; }\n")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_a_default_struct_naming_every_field_fails_with_the_rest_hint(self):
        r = self.change("crates/a/src/lib_tests.rs", "fn t() { let _ = Options { a: true, b: false, c: None }; }\n")
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn("..Default::default()", r.stdout)

    def test_a_pattern_with_rest_passes(self):
        r = self.change("crates/a/tests/new.rs", "fn t(o: Options) { let Options { a, .. } = o; }\n")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_the_opt_out_comment_passes(self):
        r = self.change("crates/a/tests/new.rs", "fn t() { let _ = Options { a: true, b: false, c: None }; "
                        "// struct-literal-ok: every field is the point\n}\n")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_old_literals_and_non_test_code_and_small_structs_pass(self):
        self.write("crates/a/tests/old.rs", "// touched\nfn t() { let _ = CapacityFallback { from: f(), to: f(), asked: false }; }\n")
        self.write("crates/a/src/lib.rs", "fn p() -> Options { Options { a: true, b: false, c: None } }\n")
        r = self.change("crates/a/tests/pair.rs", "fn t() { let _ = Pair { x: 1, y: 2 }; }\n")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_a_cfg_test_module_counts_and_the_defining_file_does_not(self):
        r = self.change("crates/a/src/other.rs", "fn p() {}\n#[cfg(test)]\nmod tests {\n    #[test]\n    fn t() {\n"
                        "        let _ = Options { a: true, b: false, c: None };\n    }\n}\n")
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn("other.rs:6", r.stdout)
        self.write("crates/a/src/store.rs", STORE + "#[cfg(test)]\nmod tests {\n    fn t() { let _ = Options { a: true, b: false, c: None }; }\n}\n")
        self.git("commit", "-qam", "own file")
        r = run(self.repo, "check", "--base", self.git("rev-parse", "HEAD~1").strip())
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_strings_comments_and_enum_variants_are_not_literals(self):
        r = self.change("crates/a/tests/new.rs", 'fn t() {\n    let _ = "Options { a: true, b: false, c: None }";\n'
                        "    // Options { a: true, b: false, c: None }\n"
                        "    let _ = Event::Options { a: true, b: false, c: None };\n}\n")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)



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
        and os.environ.get('TEST_CI_CHECK_TEST_STRUCT_LITERALS_SERIAL') != "1"
        and _available_cpus() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main())
    unittest.main()
