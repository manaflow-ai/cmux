#!/usr/bin/env python3
"""A blobless clone's base registry reads: prefetch_at fetches the missing blobs in one request,
and extract_tree_at writes the base tree with one batch read instead of `git archive` (which took
83 s in agent-preflight's clone, past its 30 s bound)."""

from __future__ import annotations

import os
import subprocess
import sys
import tempfile
import unittest.mock
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))

import test_execution_registry as registry  # noqa: E402


def git(cwd: Path, *args: str, env: dict[str, str] | None = None) -> str:
    git_env = {**(os.environ if env is None else env), "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
    return subprocess.run(["git", "-c", "core.hooksPath=/dev/null", *args], cwd=cwd, check=True, text=True, capture_output=True,
                          env=git_env).stdout


class PrefetchAtTest(unittest.TestCase):
    def setUp(self) -> None:
        env_p = unittest.mock.patch.dict(os.environ, {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"})
        env_p.start()
        self.addCleanup(env_p.stop)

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




def _run_one_parallel_case(item):
    cls_name, method_name = item
    case = globals()[cls_name](method_name)
    result = unittest.TestResult()
    case.run(result)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _maybe_run_parallel() -> None:
    import concurrent.futures as _cf
    import multiprocessing as _mp
    import os as _os
    import sys as _sys
    import threading as _th
    import time as _time

    if (
        len(_sys.argv) != 1
        or _os.environ.get("CMUX_TEST_TEST_EXECUTION_REGISTRY_PREFETCH_SERIAL") == "1"
        or _th.active_count() != 1
        or _mp.current_process().daemon
        or not hasattr(_os, "fork")
    ):
        return
    loader = unittest.defaultTestLoader
    work = []
    for name, obj in list(globals().items()):
        if isinstance(obj, type) and issubclass(obj, unittest.TestCase) and obj is not unittest.TestCase:
            if obj.__module__ != __name__:
                continue
            for method in loader.getTestCaseNames(obj):
                work.append((name, method))
    workers = min(_os.cpu_count() or 1, 8, len(work))
    if workers <= 1 or len(work) < 4:
        return
    started = _time.monotonic()
    total_run = 0
    all_failures = []
    all_errors = []
    total_skipped = total_xfail = total_xpass = 0
    ctx = _mp.get_context("fork")
    with _cf.ProcessPoolExecutor(max_workers=workers, mp_context=ctx) as pool:
        for ran, fails, errs, sk, xf, xp in pool.map(_run_one_parallel_case, work):
            total_run += ran
            all_failures.extend(fails)
            all_errors.extend(errs)
            total_skipped += sk
            total_xfail += xf
            total_xpass += xp
    elapsed = _time.monotonic() - started
    out = _sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\nERROR: " + desc + "\n" + "-" * 70 + "\n")
        out.write(err + ("" if err.endswith("\n") else "\n"))
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\nFAIL: " + desc + "\n" + "-" * 70 + "\n")
        out.write(err + ("" if err.endswith("\n") else "\n"))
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
    _sys.exit(0 if ok else 1)


if __name__ == "__main__":
    _maybe_run_parallel()
    unittest.main()
