"""A PR whose refs/pull/N/head GitHub never wrote is still fetched, by its head commit.

cmux#78672 at c64a9ee2 (2026-12-09, run 48388177307): github.com had refs/pull/78672/merge but no
refs/pull/78672/head, and every fetch of that ref failed "couldn't find remote ref" on all three tries and on a
rerun. 5 of 9097 open cmux PRs had no head ref that day. fast gates (its dispatch path) and the live-base merge of
compile_preflight fetched that ref too; both now fetch the head by its commit when the ref is not there.
Run: python3 cmux/tests/test_ci_pr_head_ref_missing.py -v
"""
from __future__ import annotations

import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
# Imported by name, never loaded by path (tests/test_script_module_loads.py).
if str(ROOT / "scripts/ci") not in sys.path:
    sys.path.insert(0, str(ROOT / "scripts/ci"))
import cmux_next_fast_gates as gates  # noqa: E402
import compile_preflight as preflight  # noqa: E402

ENV = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t.invalid", "GIT_COMMITTER_NAME": "t",
       "GIT_COMMITTER_EMAIL": "t@t.invalid", "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}


def git(repo: Path, *args: str) -> str:
    return subprocess.run(["git", "-C", str(repo), *args], check=True, capture_output=True, text=True,
                          env=ENV).stdout.strip()


def commit(repo: Path, name: str) -> str:
    (repo / name).write_text(name + "\n")
    git(repo, "add", name)
    git(repo, "commit", "-q", "-m", name)
    return git(repo, "rev-parse", "HEAD")


class PrHeadRefMissing(unittest.TestCase):
    def setUp(self):
        self._env = dict(os.environ)
        os.environ.update({k: v for k, v in ENV.items() if k.startswith("GIT_")})
        self.tmp = Path(tempfile.mkdtemp(prefix="pr-head-ref-missing-"))
        self.work = self.tmp / "work"
        self.work.mkdir()
        git(self.work, "init", "-q", "-b", gates.BRANCH)
        self.base = commit(self.work, "base")
        git(self.work, "checkout", "-q", "-b", "lane/x")
        self.head = commit(self.work, "head")
        git(self.work, "checkout", "-q", gates.BRANCH)
        self.tip = commit(self.work, "tip")
        self.remote = self.tmp / "remote.git"
        subprocess.run(["git", "clone", "-q", "--bare", str(self.work), str(self.remote)], check=True, env=ENV)
        git(self.remote, "config", "uploadpack.allowAnySHA1InWant", "true")
        self.url = self.remote.as_uri()

    def tearDown(self):
        os.environ.clear()
        os.environ.update(self._env)
        subprocess.run(["rm", "-rf", str(self.tmp)], check=False)

    def fresh(self) -> Path:
        repo = self.tmp / "fresh"
        git(self.tmp, "init", "-q", str(repo))
        return repo

    def test_fast_gates_fetches_the_head_by_commit_when_the_ref_is_missing(self):
        repo = self.fresh()
        self.assertNotIn("refs/pull/", git(self.remote, "for-each-ref"))
        gates.fetch_for_merge(repo, self.url, "78672", self.base, self.head)
        self.assertEqual(gates.rev(repo, gates.HEAD_REF), self.head)

    def test_fast_gates_keeps_the_ref_when_it_is_there_so_a_moved_head_is_caught(self):
        git(self.remote, "update-ref", "refs/pull/7/head", self.tip)
        repo = self.fresh()
        gates.fetch_for_merge(repo, self.url, "7", self.base, self.head)
        self.assertEqual(gates.rev(repo, gates.HEAD_REF), self.tip)

    def test_live_base_merge_fetches_the_head_by_commit(self):
        clone = self.tmp / "clone"
        subprocess.run(["git", "clone", "-q", self.url, str(clone)], check=True, env=ENV)
        git(clone, "checkout", "-q", "--detach", self.base)
        git(clone, "fetch", "-q", "origin", self.head)
        git(clone, "merge", "-q", "--no-ff", "--no-edit", self.head)  # the pull_request merge commit, on an old base
        self.assertNotIn("refs/pull/", git(self.remote, "for-each-ref"))
        self.assertEqual(preflight.cmd_merge_live_base(clone, gates.BRANCH, "78672"), 0)
        self.assertEqual(git(clone, "rev-parse", "HEAD^1"), self.tip)
        self.assertEqual(git(clone, "rev-parse", "HEAD^2"), self.head)


    def test_live_base_merge_carries_the_laid_ci_stable_overlay(self):
        """cmux#79380 edits scripts/ci/pr_router.json; the laid ci-stable copy left it modified and the checkout of
        the live tip refused (web bundle build red at 2e65afc9 and 75406a28, 2026-12-10/11)."""
        git(self.work, "checkout", "-q", "lane/x")
        (self.work / "scripts/ci").mkdir(parents=True)
        (self.work / "scripts/ci/router.json").write_text("head\n")
        git(self.work, "add", "scripts/ci/router.json")
        git(self.work, "commit", "-q", "-m", "head edits router")
        head = git(self.work, "rev-parse", "HEAD")
        git(self.work, "checkout", "-q", gates.BRANCH)
        tip = commit(self.work, "tip2")  # the base moves on; it does not touch the router
        git(self.work, "push", "-q", "--force", str(self.remote), f"{gates.BRANCH}:{gates.BRANCH}", "lane/x:lane/x")
        clone = self.tmp / "clone2"
        subprocess.run(["git", "clone", "-q", self.url, str(clone)], check=True, env=ENV)
        git(clone, "checkout", "-q", "--detach", self.base)
        git(clone, "fetch", "-q", "origin", head)
        git(clone, "merge", "-q", "--no-ff", "--no-edit", head)
        (clone / "scripts/ci/router.json").write_text("stable\n")  # Lay ci-stable scripts/ci
        (clone / "scripts/ci/only_stable.py").write_text("stable\n")
        self.assertEqual(preflight.cmd_merge_live_base(clone, gates.BRANCH, "79380"), 0)
        self.assertEqual(git(clone, "rev-parse", "HEAD^1"), tip)
        self.assertEqual(git(clone, "rev-parse", "HEAD^2"), head)
        self.assertEqual((clone / "scripts/ci/router.json").read_text(), "stable\n")
        self.assertEqual((clone / "scripts/ci/only_stable.py").read_text(), "stable\n")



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
        or _os.environ.get("CMUX_TEST_CI_PR_HEAD_REF_MISSING_SERIAL") == "1"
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
