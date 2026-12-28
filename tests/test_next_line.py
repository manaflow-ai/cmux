#!/usr/bin/env python3
"""scripts/ci/next_line.sh: a stacked cmux NEXT pull request is on the cmux NEXT line.

#23442 (2026-10-21) was stacked on another pull request's branch, so ci.yml's
`base.ref != 'feat-cmux-next'` let the main-only static preflight run, and it
went red on cmux NEXT's catalogs. The line comes from the base commit instead.
"""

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
SCRIPT = ROOT / "scripts/ci/next_line.sh"


def git(cwd, *arguments):
    environment = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.com",
                   "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.com", "GIT_CONFIG_GLOBAL": os.devnull}
    return subprocess.run(["git", *arguments], cwd=cwd, env=environment, check=True,
                          capture_output=True, text=True).stdout.strip()


class NextLineTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        base = Path(self.directory.name)
        self.origin = base / "origin"
        self.origin.mkdir()
        git(self.origin, "init", "-q", "-b", "main")
        git(self.origin, "config", "uploadpack.allowFilter", "true")
        git(self.origin, "config", "uploadpack.allowAnySHA1InWant", "true")
        (self.origin / "README.md").write_text("main\n")
        git(self.origin, "add", "README.md")
        git(self.origin, "commit", "-q", "-m", "main")
        self.main_sha = git(self.origin, "rev-parse", "HEAD")
        (self.origin / "plans/cmux-next").mkdir(parents=True)
        (self.origin / "plans/cmux-next/README.md").write_text("next\n")
        git(self.origin, "add", "plans")
        git(self.origin, "commit", "-q", "-m", "next")
        self.next_sha = git(self.origin, "rev-parse", "HEAD")
        self.clone = base / "clone"
        git(base, "clone", "-q", "--depth=1", "--branch", "main", f"file://{self.origin}", str(self.clone))

    def tearDown(self):
        self.directory.cleanup()

    def line(self, event, base_ref, base_sha, ref_name=""):
        result = subprocess.run([str(SCRIPT), event, base_ref, base_sha, ref_name], cwd=self.clone,
                                capture_output=True, text=True, check=True)
        return result.stdout.strip()

    def test_a_pull_request_into_feat_cmux_next_is_on_the_line(self):
        self.assertEqual(self.line("pull_request", "feat-cmux-next", ""), "true")

    def test_a_stacked_pull_request_whose_base_has_plans_cmux_next_is_on_the_line(self):
        # The clone only has main; the base commit is fetched, trees only.
        self.assertEqual(self.line("pull_request", "leo/parent-branch", self.next_sha), "true")

    def test_a_pull_request_into_main_or_a_main_stack_is_not(self):
        self.assertEqual(self.line("pull_request", "main", self.main_sha), "false")
        self.assertEqual(self.line("pull_request", "someone/main-stack", self.main_sha), "false")

    def test_other_events_are_not(self):
        self.assertEqual(self.line("merge_group", "", self.next_sha), "false")
        self.assertEqual(self.line("workflow_dispatch", "", ""), "false")
        self.assertEqual(self.line("workflow_dispatch", "", "", "main"), "false")

    def test_a_dispatch_on_feat_cmux_next_is_on_the_line(self):
        # The hourly full tier dispatches ci.yml on feat-cmux-next (.github/hourly-full-tier.json);
        # it routes like a feat-cmux-next pull request, not through the legacy lanes.
        self.assertEqual(self.line("workflow_dispatch", "", "", "feat-cmux-next"), "true")
        # A pull request's ref is its merge ref; only its base decides.
        self.assertEqual(self.line("pull_request", "main", self.main_sha, "feat-cmux-next"), "false")

    def test_an_unreadable_base_runs_the_legacy_lanes(self):
        self.assertEqual(self.line("pull_request", "leo/x", "not-a-sha"), "false")
        self.assertEqual(self.line("pull_request", "leo/x", "0" * 40), "false")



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
        and os.environ.get('TEST_NEXT_LINE_SERIAL') != "1"
        and _available_cpus() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main())
    unittest.main()
