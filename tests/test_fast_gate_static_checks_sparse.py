#!/usr/bin/env python3
"""A guard that cannot judge a sparse checkout is never the pull request's red.

2026-12-15: cmux#85114 changed two symbol files (Packages/iOS/CmuxTabsKit, cmux-next-ios/CmuxMobileKit) and failed
"static checks (changed inputs)" twice on controller placement: the checkout is sparse, check-connection-notices.py
exits 2 "cannot judge this tree: 2256 tracked file(s) are not on disk", the base side is a full `git archive` export and
passes, so judge() said "this pull request turns it red". Now a sparse checkout's reds run again on a full export of
HEAD, and a guard's own "cannot judge" is a warning, never the pull request's red.
"""
from __future__ import annotations

import atexit
import contextlib
import io
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
import unittest.mock
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import fast_gate_static_checks as mod  # noqa: E402

# Refuses a tree with a tracked file off disk, as check-connection-notices.py does; else fails only on "BAD" in app/.
GUARD = """import pathlib, subprocess, sys
root = pathlib.Path(sys.argv[1])
names = subprocess.run(["git", "-C", str(root), "ls-files"], capture_output=True, text=True).stdout.split()
missing = [n for n in names if not (root / n).exists()]
if missing:
    print(f"guard: cannot judge this tree: {len(missing)} tracked file(s) are not on disk")
    sys.exit(2)
bad = [p.name for p in (root / "app").iterdir() if "BAD" in p.read_text()]
for b in bad:
    print(f"app/{b}: BAD")
sys.exit(1 if bad else 0)
"""


def git(repo, *args):
    env = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
    return subprocess.run(["git", "-C", str(repo), "-c", "core.hooksPath=/dev/null",
                           "-c", "maintenance.auto=false", "-c", "gc.auto=0",
                           "-c", "user.name=t", "-c", "user.email=t@t", *args],
                          check=True, capture_output=True, text=True, env=env).stdout


_GIT_ENV_ON = False
_GIT_ENV_PATCH = None
_SPARSE_TPL = None
_SPARSE_TPL_PID = None


def _cleanup_sparse_tpl():
    global _SPARSE_TPL
    if _SPARSE_TPL is not None and os.getpid() == _SPARSE_TPL_PID:
        shutil.rmtree(_SPARSE_TPL[0], ignore_errors=True)
        _SPARSE_TPL = None


atexit.register(_cleanup_sparse_tpl)


def _ensure_sparse_tpl():
    global _SPARSE_TPL, _SPARSE_TPL_PID
    if _SPARSE_TPL is not None and _SPARSE_TPL[0].exists():
        return _SPARSE_TPL
    tpl = Path(tempfile.mkdtemp(prefix="sparse-static-tpl-"))
    _SPARSE_TPL_PID = os.getpid()
    repo = tpl / "repo"
    for d in ("app", "heavy", "tools"):
        (repo / d).mkdir(parents=True)
    git(repo, "init", "-q")
    (repo / "tools" / "guard.py").write_text(GUARD)
    (repo / "app" / "a.swift").write_text("fine\n")
    (repo / "heavy" / "big.txt").write_text("left out of the sparse checkout\n")
    git(repo, "add", "-A")
    git(repo, "commit", "-q", "-m", "parent")
    (repo / "app" / "a.swift").write_text("fine 2\n")
    git(repo, "commit", "-q", "-am", "base")
    base = git(repo, "rev-parse", "HEAD").strip()
    _SPARSE_TPL = (tpl, base)
    return _SPARSE_TPL


def setUpModule():
    global _GIT_ENV_ON, _GIT_ENV_PATCH
    if not _GIT_ENV_ON:
        _GIT_ENV_PATCH = unittest.mock.patch.dict(
            os.environ, {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
        )
        _GIT_ENV_PATCH.start()
        _GIT_ENV_ON = True
    _ensure_sparse_tpl()


def tearDownModule():
    global _GIT_ENV_ON, _GIT_ENV_PATCH
    _cleanup_sparse_tpl()
    if _GIT_ENV_ON:
        if _GIT_ENV_PATCH is not None:
            _GIT_ENV_PATCH.stop()
            _GIT_ENV_PATCH = None
        _GIT_ENV_ON = False


class SparseCheckoutIsNoRed(unittest.TestCase):
    def setUp(self):
        env_patch = unittest.mock.patch.dict(
            os.environ, {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
        )
        env_patch.start()
        self.addCleanup(env_patch.stop)
        tpl, self.base = _ensure_sparse_tpl()
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.repo = Path(self.tmp.name) / "repo"
        shutil.copytree(tpl / "repo", self.repo)
        guards = [("Probe guard", ["python3", "-I", "tools/guard.py", "{root}"], ("app/",))]
        patcher = unittest.mock.patch.object(mod, "GUARDS", guards)
        patcher.start()
        self.addCleanup(patcher.stop)

    def pr(self, text):
        (self.repo / "app" / "a.swift").write_text(text)
        git(self.repo, "commit", "-q", "-am", "head")
        # The placement's sparse checkout: a tracked path skip-worktree and off disk.
        git(self.repo, "update-index", "--skip-worktree", "heavy/big.txt")
        (self.repo / "heavy" / "big.txt").unlink()
        self.assertTrue(mod.sparse(self.repo))

    def main(self):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            rc = mod.main(["--repo", str(self.repo), "--base", self.base, "--head", "HEAD"])
        return rc, out.getvalue()

    def test_a_clean_change_on_a_sparse_checkout_passes(self):
        self.pr("head view\n")
        rc, out = self.main()
        self.assertEqual(rc, 0, out)
        self.assertIn("run again on a full export", out)
        self.assertNotIn("turns it red", out)

    def test_a_real_finding_on_a_sparse_checkout_still_fails(self):
        self.pr("BAD\n")
        rc, out = self.main()
        self.assertEqual(rc, 1, out)
        self.assertIn("this pull request turns it red", out)

    def test_a_guard_that_cannot_judge_is_a_warning_not_the_prs_red(self):
        merge = (2, "connection notices: cannot judge this tree: 2256 tracked file(s) are not on disk", 1.0)
        self.assertEqual(mod.judge({"Connection notices": merge}, {"Connection notices": (0, "", 1.0)}), [])
        self.assertEqual(mod.judge({"G": (2, "usage: guard ROOT", 1.0)}, {"G": (0, "", 1.0)}), ["G"])

    def test_a_guard_still_unable_to_judge_gives_no_verdict_not_green(self):
        # The full export of HEAD failed, so the guard's only result is its sparse-tree refusal: that is no verdict
        # (exit 3, feat-parity-check.sh's setup fault the fleet retries elsewhere), never a pass. 2026-12-16, cmux#85367
        # at 6c0e920b: the same refusal was a head red the fleet served again on the run's rerun.
        self.pr("head view\n")
        real = mod.export

        def export(repo, rev, into):
            if Path(into).name.startswith("static-checks-head-"):
                raise OSError("no space left on device")
            return real(repo, rev, into)

        with unittest.mock.patch.object(mod, "export", export):
            rc, out = self.main()
        self.assertEqual(rc, 3, out)
        self.assertIn("cannot judge this tree", out)
        self.assertNotIn("turns it red", out)

    def test_a_full_checkout_is_not_sparse(self):
        self.assertFalse(mod.sparse(self.repo))

    def test_base_debt_on_sparse_checkout_skips_redundant_full_head_export(self):
        # Base already has BAD in app/a.swift; PR edits app/a.swift keeping the exact same BAD finding
        # (and touches no skip-worktree path). Once base_results confirms zero added findings, a second
        # 1.6 GB full HEAD export is skipped completely.
        (self.repo / "tools" / "guard.py").write_text(
            "import sys; from pathlib import Path\n"
            "root = Path(sys.argv[1])\n"
            "if 'BAD' in (root / 'app/a.swift').read_text():\n"
            "    print(f'{root}/app/a.swift:1: bad pattern')\n"
            "    sys.exit(1)\n"
        )
        (self.repo / "app" / "a.swift").write_text("BAD\n")
        git(self.repo, "commit", "-q", "-am", "base debt")
        self.base = git(self.repo, "rev-parse", "HEAD").strip()
        self.pr("BAD\ncomment\n")
        real = mod.export
        exported_prefixes = []

        def tracking_export(repo, rev, into):
            exported_prefixes.append(Path(into).name)
            return real(repo, rev, into)

        with unittest.mock.patch.object(mod, "export", tracking_export):
            rc, out = self.main()
        self.assertEqual(rc, 0, out)
        self.assertIn("base debt", out)
        self.assertFalse(
            any(p.startswith("static-checks-head-") for p in exported_prefixes),
            f"expected no full HEAD export for pure base debt, got {exported_prefixes}",
        )

    def test_pr_touching_sparse_omitted_path_still_runs_full_head_export(self):
        # If the PR itself modifies a skip-worktree path, full HEAD export MUST still run even if the
        # sparse checkout appeared to match base debt, so findings in sparse-omitted edits are never missed.
        (self.repo / "app" / "a.swift").write_text("BAD\n")
        (self.repo / "tools" / "guard.py").write_text(
            "import sys; from pathlib import Path\n"
            "root = Path(sys.argv[1])\n"
            "bad = []\n"
            "if 'BAD' in (root / 'app/a.swift').read_text():\n"
            "    bad.append(f'{root}/app/a.swift:1: bad pattern')\n"
            "heavy = root / 'heavy/big.txt'\n"
            "if heavy.is_file() and 'BAD_HEAVY' in heavy.read_text():\n"
            "    bad.append(f'{root}/heavy/big.txt:1: heavy bad')\n"
            "if bad:\n"
            "    print('\\n'.join(bad))\n"
            "    sys.exit(1)\n"
        )
        git(self.repo, "commit", "-q", "-am", "base debt")
        self.base = git(self.repo, "rev-parse", "HEAD").strip()
        (self.repo / "app" / "a.swift").write_text("BAD\ncomment\n")
        (self.repo / "heavy" / "big.txt").write_text("BAD_HEAVY\n")
        git(self.repo, "commit", "-q", "-am", "pr edits heavy")
        git(self.repo, "update-index", "--skip-worktree", "heavy/big.txt")
        (self.repo / "heavy" / "big.txt").unlink()
        rc, out = self.main()
        self.assertEqual(rc, 1, out)
        self.assertIn("run again on a full export", out)
        self.assertIn("heavy bad", out)

    def test_concurrency_key_parallel_probes_match_formula_and_reject_dirty(self):
        import hashlib
        import json
        import platform

        (self.repo / "scripts" / "cmux-next").mkdir(parents=True, exist_ok=True)
        (self.repo / "scripts" / "cmux-next" / "check-concurrency.py").write_text("print('ok')\n")
        git(self.repo, "add", "scripts/cmux-next/check-concurrency.py")
        git(self.repo, "commit", "-q", "-m", "add concurrency input")
        head = git(self.repo, "rev-parse", "HEAD").strip()
        guards = [("Main-thread concurrency", ["python3", "scripts/cmux-next/check-concurrency.py"], ("scripts/cmux-next/",))]
        clean_env = {
            "HOME": self.tmp.name,
            "XDG_CONFIG_HOME": self.tmp.name,
            "ImageOS": "ubuntu24",
            "ImageVersion": "20260101.1",
            "BASH_ENV": "",
            "PYTHONPATH": "",
            "ENV": "",
            "CDPATH": "",
            "LD_PRELOAD": "",
            "LD_LIBRARY_PATH": "",
            "PYTHONHOME": "",
            "PYTHONUSERBASE": "",
            "CHECK_CONCURRENCY_ONLY": "",
            "CHECK_CONCURRENCY_CALLER_PENDING": "",
        }
        with unittest.mock.patch.dict(os.environ, clean_env):
            got = mod.concurrency_key(self.repo, self.base, head, guards)
            self.assertEqual(len(got), 64)
            # Verify exact payload parity against the reference formula.
            trees = [git(self.repo, "ls-tree", "-r", "-z", rev, "--", *mod.CONCURRENCY_INPUTS) for rev in (self.base, head)]
            runtime = [
                subprocess.run([exe, "--version"], cwd=self.repo, text=True, capture_output=True, check=True).stdout
                for exe in ("python3", "bash", "git", "tar")
            ]
            expected = hashlib.sha256(
                json.dumps((["ubuntu24", "20260101.1"], platform.machine(), runtime, "default",
                            [(guards[0][0], guards[0][1])], trees)).encode()
            ).hexdigest()
            self.assertEqual(got, expected)
            # Non-HEAD revision must fail closed.
            self.assertEqual(mod.concurrency_key(self.repo, self.base, self.base, guards), "")
            # Dirty tracked input under CONCURRENCY_INPUTS must fail closed.
            (self.repo / "scripts" / "cmux-next" / "check-concurrency.py").write_text("print('dirty')\n")
            self.assertEqual(mod.concurrency_key(self.repo, self.base, head, guards), "")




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
        or _os.environ.get("CMUX_TEST_FAST_GATE_STATIC_CHECKS_SPARSE_SERIAL") == "1"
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
    setUpModule()
    try:
        ctx = _mp.get_context("fork")
        with _cf.ProcessPoolExecutor(max_workers=workers, mp_context=ctx) as pool:
            for ran, fails, errs, sk, xf, xp in pool.map(_run_one_parallel_case, work):
                total_run += ran
                all_failures.extend(fails)
                all_errors.extend(errs)
                total_skipped += sk
                total_xfail += xf
                total_xpass += xp
    finally:
        tearDownModule()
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
